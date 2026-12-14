import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/stroke_transform.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

void main() {
  test('translateStroke shifts every point and the bbox, keeping metadata', () {
    final stroke = Stroke(
      id: 'old',
      page: 2,
      tool: Tool.marker,
      color: 0x112233ff,
      width: 4.5,
      points: const <InkPoint>[
        InkPoint(x: 10, y: 20, pressure: 0.5, t: 0),
        InkPoint(x: 30, y: 40, pressure: 0.8, t: 12),
      ],
      bbox: const <double>[8, 18, 32, 42],
      created: 123,
      author: 'tester',
    );

    final moved = translateStroke(stroke: stroke, id: 'new', dx: 5, dy: -3);

    expect(moved.id, 'new');
    expect(moved.page, 2);
    expect(moved.tool, Tool.marker);
    expect(moved.color, 0x112233ff);
    expect(moved.width, 4.5);
    expect(moved.created, 123);
    expect(moved.author, 'tester');
    expect(moved.bbox, <double>[13, 15, 37, 39]);
    expect(moved.points.map((point) => point.x), <double>[15, 35]);
    expect(moved.points.map((point) => point.y), <double>[17, 37]);
    expect(moved.points.map((point) => point.pressure), <double>[0.5, 0.8]);
    expect(moved.points.map((point) => point.t), <int>[0, 12]);
  });

  test('translateStroke rebuilds a missing bbox from translated points', () {
    final stroke = Stroke(
      id: 'old',
      page: 1,
      tool: Tool.pen,
      color: 0x000000ff,
      width: 2,
      points: const <InkPoint>[
        InkPoint(x: 4, y: 6, pressure: 1, t: 0),
        InkPoint(x: 14, y: 16, pressure: 1, t: 4),
      ],
      bbox: const <double>[],
      created: 1,
      author: 'tester',
    );

    final moved = translateStroke(stroke: stroke, id: 'new', dx: 1, dy: 2);

    expect(moved.bbox.length, 4);
    expect(moved.bbox[0], lessThanOrEqualTo(5));
    expect(moved.bbox[2], greaterThanOrEqualTo(15));
  });

  test('scaleStroke scales points and width around the anchor', () {
    final stroke = Stroke(
      id: 'old',
      page: 1,
      tool: Tool.pen,
      color: 0x000000ff,
      width: 4,
      points: const <InkPoint>[
        InkPoint(x: 10, y: 20, pressure: 1, t: 0),
        InkPoint(x: 30, y: 40, pressure: 1, t: 10),
      ],
      bbox: const <double>[6, 16, 34, 44],
      created: 1,
      author: 'tester',
    );

    final scaled = scaleStroke(
      stroke: stroke,
      id: 'new',
      factor: 2,
      centerX: 20,
      centerY: 30,
    );

    expect(scaled.width, 8);
    expect(scaled.points[0].x, 0);
    expect(scaled.points[0].y, 10);
    expect(scaled.points[1].x, 40);
    expect(scaled.points[1].y, 50);
    expect(scaled.bbox[0], lessThan(0));
    expect(scaled.bbox[2], greaterThan(40));
  });

  test('rotateStroke turns a right-hand point to the up direction', () {
    final stroke = Stroke(
      id: 'old',
      page: 1,
      tool: Tool.pen,
      color: 0x000000ff,
      width: 2,
      points: const <InkPoint>[InkPoint(x: 30, y: 20, pressure: 1, t: 0)],
      bbox: const <double>[29, 19, 31, 21],
      created: 1,
      author: 'tester',
    );

    final rotated = rotateStroke(
      stroke: stroke,
      id: 'new',
      radians: math.pi / 2,
      centerX: 20,
      centerY: 20,
    );

    expect(rotated.points.single.x, closeTo(20, 1e-9));
    expect(rotated.points.single.y, closeTo(30, 1e-9));
    expect(rotated.width, 2);
  });
}
