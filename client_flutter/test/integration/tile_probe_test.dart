import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/api/api_client.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/render/tile_source.dart';

const bool _enabled = bool.fromEnvironment('INKLAYER_INTEGRATION');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('real tile fetch', skip: !_enabled, () async {
    HttpOverrides.global = null;
    final api = ApiClient(baseUrl: 'http://127.0.0.1:7801', token: 'dev');
    final docs = await api.listDocs();
    final doc = docs.firstWhere((d) => d.fileName == 'InkLayer-demo.pdf');
    final manifest = await api.manifest(doc.docId);
    final page = manifest.pages.first;
    final pageBox = PageBox(
      index: page.index,
      crop: page.cropbox,
      rotation: Rotation.fromDegrees(page.rotation),
    );
    final scale = 0.6;
    final transformer = CoordTransformer(
      pageBox,
      Viewport(scale: scale, panX: 10, panY: 10),
    );
    final source = TileSource(
      baseUrl: 'http://127.0.0.1:7801',
      docId: doc.docId,
      token: 'dev',
    );
    final info = TilePageInfo(
      index: page.index,
      pageBox: pageBox,
      epoch: manifest.epoch,
      contentTag: manifest.contentHash,
    );
    final first = source.visibleTiles(
      transformer: transformer,
      page: info,
      viewportWidth: 1000,
      viewportHeight: 800,
      devicePixelRatio: 1,
    );
    debugPrint('first draws=${first.length}');
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final draws = source.visibleTiles(
        transformer: transformer,
        page: info,
        viewportWidth: 1000,
        viewportHeight: 800,
        devicePixelRatio: 1,
      );
      if (draws.isNotEmpty) {
        debugPrint(
          'draws=${draws.length} image=${draws.first.image.width}x${draws.first.image.height} left=${draws.first.left} top=${draws.first.top} size=${draws.first.size}',
        );
        break;
      }
    }
    source.dispose();
  });
}
