import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/shape_recognizer.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

InkPoint _point(double x, double y, [int t = 0]) =>
    InkPoint(x: x, y: y, pressure: 0.7, t: t);

List<InkPoint> _line(List<OffsetLike> points) {
  return <InkPoint>[
    for (var index = 0; index < points.length; index += 1)
      _point(points[index].x, points[index].y, index * 10),
  ];
}

class OffsetLike {
  const OffsetLike(this.x, this.y);
  final double x;
  final double y;
}

void main() {
  test('recognizes a nearly straight line', () {
    final raw = _line(<OffsetLike>[
      for (var index = 0; index <= 20; index += 1)
        OffsetLike(index * 5.0, math.sin(index / 3) * 0.8),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.line);
    expect(shape.points.length, greaterThanOrEqualTo(2));
    expect(shape.points.first.x, closeTo(0, 1));
    expect(shape.points.last.x, closeTo(100, 1));
  });

  test('recognizes an axis-aligned rectangle', () {
    final corners = <OffsetLike>[
      const OffsetLike(10, 10),
      const OffsetLike(110, 10),
      const OffsetLike(110, 70),
      const OffsetLike(10, 70),
      const OffsetLike(10, 10),
    ];
    final raw = <InkPoint>[];
    for (var edge = 0; edge < 4; edge += 1) {
      final a = corners[edge];
      final b = corners[edge + 1];
      for (var index = 0; index < 20; index += 1) {
        raw.add(
          _point(
            a.x + (b.x - a.x) * index / 20,
            a.y + (b.y - a.y) * index / 20,
            raw.length * 10,
          ),
        );
      }
    }
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.rectangle);
    final xs = shape.points.map((point) => point.x);
    final ys = shape.points.map((point) => point.y);
    expect(xs.reduce(math.min), closeTo(10, 1));
    expect(xs.reduce(math.max), closeTo(110, 1));
    expect(ys.reduce(math.min), closeTo(10, 1));
    expect(ys.reduce(math.max), closeTo(70, 1));
  });

  test('recognizes an ellipse', () {
    final raw = _line(<OffsetLike>[
      for (var index = 0; index <= 72; index += 1)
        OffsetLike(
          50 + 40 * math.cos(index / 72 * math.pi * 2),
          40 + 25 * math.sin(index / 72 * math.pi * 2),
        ),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.ellipse);
    expect(shape.points.length, greaterThan(80));
  });

  test('recognizes a triangle', () {
    final raw = _line(<OffsetLike>[
      for (var index = 0; index <= 20; index += 1)
        OffsetLike(80 * index / 20, 0),
      for (var index = 1; index <= 20; index += 1)
        OffsetLike(80 - 40 * index / 20, 60 * index / 20),
      for (var index = 1; index <= 22; index += 1)
        OffsetLike(40 - 40 * index / 22, 60 - 60 * index / 22),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.triangle);
  });

  test('recognizes a line with an arrow head', () {
    final raw = _line(<OffsetLike>[
      for (var index = 0; index <= 20; index += 1) OffsetLike(index * 5.0, 0),
      for (var index = 1; index <= 8; index += 1)
        OffsetLike(100 - index * 2.5, index * 2.5),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.arrow);
  });

  test('keeps a scribble as freehand', () {
    final raw = _line(<OffsetLike>[
      for (var index = 0; index < 60; index += 1)
        OffsetLike(index * 4.0, math.sin(index * 0.9) * 30),
    ]);
    expect(recognizeShape(raw), isNull);
  });
}
