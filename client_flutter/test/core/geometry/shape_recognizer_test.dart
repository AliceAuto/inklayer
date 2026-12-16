import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/shape_recognizer.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

InkPoint _point(double x, double y, [int t = 0, double pressure = 0.7]) =>
    InkPoint(x: x, y: y, pressure: pressure, t: t);

List<InkPoint> _stroke(List<_P> points) {
  return <InkPoint>[
    for (var index = 0; index < points.length; index += 1)
      _point(points[index].x, points[index].y, index * 10),
  ];
}

class _P {
  const _P(this.x, this.y);
  final double x;
  final double y;
}

List<_P> _rect(
  double cx,
  double cy,
  double width,
  double height,
  double degrees, {
  int perEdge = 20,
}) {
  final rad = degrees * math.pi / 180;
  final cos = math.cos(rad);
  final sin = math.sin(rad);
  _P map(double u, double v) =>
      _P(cx + u * cos - v * sin, cy + u * sin + v * cos);
  final halfWidth = width / 2;
  final halfHeight = height / 2;
  final corners = <_P>[
    map(-halfWidth, -halfHeight),
    map(halfWidth, -halfHeight),
    map(halfWidth, halfHeight),
    map(-halfWidth, halfHeight),
  ];
  return <_P>[
    for (var edge = 0; edge < 4; edge += 1)
      for (var index = 0; index < perEdge; index += 1)
        _P(
          corners[edge].x +
              (corners[(edge + 1) % 4].x - corners[edge].x) * index / perEdge,
          corners[edge].y +
              (corners[(edge + 1) % 4].y - corners[edge].y) * index / perEdge,
        ),
    corners.first,
  ];
}

List<_P> _ellipse(
  double cx,
  double cy,
  double rx,
  double ry,
  double degrees, {
  int steps = 96,
}) {
  final rad = degrees * math.pi / 180;
  final cos = math.cos(rad);
  final sin = math.sin(rad);
  return <_P>[
    for (var index = 0; index <= steps; index += 1)
      _ellipsePoint(cx, cy, rx, ry, cos, sin, math.pi * 2 * index / steps),
  ];
}

_P _ellipsePoint(
  double cx,
  double cy,
  double rx,
  double ry,
  double cos,
  double sin,
  double angle,
) {
  final u = rx * math.cos(angle);
  final v = ry * math.sin(angle);
  return _P(cx + u * cos - v * sin, cy + u * sin + v * cos);
}

/// Normalized radial deviation of [point] from the ideal rotated ellipse.
double _ellipseDeviation(
  InkPoint point,
  double cx,
  double cy,
  double rx,
  double ry,
  double degrees,
) {
  final rad = degrees * math.pi / 180;
  final cos = math.cos(rad);
  final sin = math.sin(rad);
  final dx = point.x - cx;
  final dy = point.y - cy;
  final u = dx * cos + dy * sin;
  final v = -dx * sin + dy * cos;
  final nx = u / rx;
  final ny = v / ry;
  return (math.sqrt(nx * nx + ny * ny) - 1).abs();
}

double _distance(InkPoint point, _P target) {
  final dx = point.x - target.x;
  final dy = point.y - target.y;
  return math.sqrt(dx * dx + dy * dy);
}

