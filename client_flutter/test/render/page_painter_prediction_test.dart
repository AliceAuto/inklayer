import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';
import 'package:inklayer_flutter/src/render/ink_page.dart';
import 'package:inklayer_flutter/src/render/page_painter.dart';
import 'package:inklayer_flutter/src/render/tile_source.dart';

class _NoTiles extends TileSource {
  _NoTiles()
    : super(baseUrl: 'http://127.0.0.1:1', docId: 'doc', token: 'token');

  @override
  List<TileDraw> visibleTiles({
    required CoordTransformer transformer,
    required TilePageInfo page,
    required double viewportWidth,
    required double viewportHeight,
    required double devicePixelRatio,
  }) {
    return const <TileDraw>[];
  }
}

InkPoint _p(double x, double y) => InkPoint(x: x, y: y, pressure: 0.8, t: 0);

Future<Uint8List> _render(
  InkPageModel ink,
  CoordTransformer transformer,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final page = PageBox(
    index: 1,
    crop: const <double>[0, 0, 200, 200],
    rotation: Rotation.r0,
  );
  PagePainter(
    transformer: transformer,
    tilePage: TilePageInfo(
      index: 1,
      pageBox: page,
      epoch: 0,
      contentTag: 'test',
    ),
    tileSource: _NoTiles(),
    ink: ink,
    devicePixelRatio: 1,
    repaint: ink,
  ).paint(canvas, const ui.Size(400, 400));
  final image = await recorder.endRecording().toImage(400, 400);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  return data!.buffer.asUint8List();
}

int _red(Uint8List pixels, int width, double x, double y) {
  final index = ((y.round() * width) + x.round()) * 4;
  return pixels[index];
}

void main() {
  test('PagePainter actually rasterizes the predicted tail', () async {
    final page = PageBox(
      index: 1,
      crop: const <double>[0, 0, 200, 200],
      rotation: Rotation.r0,
    );
    final transformer = CoordTransformer(
      page,
      const Viewport(scale: 1, panX: 50, panY: 50),
    );
    final ink = InkPageModel();
    addTearDown(ink.dispose);

    // A short horizontal tail in canonical space. Width 12 makes the
    // rasterized pixels unambiguous even at 55% prediction opacity.
    ink.setPrediction(
      PredictedInk(
        points: <InkPoint>[_p(100, 100), _p(112, 100), _p(124, 100)],
        tool: Tool.marker,
        color: 0x111827ff,
        width: 12,
      ),
    );

    final withPrediction = await _render(ink, transformer);
    final sample = transformer.canonicalToScreen(118, 100);
    final predictedRed = _red(withPrediction, 400, sample.x, sample.y);
    expect(
      predictedRed,
      lessThan(245),
      reason: 'predicted tail must be visible on the rasterized page',
    );

    ink.setPrediction(null);
    final withoutPrediction = await _render(ink, transformer);
    final plainRed = _red(withoutPrediction, 400, sample.x, sample.y);
    expect(plainRed, greaterThan(245));
  });
}
