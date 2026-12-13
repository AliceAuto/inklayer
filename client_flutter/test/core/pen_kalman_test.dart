import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/gestures/pen_kalman.dart';

void main() {
  group('PenKalmanAxis', () {
    test('recovers constant velocity', () {
      final axis = PenKalmanAxis();
      for (var index = 0; index < 8; index += 1) {
        axis.add(index * 8.0, index * 8000);
      }
      expect(axis.velocity, closeTo(1.0, 0.15));
      expect(axis.acceleration.abs(), lessThan(0.05));
      expect(axis.positionVariance, lessThan(2.0));
    });

    test('tracks acceleration without exploding', () {
      final axis = PenKalmanAxis();
      const positions = <double>[0, 8, 24, 48, 80, 120, 168];
      for (var index = 0; index < positions.length; index += 1) {
        axis.add(positions[index], index * 8000);
      }
      expect(axis.acceleration, greaterThan(0.03));
      expect(axis.acceleration, lessThan(0.5));
      expect(axis.velocity, greaterThan(2.0));
    });

    test('starts a new segment after a long pause', () {
      final axis = PenKalmanAxis();
      axis.add(0, 0);
      axis.add(8, 8000);
      axis.add(16, 16000);
      expect(axis.velocity, closeTo(1.0, 0.2));
      axis.add(100, 200000);
      // A pause longer than 64ms starts a fresh segment, not a 1px/ms jump.
      expect(axis.velocity, 0.0);
      axis.add(108, 208000);
      expect(axis.velocity, closeTo(1.0, 0.2));
    });

    test('position variance stays finite with noisy samples', () {
      final axis = PenKalmanAxis();
      for (var index = 0; index < 40; index += 1) {
        final noise = (index % 2 == 0 ? 0.12 : -0.12);
        axis.add(index * 4.0 + noise, index * 8000);
      }
      expect(axis.positionVariance.isFinite, isTrue);
      expect(axis.positionVariance, lessThan(5.0));
      expect(axis.velocity, closeTo(0.5, 0.15));
    });
  });
}
