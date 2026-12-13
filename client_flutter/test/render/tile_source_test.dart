import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/render/tile_source.dart';

/// 1x1 opaque PNG; the test only needs a decodable tile image.
final List<int> _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP8////fwYGBgYmEAHCAD34BABm6tHAAAAAAElFTkSuQmCC',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('falls back to a cached lower z level while sharp tiles load', () async {
    final client = MockClient(
      (request) async => http.Response.bytes(
        _png,
        200,
        headers: <String, String>{'content-type': 'image/png'},
      ),
    );
    final source = TileSource(
      baseUrl: 'http://test',
      docId: 'doc',
      token: 'token',
      client: client,
    );
    addTearDown(source.dispose);

    final pageBox = PageBox(
      index: 1,
      crop: const <double>[0, 0, 100, 100],
      rotation: Rotation.r0,
    );
    final info = TilePageInfo(
      index: 1,
      pageBox: pageBox,
      epoch: 0,
      contentTag: 'tag',
    );
    final low = CoordTransformer(
      pageBox,
      const Viewport(scale: 0.5, panX: 10, panY: 10),
    );
    for (var attempt = 0; attempt < 50; attempt += 1) {
      final draws = source.visibleTiles(
        transformer: low,
        page: info,
        viewportWidth: 640,
        viewportHeight: 480,
        devicePixelRatio: 1,
      );
      if (draws.isNotEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    final high = CoordTransformer(
      pageBox,
      const Viewport(scale: 4, panX: 10, panY: 10),
    );
    final draws = source.visibleTiles(
      transformer: high,
      page: info,
      viewportWidth: 640,
      viewportHeight: 480,
      devicePixelRatio: 1,
    );
    expect(draws, isNotEmpty);
  });
}