void main() {
  test('recognizes a nearly straight line', () {
    final raw = _stroke(<_P>[
      for (var index = 0; index <= 20; index += 1)
        _P(index * 5.0, math.sin(index / 3) * 0.8),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.line);
    expect(shape.points.length, greaterThanOrEqualTo(2));
    expect(shape.points.first.x, closeTo(0, 1));
    expect(shape.points.last.x, closeTo(100, 1));
  });

  test('snaps a near-horizontal line to the page axis', () {
    final raw = _stroke(<_P>[
      for (var index = 0; index <= 40; index += 1)
        _P(index * 5.0, 40 + index * 0.18),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.line);
    final ys = shape.points.map((point) => point.y);
    expect(ys.reduce(math.max) - ys.reduce(math.min), lessThan(0.01));
  });

  test('keeps a deliberately slanted line slanted', () {
    final raw = _stroke(<_P>[
      for (var index = 0; index <= 40; index += 1) _P(index * 5.0, index * 1.5),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.line);
    final ys = shape.points.map((point) => point.y);
    expect(ys.reduce(math.max) - ys.reduce(math.min), greaterThan(40));
  });

  test('recognizes an axis-aligned rectangle', () {
    final raw = _stroke(_rect(60, 40, 100, 60, 0));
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

  test('recognizes a rotated rectangle', () {
    const cx = 120.0;
    const cy = 90.0;
    const width = 160.0;
    const height = 70.0;
    const degrees = 28.0;
    final raw = _stroke(_rect(cx, cy, width, height, degrees));
    final shape = recognizeShape(raw);
    expect(shape, isNotNull, reason: 'rotated rectangle should snap');
    expect(shape!.kind, RecognizedShapeKind.rectangle);
    expect(shape.points.length, 65);
    final corners = <InkPoint>[
      for (var index = 0; index < 4; index += 1) shape.points[index * 16],
    ];
    final rad = degrees * math.pi / 180;
    final cos = math.cos(rad);
    final sin = math.sin(rad);
    final halfWidth = width / 2;
    final halfHeight = height / 2;
    final expected = <_P>[
      _P(
        cx + (-halfWidth) * cos - (-halfHeight) * sin,
        cy + (-halfWidth) * sin + (-halfHeight) * cos,
      ),
      _P(
        cx + halfWidth * cos - (-halfHeight) * sin,
        cy + halfWidth * sin + (-halfHeight) * cos,
      ),
      _P(
        cx + halfWidth * cos - halfHeight * sin,
        cy + halfWidth * sin + halfHeight * cos,
      ),
      _P(
        cx + (-halfWidth) * cos - halfHeight * sin,
        cy + (-halfWidth) * sin + halfHeight * cos,
      ),
    ];
    for (final target in expected) {
      final nearest = corners.map((corner) => _distance(corner, target));
      expect(nearest.reduce(math.min), lessThan(3.0));
    }
  });

  test('recognizes an ellipse', () {
    final raw = _stroke(_ellipse(50, 40, 40, 25, 0));
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.ellipse);
    expect(shape.points.length, greaterThan(80));
  });

  test('recognizes a rotated ellipse', () {
    const cx = 120.0;
    const cy = 80.0;
    const rx = 60.0;
    const ry = 24.0;
    const degrees = 37.0;
    final raw = _stroke(_ellipse(cx, cy, rx, ry, degrees));
    final shape = recognizeShape(raw);
    expect(shape, isNotNull, reason: 'rotated ellipse should snap');
    expect(shape!.kind, RecognizedShapeKind.ellipse);
    for (final point in shape.points) {
      expect(_ellipseDeviation(point, cx, cy, rx, ry, degrees), lessThan(0.08));
    }
  });

  test('recognizes a triangle', () {
    final raw = _stroke(<_P>[
      for (var index = 0; index <= 20; index += 1) _P(80 * index / 20, 0),
      for (var index = 1; index <= 20; index += 1)
        _P(80 - 40 * index / 20, 60 * index / 20),
      for (var index = 1; index <= 22; index += 1)
        _P(40 - 40 * index / 22, 60 - 60 * index / 22),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.triangle);
  });

  test('recognizes a rhombus as a four-corner polygon', () {
    final raw = _stroke(<_P>[
      for (var index = 0; index < 20; index += 1)
        _P(50 + 50 * index / 20, 10 + 40 * index / 20),
      for (var index = 0; index < 20; index += 1)
        _P(100 - 50 * index / 20, 50 + 40 * index / 20),
      for (var index = 0; index < 20; index += 1)
        _P(50 - 50 * index / 20, 90 - 40 * index / 20),
      for (var index = 0; index <= 20; index += 1)
        _P(0 + 50 * index / 20, 50 - 40 * index / 20),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.polygon);
    expect(shape.points.length, 73);
    final vertices = <InkPoint>[
      for (var index = 0; index < 4; index += 1) shape.points[index * 18],
    ];
    final expected = <_P>[
      const _P(50, 10),
      const _P(100, 50),
      const _P(50, 90),
      const _P(0, 50),
    ];
    for (final target in expected) {
      final nearest = vertices.map((vertex) => _distance(vertex, target));
      expect(nearest.reduce(math.min), lessThan(3.0));
    }
  });

  test('recognizes a pentagon as a five-corner polygon', () {
    final vertices = <_P>[
      for (var index = 0; index < 5; index += 1)
        _P(
          100 + 55 * math.cos(-math.pi / 2 + math.pi * 2 * index / 5),
          100 + 55 * math.sin(-math.pi / 2 + math.pi * 2 * index / 5),
        ),
    ];
    final points = <_P>[
      for (var edge = 0; edge < 5; edge += 1)
        for (var index = 0; index < 16; index += 1)
          _P(
            vertices[edge].x +
                (vertices[(edge + 1) % 5].x - vertices[edge].x) * index / 16,
            vertices[edge].y +
                (vertices[(edge + 1) % 5].y - vertices[edge].y) * index / 16,
          ),
      vertices.first,
    ];
    final shape = recognizeShape(_stroke(points));
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.polygon);
    expect(shape.points.length, 5 * 18 + 1);
  });

  test('recognizes a line with an arrow head', () {
    final raw = _stroke(<_P>[
      for (var index = 0; index <= 20; index += 1) _P(index * 5.0, 0),
      for (var index = 1; index <= 8; index += 1)
        _P(100 - index * 2.5, index * 2.5),
    ]);
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.arrow);
  });

  test('keeps a scribble as freehand', () {
    final raw = _stroke(<_P>[
      for (var index = 0; index < 60; index += 1)
        _P(index * 4.0, math.sin(index * 0.9) * 30),
    ]);
    expect(recognizeShape(raw), isNull);
  });

  test('respects the zoom-aware minimum size', () {
    final raw = _stroke(_rect(10, 10, 7, 5, 0, perEdge: 12));
    expect(recognizeShape(raw), isNull);
    final shape = recognizeShape(
      raw,
      options: const ShapeRecognitionOptions(minDiagonal: 1),
    );
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.rectangle);
  });

  test('uses robust pressure and monotonic timestamps', () {
    final raw = <InkPoint>[
      for (var index = 0; index <= 20; index += 1)
        _point(index * 5.0, 10, index * 10, index == 9 ? 1.0 : 0.4),
    ];
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.points.first.pressure, closeTo(0.4, 0.001));
    var previous = -1;
    for (final point in shape.points) {
      expect(point.t, greaterThanOrEqualTo(previous));
      previous = point.t;
    }
    expect(previous, closeTo(200, 1));
  });

  test('snaps a wobbly hand-drawn circle to an ellipse', () {
    final random = math.Random(11);
    final raw = <InkPoint>[
      for (var index = 0; index <= 110; index += 1)
        () {
          final angle = math.pi * 2 * index / 110;
          final radius =
              55 +
              12 * math.sin(3 * angle + 0.4) +
              (random.nextDouble() * 2 - 1) * 6;
          return _point(
            150 + radius * math.cos(angle),
            150 + radius * math.sin(angle),
            index * 6,
          );
        }(),
    ];
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.ellipse);
  });

  test('snaps a noisy rounded triangle instead of keeping ink', () {
    final random = math.Random(5);
    final vertices = <_P>[
      const _P(120, 30),
      const _P(182, 150),
      const _P(58, 150),
    ];
    final raw = <InkPoint>[];
    for (var edge = 0; edge < 3; edge += 1) {
      final a = vertices[edge];
      final b = vertices[(edge + 1) % 3];
      for (var index = 0; index < 24; index += 1) {
        final t = index / 24;
        raw.add(
          _point(
            a.x + (b.x - a.x) * t + (random.nextDouble() * 2 - 1) * 3,
            a.y + (b.y - a.y) * t + (random.nextDouble() * 2 - 1) * 3,
            raw.length * 6,
          ),
        );
      }
    }
    raw.add(_point(raw.first.x, raw.first.y, raw.length * 6));
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(
      shape!.kind,
      anyOf(
        RecognizedShapeKind.triangle,
        RecognizedShapeKind.polygon,
        RecognizedShapeKind.ellipse,
      ),
    );
  });

  test('closes a rectangle with a visible gap at the start', () {
    final corners = <_P>[
      const _P(50, 50),
      const _P(250, 50),
      const _P(250, 150),
      const _P(50, 150),
    ];
    final raw = <InkPoint>[];
    for (var edge = 0; edge < 4; edge += 1) {
      final a = corners[edge];
      final b = corners[(edge + 1) % 4];
      // The final edge stops at 80%, leaving a gap at the top-left corner.
      final steps = edge == 3 ? 16 : 20;
      for (var index = 0; index < steps; index += 1) {
        final t = index / 20;
        raw.add(
          _point(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, raw.length * 6),
        );
      }
    }
    final shape = recognizeShape(raw);
    expect(shape, isNotNull);
    expect(shape!.kind, RecognizedShapeKind.rectangle);
  });
}
