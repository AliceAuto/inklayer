import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';

PageBox page(Rotation rotation) {
  return PageBox(
    index: 1,
    crop: const <double>[10, 20, 410, 620],
    rotation: rotation,
  );
}

void main() {
  group('CoordTransformer', () {
    test('round-trips canonical -> screen -> canonical for every rotation', () {
      for (final rotation in Rotation.values) {
        final transformer = CoordTransformer(
          page(rotation),
          const Viewport(scale: 1.7, panX: 33, panY: -12),
        );
        const samples = <List<double>>[
          <double>[0, 0],
          <double>[10.5, 20.25],
          <double>[400, 600],
        ];
        for (final sample in samples) {
          final screen = transformer.canonicalToScreen(sample[0], sample[1]);
          final back = transformer.screenToCanonical(screen.x, screen.y);
          expect((back.x - sample[0]).abs(), lessThan(0.01));
          expect((back.y - sample[1]).abs(), lessThan(0.01));
        }
      }
    });

    test('maps the canonical bottom-left to display top-left at rotate 90', () {
      final transformer = CoordTransformer(page(Rotation.r90));
      expect(transformer.toDisplay(0, 0), const Pt(0, 400));
      expect(transformer.toDisplay(400, 600), const Pt(600, 0));
      expect(transformer.displaySize, (width: 600.0, height: 400.0));
    });

    test('normalizes arbitrary rotation values', () {
      expect(normalizeRotation(-90), Rotation.r270);
      expect(normalizeRotation(450), Rotation.r90);
      expect(normalizeRotation(540), Rotation.r180);
      expect(normalizeRotation(44), Rotation.r0);
      expect(normalizeRotation(45), Rotation.r90);
      expect(normalizeRotation(double.nan), Rotation.r0);
    });

    test('produces an affine matrix consistent with canonicalToScreen', () {
      final transformer = CoordTransformer(
        page(Rotation.r270),
        const Viewport(scale: 2, panX: 10, panY: 5),
      );
      final matrix = transformer.canonicalMatrix();
      final screen = transformer.canonicalToScreen(40, 50);
      expect(matrix.a * 40 + matrix.c * 50 + matrix.e, closeTo(screen.x, 1e-6));
      expect(matrix.b * 40 + matrix.d * 50 + matrix.f, closeTo(screen.y, 1e-6));
    });

    test('converts screen rects to canonical rects', () {
      final transformer = CoordTransformer(page(Rotation.r0), const Viewport());
      final rect = transformer.screenRectToCanonical(
        const RectD(x: 10, y: 20, width: 100, height: 50),
      );
      expect(rect.x, closeTo(10, 1e-3));
      expect(rect.y, closeTo(600 - 70, 1e-3));
      expect(rect.width, closeTo(100, 1e-3));
      expect(rect.height, closeTo(50, 1e-3));
    });

    test('converts canonical rects to screen rects and back', () {
      for (final rotation in Rotation.values) {
        final transformer = CoordTransformer(
          page(rotation),
          const Viewport(scale: 2.5, panX: -7, panY: 11),
        );
        const canonical = RectD(x: 25, y: 40, width: 120, height: 80);
        final screen = transformer.canonicalRectToScreen(canonical);
        final back = transformer.screenRectToCanonical(screen);
        expect(back.x, closeTo(canonical.x, 0.01));
        expect(back.y, closeTo(canonical.y, 0.01));
        expect(back.width, closeTo(canonical.width, 0.01));
        expect(back.height, closeTo(canonical.height, 0.01));
      }
    });

    test('clamps scale through setViewport but not the constructor', () {
      final transformer = CoordTransformer(page(Rotation.r0));
      expect(transformer.scale, 1);
      transformer.setViewport(const Viewport(scale: 100, panX: 3, panY: 4));
      expect(transformer.scale, MAX_SCALE);
      expect(transformer.pan, const Pt(3, 4));
      transformer.setViewport(const Viewport(scale: -1));
      expect(transformer.scale, MIN_SCALE);
      final raw = CoordTransformer(
        page(Rotation.r0),
        const Viewport(scale: 1000),
      );
      expect(raw.scale, 1000);
    });

    test('quantize and clamp match the JS helpers', () {
      expect(COORD_QUANTUM, 0.001);
      expect(quantize(1.23456), closeTo(1.235, 1e-12));
      expect(quantize(-1.23456), closeTo(-1.235, 1e-12));
      expect(quantize(double.nan).isNaN, isTrue);
      expect(clamp(5, 0, 10), 5);
      expect(clamp(-1, 0, 10), 0);
      expect(clamp(11, 0, 10), 10);
      expect(clamp(double.nan, 0, 10).isNaN, isTrue);
    });
  });
}
