import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/geometry/gestures.dart';

void main() {
  group('pinch gestures', () {
    test('keeps the anchored canonical point under the moving midpoint', () {
      final page = PageBox(
        index: 1,
        crop: const <double>[0, 0, 612, 792],
        rotation: Rotation.r0,
      );
      const startViewport = Viewport();
      const startMid = Pt(300, 400);
      const currentMid = Pt(350, 420);
      final viewport = pinchToViewport(
        page,
        startViewport,
        startMid,
        currentMid,
        2,
      );
      expect(viewport.scale, 2);
      final anchor = CoordTransformer(
        page,
        startViewport,
      ).screenToCanonical(startMid.x, startMid.y);
      final mapped = CoordTransformer(
        page,
        viewport,
      ).screenToCanonical(currentMid.x, currentMid.y);
      expect(mapped.x, closeTo(anchor.x, 0.01));
      expect(mapped.y, closeTo(anchor.y, 0.01));
    });

    test('works on rotated pages', () {
      final page = PageBox(
        index: 1,
        crop: const <double>[10, 20, 410, 620],
        rotation: Rotation.r90,
      );
      const start = Viewport(scale: 0.8, panX: 40, panY: 25);
      const mid = Pt(200, 300);
      const moved = Pt(230, 260);
      final viewport = pinchToViewport(page, start, mid, moved, 1.5);
      final before = CoordTransformer(
        page,
        start,
      ).screenToCanonical(mid.x, mid.y);
      final after = CoordTransformer(
        page,
        viewport,
      ).screenToCanonical(moved.x, moved.y);
      expect(after.x, closeTo(before.x, 0.01));
      expect(after.y, closeTo(before.y, 0.01));
      expect(viewport.scale, closeTo(1.2, 1e-5));
    });

    test('clamps the resulting scale', () {
      final page = PageBox(
        index: 0,
        crop: const <double>[0, 0, 100, 100],
        rotation: Rotation.r0,
      );
      final zoomed = pinchToViewport(
        page,
        const Viewport(),
        const Pt(10, 10),
        const Pt(20, 20),
        1000,
      );
      expect(zoomed.scale, MAX_SCALE);
      final shrunk = pinchToViewport(
        page,
        const Viewport(),
        const Pt(10, 10),
        const Pt(20, 20),
        0.0001,
      );
      expect(shrunk.scale, MIN_SCALE);
    });

    test('computes midpoints and distances', () {
      expect(midpoint(const Pt(0, 0), const Pt(4, 10)), const Pt(2, 5));
      expect(distance(const Pt(0, 0), const Pt(3, 4)), 5);
      expect(distance(const Pt(3, 4), const Pt(0, 0)), 5);
      expect(distance(const Pt(1, 1), const Pt(1, 1)), 0);
    });
  });
}
