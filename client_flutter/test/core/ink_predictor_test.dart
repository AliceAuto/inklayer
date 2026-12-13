import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/gestures/ink_predictor.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

InkPoint point(double x, double y, {int t = 0, double pressure = 0.8}) {
  return InkPoint(x: x, y: y, pressure: pressure, t: t);
}

void main() {
  group('InkPredictor', () {
    test('needs at least three real samples', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 1000);
      predictor.add(point(1, 0), 5000);
      expect(predictor.predict(scale: 1, horizonMs: 8), isNull);
      predictor.add(point(2, 0), 9000);
      expect(predictor.predict(scale: 1, horizonMs: 8), isNotNull);
    });

    test('extends a steady fast stroke in the movement direction', () {
      final predictor = InkPredictor();
      predictor.add(point(10, 10), 1000);
      predictor.add(point(12, 10), 5000);
      predictor.add(point(14, 10), 9000);
      final tail = predictor.predict(scale: 1, horizonMs: 8);
      expect(tail, isNotNull);
      expect(tail!.length, 3);
      expect(tail.first.x, 14);
      expect(tail[1].x, greaterThan(tail.first.x));
      expect(tail[2].x, greaterThan(tail[1].x));
      expect(tail[2].x, lessThanOrEqualTo(14 + 10.0001));
    });

    test('does not predict through a sharp corner', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 1000);
      predictor.add(point(8, 0), 5000);
      predictor.add(point(8, 8), 9000);
      expect(predictor.predict(scale: 1, horizonMs: 8), isNull);
    });

    test('does not predict slow or stationary movement', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 1000);
      predictor.add(point(0.02, 0), 9000);
      predictor.add(point(0.04, 0), 17000);
      expect(predictor.predict(scale: 1, horizonMs: 8), isNull);
    });

    test('caps the lead in screen pixels at high zoom', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 1000);
      predictor.add(point(5, 0), 5000);
      predictor.add(point(10, 0), 9000);
      final tail = predictor.predict(
        scale: 4,
        horizonMs: 8,
        maxLeadPx: 7,
        allowLongLead: false,
      );
      expect(tail, isNotNull);
      expect(tail![2].x - tail.first.x, lessThanOrEqualTo(7 / 4 + 0.001));
    });

    test('ignores duplicate timestamps', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 1000);
      predictor.add(point(2, 0), 5000);
      predictor.add(point(4, 0), 5000);
      expect(predictor.predict(scale: 1, horizonMs: 8), isNull);
    });
    test('PID lead controller stays near unity on steady motion', () {
      final predictor = InkPredictor();
      for (var index = 0; index < 8; index += 1) {
        predictor.add(point(index * 8.0, 0), index * 8000);
        if (index >= 2) predictor.predict(scale: 1, horizonMs: 8);
      }
      expect(predictor.leadScale, closeTo(1.0, 0.08));
    });

    test('PID increases lead under acceleration', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 0);
      predictor.add(point(8, 0), 8000);
      predictor.add(point(16, 0), 16000);
      predictor.predict(scale: 1, horizonMs: 8);
      predictor.add(point(36, 0), 24000);
      final tail = predictor.predict(scale: 1, horizonMs: 8);
      expect(tail, isNotNull);
      expect(predictor.leadScale, greaterThan(1.0));
      expect(predictor.leadScale, lessThanOrEqualTo(1.25));
    });

    test('PID reduces lead under braking', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 0);
      predictor.add(point(20, 0), 8000);
      predictor.add(point(40, 0), 16000);
      predictor.predict(scale: 1, horizonMs: 8);
      predictor.add(point(60, 0), 24000);
      predictor.predict(scale: 1, horizonMs: 8);
      predictor.add(point(64, 0), 32000);
      predictor.predict(scale: 1, horizonMs: 8);
      expect(predictor.leadScale, lessThan(1.0));
      expect(predictor.leadScale, greaterThanOrEqualTo(0.72));
    });

    test('repeated prediction for one sample does not double-update PID', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 0);
      predictor.add(point(8, 0), 8000);
      predictor.add(point(16, 0), 16000);
      final first = predictor.predict(scale: 1, horizonMs: 8);
      final scale = predictor.leadScale;
      final second = predictor.predict(scale: 1, horizonMs: 8);
      expect(second, isNotNull);
      expect(first, isNotNull);
      expect(predictor.leadScale, scale);
      expect(second!.last.x, first!.last.x);
    });
    test('Kalman tail follows a steady velocity accurately', () {
      final predictor = InkPredictor();
      for (var index = 0; index < 8; index += 1) {
        predictor.add(point(index * 8.0, 0), index * 8000);
        if (index >= 2) predictor.predict(scale: 1, horizonMs: 8);
      }
      final tail = predictor.predict(scale: 1, horizonMs: 8);
      expect(tail, isNotNull);
      expect(tail![2].x - tail.first.x, closeTo(8.0, 2.0));
      expect(tail[2].y, closeTo(0.0, 1.0));
      expect(predictor.confidence, greaterThan(0.5));
    });

    test('curvature limiter keeps the tail near the current heading', () {
      final predictor = InkPredictor();
      const points = <double>[0, 8, 16, 24, 32];
      const ys = <double>[0, 0, 0, 4, 8];
      for (var index = 0; index < points.length; index += 1) {
        predictor.add(point(points[index], ys[index]), index * 8000);
        if (index >= 2) predictor.predict(scale: 1, horizonMs: 8);
      }
      final tail = predictor.predict(scale: 1, horizonMs: 8);
      expect(tail, isNotNull);
      final tailX = tail![2].x - tail.first.x;
      final tailY = tail[2].y - tail.first.y;
      final velocityX = points.last - points[points.length - 2];
      final velocityY = ys.last - ys[ys.length - 2];
      final cross = velocityX * tailY - velocityY * tailX;
      final dot = velocityX * tailX + velocityY * tailY;
      final angleDegrees = (math.atan2(cross, dot) * 180 / math.pi).abs();
      expect(angleDegrees, lessThan(12.0));
    });
    test('fast straight strokes receive a longer lead budget', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 0);
      predictor.add(point(20, 0), 8000);
      predictor.add(point(40, 0), 16000);
      final tail = predictor.predict(scale: 1, horizonMs: 8);
      expect(tail, isNotNull);
      final length = math.sqrt(
        math.pow(tail![2].x - tail.first.x, 2) +
            math.pow(tail[2].y - tail.first.y, 2),
      );
      expect(length, greaterThan(10.0));
      expect(length, lessThanOrEqualTo(22.0));
    });
    test('frame-time extrapolation advances without learning', () {
      final predictor = InkPredictor();
      predictor.add(point(0, 0), 0);
      predictor.add(point(8, 0), 8000);
      predictor.add(point(16, 0), 16000);
      final base = predictor.predict(scale: 1, horizonMs: 8);
      final scale = predictor.leadScale;
      final ahead = predictor.predict(scale: 1, horizonMs: 16, learn: false);
      expect(base, isNotNull);
      expect(ahead, isNotNull);
      expect(ahead![2].x, greaterThan(base![2].x));
      expect(predictor.leadScale, scale);
    });
  });
}
