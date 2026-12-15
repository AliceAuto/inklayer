import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/geometry/selection_box.dart';

void main() {
  test('SelectionBox reports size, center and canonical corners', () {
    const box = SelectionBox(minX: 10, minY: 20, maxX: 110, maxY: 80);
    expect(box.width, 100);
    expect(box.height, 60);
    expect(box.center.x, 60);
    expect(box.center.y, 50);
    expect(box.corners.length, 4);
    expect(box.corners.first.x, 10);
    expect(box.corners.first.y, 20);
    expect(box.corners.last.x, 10);
    expect(box.corners.last.y, 80);
    expect(box.isEmpty, isFalse);
  });

  test('SelectionPreview scales around its anchor', () {
    const preview = SelectionPreview(scale: 2, scaleAnchor: Pt(10, 10));
    final point = preview.apply(const Pt(20, 30));
    expect(point.x, closeTo(30, 1e-9));
    expect(point.y, closeTo(50, 1e-9));
  });

  test('SelectionPreview rotates counter-clockwise around its center', () {
    const preview = SelectionPreview(
      rotation: math.pi / 2,
      rotationCenter: Pt(0, 0),
    );
    final point = preview.apply(const Pt(10, 0));
    expect(point.x, closeTo(0, 1e-9));
    expect(point.y, closeTo(10, 1e-9));
  });

  test('SelectionPreview translates last', () {
    const preview = SelectionPreview(offset: Pt(5, -3));
    final point = preview.apply(const Pt(1, 2));
    expect(point.x, 6);
    expect(point.y, -1);
  });

  test('identity preview leaves points untouched', () {
    const preview = SelectionPreview();
    expect(preview.isIdentity, isTrue);
    final point = preview.apply(const Pt(3.5, -2.5));
    expect(point.x, 3.5);
    expect(point.y, -2.5);
  });
}
