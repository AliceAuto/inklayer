import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/model/pressure_shaper.dart';

int _micros(double seconds) => (seconds * 1e6).round();

/// Feeds [samples] (one per event interval) and returns the filtered values.
List<double> _run(PressureShaper shaper, List<double> samples, double hz) {
  final out = <double>[];
  final period = 1 / hz;
  for (var index = 0; index < samples.length; index += 1) {
    out.add(shaper.filter(samples[index], _micros(index * period)));
  }
  return out;
}

double _std(List<double> values) {
  final mean = values.reduce((a, b) => a + b) / values.length;
  return math.sqrt(
    values.fold<double>(
          0,
          (sum, value) => sum + (value - mean) * (value - mean),
        ) /
        values.length,
  );
}

void main() {
  test('the first sample passes through and steady pressure stays put', () {
    final shaper = PressureShaper();
    expect(shaper.filter(0.42, _micros(0)), 0.42);
    for (var index = 1; index < 240; index += 1) {
      final value = shaper.filter(0.42, _micros(index / 240));
      expect(value, closeTo(0.42, 1e-6));
    }
  });

  test('beginStroke drops the previous stroke state', () {
    final shaper = PressureShaper();
    for (var index = 0; index < 100; index += 1) {
      shaper.filter(0.95, _micros(index / 240));
    }
    shaper.beginStroke();
    expect(shaper.filter(0.1, _micros(1)), 0.1);
  });

  test('white pressure noise is attenuated more than by a fixed EMA', () {
    final shaper = PressureShaper();
    var seed = 12345;
    double nextNoise() {
      seed = (seed * 1664525 + 1013904223) & 0xffffffff;
      return (seed / 0x100000000 - 0.5) * 0.06;
    }

    final samples = <double>[
      for (var index = 0; index < 480; index += 1) 0.5 + nextNoise(),
    ];
    final filtered = _run(shaper, samples, 240);
    final ema = <double>[];
    double? emaValue;
    for (final sample in samples) {
      emaValue = emaValue == null ? sample : emaValue * 0.6 + sample * 0.4;
      ema.add(emaValue);
    }
    final filteredStd = _std(filtered.sublist(1));
    final emaStd = _std(ema.sublist(1));
    expect(filteredStd, lessThan(0.01));
    expect(filteredStd, lessThan(emaStd * 0.8));
  });

  test('a pressure step is tracked within two display frames', () {
    final shaper = PressureShaper();
    for (var index = 0; index < 240; index += 1) {
      shaper.filter(0.2, _micros(index / 240));
    }
    var reachedAtMs = 0.0;
    for (var index = 1; index <= 60; index += 1) {
      final value = shaper.filter(0.8, _micros((240 + index) / 240));
      if (value >= 0.74) {
        reachedAtMs = index / 240 * 1000;
        break;
      }
    }
    expect(reachedAtMs, greaterThan(0));
    expect(reachedAtMs, lessThanOrEqualTo(25));
  });

  test('response is close to frame-rate independent', () {
    double endValue(double hz) {
      final shaper = PressureShaper();
      var last = 0.0;
      // Stop at 50 ms: exactly a sample boundary for both 60 and 240 Hz.
      final steps = (0.05 * hz).round();
      for (var index = 0; index <= steps; index += 1) {
        final seconds = index / hz;
        final truth = 0.2 + 0.6 * (seconds / 0.06).clamp(0.0, 1.0);
        last = shaper.filter(truth, _micros(seconds));
      }
      return last;
    }

    final fast = endValue(240);
    final slow = endValue(60);
    expect((fast - slow).abs(), lessThan(0.05));
    // Both must land near the true value at the end of the ramp.
    expect(fast, greaterThan(0.64));
    expect(fast, lessThan(0.75));
  });

  test('invalid and out-of-range samples are sanitized', () {
    expect(PressureShaper().filter(double.nan, _micros(0)), 0.5);
    expect(PressureShaper().filter(-2, _micros(0)), 0);
    expect(PressureShaper().filter(3, _micros(0)), 1);
  });
}
