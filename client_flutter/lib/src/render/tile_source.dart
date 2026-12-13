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

class _TileRange {
  const _TileRange({
    required this.tileScale,
    required this.firstCol,
    required this.lastCol,
    required this.firstRow,
    required this.lastRow,
  });

  final double tileScale;
  final int firstCol;
  final int lastCol;
  final int firstRow;
  final int lastRow;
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
  ///
  /// When the exact zoom level is not fully cached (common while pinch-zooming
  /// or immediately after opening a new z), this falls back to the highest
  /// lower z level that fully covers the viewport. That keeps the page visible
  /// instead of flashing white while the new tiles stream in.
  List<TileDraw> visibleTiles({
    required CoordTransformer transformer,
    required TilePageInfo page,
    required double viewportWidth,
    required double viewportHeight,
    required double devicePixelRatio,
  }) {
    if (_disposed) return const <TileDraw>[];
    final targetZ = zForScale(transformer.scale, devicePixelRatio);
    final targetRange = _rangeFor(
      targetZ,
      transformer,
      viewportWidth,
      viewportHeight,
    );
    final targetDraws = <TileDraw>[];
    final targetComplete = _collect(
      targetZ,
      targetRange,
      page,
      targetDraws,
      requestMissing: true,
      scale: transformer.scale,
      pan: transformer.pan,
    );
    var draws = targetDraws;
    var fallbackFound = false;
    if (!targetComplete) {
      for (var z = targetZ - 1; z >= 0; z -= 1) {
        final range = _rangeFor(z, transformer, viewportWidth, viewportHeight);
        final candidate = <TileDraw>[];
        if (_collect(
          z,
          range,
          page,
          candidate,
          requestMissing: false,
          scale: transformer.scale,
          pan: transformer.pan,
        )) {
          draws = candidate;
          fallbackFound = true;
          break;
        }
      }
    }
    if (!targetComplete && !fallbackFound && targetZ > 0) {
      // First open: ask for a single low-resolution page layer so the sheet is
      // visible immediately instead of staying white until the sharp tiles
      // arrive. The next revision switches to a complete higher z atomically.
      final preview = <TileDraw>[];
      _collect(
        0,
        _rangeFor(0, transformer, viewportWidth, viewportHeight),
        page,
        preview,
        requestMissing: true,
        scale: transformer.scale,
        pan: transformer.pan,
      );
    }
    _trim();
    return draws;
  }

  _TileRange _rangeFor(
    int z,
    CoordTransformer transformer,
    double viewportWidth,
    double viewportHeight,
  ) {
    final tileScale = tileScaleForZ(z);
    final display = transformer.displaySize;
    final cols = math.max(1, (display.width * tileScale / tilePx).ceil());
    final rows = math.max(1, (display.height * tileScale / tilePx).ceil());
    final scale = transformer.scale;
    final pan = transformer.pan;
    final minDx = -pan.x / scale;
    final maxDx = (viewportWidth - pan.x) / scale;
    final minDyTop = -pan.y / scale;
    final maxDyBottom = (viewportHeight - pan.y) / scale;
    return _TileRange(
      tileScale: tileScale,
      firstCol: math.max(0, (minDx * tileScale / tilePx).floor()),
      lastCol: math.min(cols - 1, (maxDx * tileScale / tilePx).floor()),
      firstRow: math.max(0, (minDyTop * tileScale / tilePx).floor()),
      lastRow: math.min(rows - 1, (maxDyBottom * tileScale / tilePx).floor()),
    );
  }

  bool _collect(
    int z,
    _TileRange range,
    TilePageInfo page,
    List<TileDraw> out, {
    required bool requestMissing,
    required double scale,
    required Pt pan,
  }) {
    var complete = true;
    for (var row = range.firstRow; row <= range.lastRow; row += 1) {
      for (var col = range.firstCol; col <= range.lastCol; col += 1) {
        final key = _TileKey(page.index, z, col, row);
        final cacheKey = _key(key, page);
        final image = _cache[cacheKey];
        if (image == null) {
          complete = false;
          if (requestMissing) unawaited(_load(key, page));
          continue;
        }
        _touch(cacheKey);
        final left = col * tilePx * scale / range.tileScale + pan.x;
        final top = row * tilePx * scale / range.tileScale + pan.y;
        final size = tilePx / range.tileScale * scale;
        out.add(TileDraw(image: image, left: left, top: top, size: size));
      }
    }
    return complete;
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
