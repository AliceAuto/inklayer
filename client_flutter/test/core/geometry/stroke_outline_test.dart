import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/geometry/stroke_outline.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

InkPoint point(double x, double y, [double pressure = 1]) {
  return InkPoint(x: x, y: y, pressure: pressure, t: 0);
}

/// Deterministic pseudo-random stroke; no Random in tests.
List<InkPoint> scribble(int length, int seed) {
  final points = <InkPoint>[];
  var state = seed;
  double next() {
    state = (state * 1103515245 + 12345) % 2147483648;
    return state / 2147483648;
  }

  for (var index = 0; index < length; index += 1) {
    points.add(
      InkPoint(
        x: index * 1.7 + next() * 3,
        y: math.sin(index / 4) * 18 + next() * 3,
        pressure: next(),
        t: index,
      ),
    );
  }
  return points;
}

void expectSameOutline(List<Pt> actual, List<Pt> expected) {
  expect(actual.length, expected.length);
  for (var index = 0; index < expected.length; index += 1) {
    expect(actual[index].x, closeTo(expected[index].x, 1e-9));
    expect(actual[index].y, closeTo(expected[index].y, 1e-9));
  }
}

class _RecordingSink implements PathSink {
  final List<List<double>> commands = <List<double>>[];

  @override
  void beginPath() => commands.add(<double>[-1]);

  @override
  void moveTo(double x, double y) => commands.add(<double>[0, x, y]);

  @override
  void lineTo(double x, double y) => commands.add(<double>[1, x, y]);

  @override
  void closePath() => commands.add(<double>[2]);
}

