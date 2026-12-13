/// Viewport-driven PDF tile streaming for the Flutter client.
///
/// Tiles are rendered by the existing Rust server and deliberately exclude
/// baked annotations; ink always comes from the CRDT layer. The cache key is
/// therefore content/epoch based and does not change when a stroke is saved.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/geometry/coord_transformer.dart';

const int tilePx = 512;

/// One manifest page, reduced to what the renderer needs.
class TilePageInfo {
  const TilePageInfo({
    required this.index,
    required this.pageBox,
    required this.epoch,
    required this.contentTag,
  });

  final int index;
  final PageBox pageBox;
  final int epoch;
  final String contentTag;
}

class _TileKey {
  const _TileKey(this.page, this.z, this.x, this.y);

  final int page;
  final int z;
  final int x;
  final int y;

  String get id => '$page:$z:$x:$y';

  @override
  bool operator ==(Object other) =>
      other is _TileKey &&
      other.page == page &&
      other.z == z &&
      other.x == x &&
      other.y == y;

  @override
  int get hashCode => Object.hash(page, z, x, y);
}

class _TileRequest {
  _TileRequest(this.future);

  final Future<ui.Image?> future;
  int waiters = 0;
}

/// A visible tile ready to be drawn at logical screen coordinates.
class TileDraw {
  const TileDraw({
    required this.image,
    required this.left,
    required this.top,
    required this.size,
  });

  final ui.Image image;
  final double left;
  final double top;
  final double size;
}

/// Fetches and caches 512 px WebP tiles for the current page.
class TileSource {
  TileSource({
    required this.baseUrl,
    required this.docId,
    required this.token,
    http.Client? client,
    this.cacheLimit = 96,
  }) : _client = client ?? http.Client();

  final String baseUrl;
  final String docId;
  final String token;
  final http.Client _client;
  final int cacheLimit;

  final Map<String, ui.Image> _cache = <String, ui.Image>{};
  final Map<String, _TileRequest> _inflight = <String, _TileRequest>{};

  /// Bumped whenever a tile arrives or the cache is cleared.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  bool _disposed = false;

  String _key(_TileKey key, TilePageInfo page) =>
      '${page.contentTag}:${page.epoch}:${key.id}';

  /// z exponent used by the server: `tileScale = 0.5 * 2^(z/2)`.
  ///
  /// Device pixel ratio is folded in so a 2x display gets native-resolution
  /// tiles instead of upscaled CSS-density tiles.
  static int zForScale(double scale, double devicePixelRatio) {
    final effective = math.max(0.5, scale * math.max(1.0, devicePixelRatio));
    return (2 * (math.log(effective / 0.5) / math.ln2)).round().clamp(0, 10);
  }

  static double tileScaleForZ(int z) => 0.5 * math.pow(2, z / 2).toDouble();

  /// Starts requests for the visible tile range and returns the ones already
  /// decoded. Missing tiles are fetched in the background and reported through
  /// [revision].
  List<TileDraw> visibleTiles({
    required CoordTransformer transformer,
    required TilePageInfo page,
    required double viewportWidth,
    required double viewportHeight,
    required double devicePixelRatio,
  }) {
    if (_disposed) return const <TileDraw>[];
    final scale = transformer.scale;
    final z = zForScale(scale, devicePixelRatio);
    final tileScale = tileScaleForZ(z);
    final display = transformer.displaySize;
    final cols = math.max(1, (display.width * tileScale / tilePx).ceil());
    final rows = math.max(1, (display.height * tileScale / tilePx).ceil());
    final pan = transformer.pan;

    final minDx = -pan.x / scale;
    final maxDx = (viewportWidth - pan.x) / scale;
    final minDyTop = -pan.y / scale;
    final maxDyBottom = (viewportHeight - pan.y) / scale;

    final firstCol = math.max(0, (minDx * tileScale / tilePx).floor());
    final lastCol = math.min(cols - 1, (maxDx * tileScale / tilePx).floor());
    final firstRow = math.max(0, (minDyTop * tileScale / tilePx).floor());
    final lastRow = math.min(
      rows - 1,
      (maxDyBottom * tileScale / tilePx).floor(),
    );

    final draws = <TileDraw>[];
    for (var row = firstRow; row <= lastRow; row += 1) {
      for (var col = firstCol; col <= lastCol; col += 1) {
        final key = _TileKey(page.index, z, col, row);
        final cacheKey = _key(key, page);
        final image = _cache[cacheKey];
        if (image != null) {
          _touch(cacheKey);
          final left = col * tilePx * scale / tileScale + pan.x;
          final top = row * tilePx * scale / tileScale + pan.y;
          final size = tilePx / tileScale * scale;
          draws.add(TileDraw(image: image, left: left, top: top, size: size));
        } else {
          unawaited(_load(key, page));
        }
      }
    }
    _trim();
    return draws;
  }

  Future<void> _load(_TileKey key, TilePageInfo page) async {
    final cacheKey = _key(key, page);
    if (_cache.containsKey(cacheKey)) return;
    var request = _inflight[cacheKey];
    if (request == null) {
      final future = _fetch(key, page, cacheKey);
      request = _TileRequest(future);
      _inflight[cacheKey] = request;
      future.whenComplete(() {
        if (_inflight[cacheKey] == request) _inflight.remove(cacheKey);
      });
    }
    request.waiters += 1;
  }

  Future<ui.Image?> _fetch(
    _TileKey key,
    TilePageInfo page,
    String cacheKey,
  ) async {
    try {
      final uri =
          Uri.parse('$baseUrl/api/v1/docs/$docId/pages/${key.page}/tile')
              .replace(
                queryParameters: <String, String>{
                  'z': '${key.z}',
                  'x': '${key.x}',
                  'y': '${key.y}',
                  'e': '${page.epoch}',
                  'c': page.contentTag,
                },
              );
      final response = await _client.get(
        uri,
        headers: <String, String>{'Authorization': 'Bearer $token'},
      );
      if (_disposed) return null;
      if (response.statusCode != 200) {
        debugPrint('tile ${uri.path} -> ${response.statusCode}');
        return null;
      }
      final buffer = await ui.ImmutableBuffer.fromUint8List(
        Uint8List.fromList(response.bodyBytes),
      );
      final codec = await ui.instantiateImageCodecFromBuffer(buffer);
      final frame = await codec.getNextFrame();
      codec.dispose();
      if (_disposed) {
        frame.image.dispose();
        return null;
      }
      _cache[cacheKey] = frame.image;
      revision.value += 1;
      return frame.image;
    } catch (error, stack) {
      debugPrint('tile fetch failed: $error\n$stack');
      return null;
    }
  }

  void _touch(String key) {
    final image = _cache.remove(key);
    if (image != null) _cache[key] = image;
  }

  void _trim() {
    while (_cache.length > cacheLimit) {
      final oldest = _cache.keys.first;
      _cache.remove(oldest)?.dispose();
    }
  }

  void clear() {
    for (final image in _cache.values) {
      image.dispose();
    }
    _cache.clear();
    revision.value += 1;
  }

  void dispose() {
    _disposed = true;
    clear();
    _client.close();
    revision.dispose();
  }
}
