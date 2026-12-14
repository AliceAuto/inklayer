import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/render/ink_page.dart';
import 'package:inklayer_flutter/src/render/page_painter.dart';

class _Never extends Listenable {
  const _Never();
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}

Future<Uint8List> _render({
  required CoordTransformer transformer,
  required InkPageModel ink,
  Pt? eraser,
  List<Pt> lasso = const <Pt>[],
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  InkOverlayPainter(
    transformer: transformer,
    ink: ink,
    repaint: const _Never(),
    eraserPosition: eraser,
    eraserRadiusPx: 20,
    lassoPoints: lasso,
  ).paint(canvas, const ui.Size(400, 400));
  final image = await recorder.endRecording().toImage(400, 400);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  test(
    'eraser preview draws a screen-space circle at the hit radius',
    () async {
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

      final without = await _render(transformer: transformer, ink: ink);
      final withCircle = await _render(
        transformer: transformer,
        ink: ink,
        eraser: const Pt(150, 150),
      );

      int alpha(Uint8List data, double x, double y) {
        final index = ((y.round() * 400) + x.round()) * 4;
        return data[index + 3];
      }

      expect(alpha(without, 150, 150), 0);
      expect(alpha(withCircle, 150, 150), greaterThan(0));
    },
  );

  test('lasso path paints a visible selection region', () async {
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

    final lasso = const <Pt>[
      Pt(100, 100),
      Pt(220, 100),
      Pt(220, 220),
      Pt(100, 220),
    ];
    final data = await _render(
      transformer: transformer,
      ink: ink,
      lasso: lasso,
    );
    int alpha(double x, double y) {
      final index = ((y.round() * 400) + x.round()) * 4;
      return data[index + 3];
    }

    expect(alpha(160, 160), greaterThan(0));
    expect(alpha(20, 20), 0);
  });
}
