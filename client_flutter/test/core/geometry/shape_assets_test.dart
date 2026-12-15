import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/shape_assets.dart';

void main() {
  test('every asset emits finite ink inside its box', () {
    for (final kind in ShapeAssetKind.values) {
      final points = shapeAssetPoints(
        kind,
        centerX: 100,
        centerY: 200,
        width: 120,
        height: 80,
      );
      expect(points.length, greaterThanOrEqualTo(2), reason: kind.name);
      for (final point in points) {
        expect(point.x.isFinite, isTrue, reason: kind.name);
        expect(point.y.isFinite, isTrue, reason: kind.name);
        expect(point.x, inInclusiveRange(40 - 0.001, 160 + 0.001));
        expect(point.y, inInclusiveRange(160 - 0.001, 240 + 0.001));
        expect(point.pressure, closeTo(0.75, 1e-9));
      }
      var previous = -1;
      for (final point in points) {
        expect(point.t, greaterThanOrEqualTo(previous), reason: kind.name);
        previous = point.t;
      }
      expect(points.last.t, 240, reason: kind.name);
    }
  });

  test('closed assets return to their first point', () {
    for (final kind in ShapeAssetKind.values) {
      final points = shapeAssetPoints(
        kind,
        centerX: 0,
        centerY: 0,
        width: 100,
        height: 100,
      );
      if (kind.closed) {
        expect(points.first.x, closeTo(points.last.x, 1e-6), reason: kind.name);
        expect(points.first.y, closeTo(points.last.y, 1e-6), reason: kind.name);
      } else {
        expect(points.first == points.last, isFalse, reason: kind.name);
      }
    }
  });

  test('line stays on the horizontal midline', () {
    final points = shapeAssetPoints(
      ShapeAssetKind.line,
      centerX: 10,
      centerY: 20,
      width: 100,
      height: 50,
    );
    for (final point in points) {
      expect(point.y, closeTo(20, 1e-9));
    }
    expect(points.first.x, closeTo(-40, 1e-9));
    expect(points.last.x, closeTo(60, 1e-9));
  });

  test('arrow ends with a symmetric head around the tip', () {
    final points = shapeAssetPoints(
      ShapeAssetKind.arrow,
      centerX: 0,
      centerY: 0,
      width: 100,
      height: 100,
    );
    final tipX = 50.0;
    expect(points.any((point) => (point.x - tipX).abs() < 1e-6), isTrue);
    final headPoints = points.where((point) => point.x > tipX - 25).toList();
    expect(headPoints.length, greaterThanOrEqualTo(3));
    final top = headPoints.map((point) => point.y).reduce(math.max);
    final bottom = headPoints.map((point) => point.y).reduce(math.min);
    expect(top, closeTo(-bottom, 1e-6));
    expect(top, greaterThan(5));
  });

  test('assets are centered on the requested point', () {
    for (final kind in <ShapeAssetKind>[
      ShapeAssetKind.rectangle,
      ShapeAssetKind.ellipse,
      ShapeAssetKind.circle,
      ShapeAssetKind.triangle,
      ShapeAssetKind.diamond,
      ShapeAssetKind.pentagon,
      ShapeAssetKind.hexagon,
      ShapeAssetKind.star,
    ]) {
      final points = shapeAssetPoints(
        kind,
        centerX: 25,
        centerY: -15,
        width: 80,
        height: 80,
      );
      final minX = points.map((point) => point.x).reduce(math.min);
      final maxX = points.map((point) => point.x).reduce(math.max);
      final minY = points.map((point) => point.y).reduce(math.min);
      final maxY = points.map((point) => point.y).reduce(math.max);
      expect((minX + maxX) / 2, closeTo(25, 1e-6), reason: kind.name);
      expect((minY + maxY) / 2, closeTo(-15, 1e-6), reason: kind.name);
    }
  });

  test('rejects degenerate extents', () {
    expect(
      shapeAssetPoints(
        ShapeAssetKind.rectangle,
        centerX: 0,
        centerY: 0,
        width: 0,
      ),
      isEmpty,
    );
  });
}