void main() {
  group('strokeOutline', () {
    test('renders a tap as a full circle', () {
      final outline = strokeOutline(<InkPoint>[point(10, 20)], 4);
      expect(outline.length, 20);
      for (final vertex in outline) {
        final dx = vertex.x - 10;
        final dy = vertex.y - 20;
        expect(math.sqrt(dx * dx + dy * dy), closeTo(2, 1e-5));
      }
    });

    test('renders a two-point dash as a closed capsule', () {
      final outline = strokeOutline(<InkPoint>[point(0, 0), point(6, 0)], 4);
      expect(outline.length, greaterThan(10));
      final xs = outline.map((vertex) => vertex.x);
      final ys = outline.map((vertex) => vertex.y);
      expect(xs.reduce(math.min), lessThan(0));
      expect(xs.reduce(math.max), greaterThan(6));
      expect(ys.reduce(math.min), lessThan(-1.9));
      expect(ys.reduce(math.max), greaterThan(1.9));
      expect(
        outline.every((vertex) => vertex.x.isFinite && vertex.y.isFinite),
        isTrue,
      );
    });

    test('produces a closed outline for a longer stroke', () {
      final points = <InkPoint>[
        for (var index = 0; index < 20; index += 1)
          point(index * 4, math.sin(index / 3) * 10),
      ];
      final outline = strokeOutline(points, 3);
      expect(outline.length, greaterThan(20));
      expect(
        outline.every((vertex) => vertex.x.isFinite && vertex.y.isFinite),
        isTrue,
      );
    });

    test('keeps a long straight stroke finite and width-bounded', () {
      final points = <InkPoint>[
        for (var index = 0; index < 5000; index += 1)
          point(index * 0.8, 40, 0.85),
      ];
      final outline = strokeOutline(points, 2.4);
      expect(outline.length, greaterThan(100));
      expect(
        outline.every((vertex) => vertex.x.isFinite && vertex.y.isFinite),
        isTrue,
      );
      final ys = outline.map((vertex) => vertex.y);
      expect(ys.reduce(math.min), closeTo(40 - 1.2, 0.5));
      expect(ys.reduce(math.max), closeTo(40 + 1.2, 0.5));
      final xs = outline.map((vertex) => vertex.x);
      expect(xs.reduce(math.min), greaterThanOrEqualTo(-1.2));
      expect(xs.reduce(math.max), lessThanOrEqualTo(4999 * 0.8 + 1.2));
    });

    test('returns no outline for an empty or non-finite stroke', () {
      expect(strokeOutline(<InkPoint>[], 3), isEmpty);
      expect(strokeOutline(<InkPoint>[point(double.nan, 0)], 3), isEmpty);
    });

    test('dedupes samples closer than 0.05 pt', () {
      final outline = strokeOutline(<InkPoint>[
        point(0, 0),
        point(0.01, 0),
        point(0.02, 0),
        point(5, 0),
      ], 2);
      expectSameOutline(
        outline,
        strokeOutline(<InkPoint>[point(0, 0), point(5, 0)], 2),
      );
    });
  });

  group('LiveOutline', () {
    // The whole point of the incremental path is that it is invisible: the pen
    // must not show a shape that differs from what the PDF baker writes.
    test('matches the batch algorithm at every prefix of a stroke', () {
      final points = scribble(60, 7);
      final live = LiveOutline(3.5);
      for (var length = 1; length <= points.length; length += 1) {
        live.push(points[length - 1]);
        expectSameOutline(
          live.polygon(),
          strokeOutline(points.sublist(0, length), 3.5),
        );
      }
    });

    test('matches the batch algorithm for a single tap', () {
      final live = LiveOutline(4)..push(point(10, 20));
      expectSameOutline(
        live.polygon(),
        strokeOutline(<InkPoint>[point(10, 20)], 4),
      );
    });

    test('dedupes exactly like the batch algorithm', () {
      final points = <InkPoint>[
        point(0, 0),
        point(0.01, 0),
        point(0.02, 0),
        point(5, 0),
      ];
      final live = LiveOutline(2);
      for (final sample in points) {
        live.push(sample);
      }
      expect(live.size, 2);
      expectSameOutline(live.polygon(), strokeOutline(points, 2));
    });

    test('ignores non-finite samples without poisoning the outline', () {
      final live = LiveOutline(2)..push(point(0, 0));
      expect(
        live.push(InkPoint(x: double.nan, y: 0, pressure: 1, t: 0)),
        isFalse,
      );
      live.push(point(6, 0));
      expectSameOutline(
        live.polygon(),
        strokeOutline(<InkPoint>[point(0, 0), point(6, 0)], 2),
      );
    });

    test('traces the same path as its polygon', () {
      final points = scribble(25, 3);
      final live = LiveOutline(3);
      for (final sample in points) {
        live.push(sample);
      }
      final sink = _RecordingSink();
      live.trace(sink);
      final polygon = live.polygon();
      final drawn = sink.commands
          .where((entry) => entry[0] == 0 || entry[0] == 1)
          .toList();
      // `polygon()` drops a final point that lands back on the start; `trace()`
      // keeps it as a zero-length closing segment. Same geometry, one extra
      // point.
      expect(
        drawn.length == polygon.length || drawn.length == polygon.length + 1,
        isTrue,
      );
      for (var index = 0; index < polygon.length; index += 1) {
        expect(drawn[index][1], closeTo(polygon[index].x, 1e-9));
        expect(drawn[index][2], closeTo(polygon[index].y, 1e-9));
      }
      if (drawn.length == polygon.length + 1) {
        expect(drawn[polygon.length][1], closeTo(polygon[0].x, 0.01));
        expect(drawn[polygon.length][2], closeTo(polygon[0].y, 0.01));
      }
    });

    test('resumes from a growing list without re-feeding old points', () {
      final points = scribble(40, 11);
      final live = LiveOutline(2.5);
      live.feed(points.sublist(0, 10));
      live.feed(points.sublist(0, 25));
      expect(live.consumed, 25);
      expectSameOutline(
        live.polygon(),
        strokeOutline(points.sublist(0, 25), 2.5),
      );
    });

    test('resets its state and width', () {
      final live = LiveOutline(3)..push(point(0, 0));
      live.push(point(10, 10));
      live.reset(5);
      expect(live.size, 0);
      expect(live.consumed, 0);
      expect(live.polygon(), isEmpty);
      live.push(point(2, 3));
      expectSameOutline(
        live.polygon(),
        strokeOutline(<InkPoint>[point(2, 3)], 5),
      );
    });
  });
}
