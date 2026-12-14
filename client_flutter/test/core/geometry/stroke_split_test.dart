import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/stroke_split.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

InkPoint _p(double x, double y) => InkPoint(x: x, y: y, pressure: 1, t: 0);

void main() {
  test('erases the middle and keeps two fragments', () {
    final points = <InkPoint>[
      for (var index = 0; index <= 20; index += 1) _p(index.toDouble(), 0),
    ];
    final runs = survivingRuns(
      points,
      eraserX: 10,
      eraserY: 0,
      radius: 1,
      strokeWidth: 0,
    );
    expect(runs, hasLength(2));
    expect(runs.first.first.x, 0);
    expect(runs.first.last.x, lessThan(9));
    expect(runs.last.first.x, greaterThan(11));
    expect(runs.last.last.x, 20);
  });

  test('erases a dot as a single fragment removal', () {
    expect(
      survivingRuns(
        <InkPoint>[_p(5, 5)],
        eraserX: 5,
        eraserY: 5,
        radius: 2,
        strokeWidth: 1,
      ),
      isEmpty,
    );
  });

  test('keeps the whole stroke when the eraser misses it', () {
    final points = <InkPoint>[_p(0, 0), _p(10, 0)];
    final runs = survivingRuns(
      points,
      eraserX: 100,
      eraserY: 100,
      radius: 2,
      strokeWidth: 1,
    );
    expect(runs, hasLength(1));
    expect(runs.single, points);
  });
}
