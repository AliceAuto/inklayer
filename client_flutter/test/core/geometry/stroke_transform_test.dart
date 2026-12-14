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

    final moved = translateStroke(
      stroke: stroke,
      id: 'new',
      dx: 5,
      dy: -3,
    );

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
}
