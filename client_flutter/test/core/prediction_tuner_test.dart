import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/gestures/ink_predictor.dart';
import 'package:inklayer_flutter/src/core/gestures/prediction_tuner.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<TimedInkSample> curvedStroke(int seed) {
  final rng = math.Random(seed);
  final samples = <TimedInkSample>[];
  var micros = 0;
  var x = 100.0 + seed * 3;
  var y = 300.0;
  for (var index = 0; index < 60; index += 1) {
    final dt = 4 + rng.nextInt(9);
    micros += dt * 1000 + rng.nextInt(800);
    final phase = index * 0.16;
    x += (0.55 + 0.18 * math.cos(phase)) * dt;
    y += 0.18 * math.sin(phase) * dt;
    samples.add(
      TimedInkSample(
        point: InkPoint(
          x: x + rng.nextDouble() * 0.12,
          y: y + rng.nextDouble() * 0.12,
          pressure: 0.6,
          t: micros ~/ 1000,
        ),
        micros: micros,
      ),
    );
  }
  return samples;
}

List<TimedInkSample> stroke({double offset = 0, int count = 40}) {
  return <TimedInkSample>[
    for (var index = 0; index < count; index += 1)
      TimedInkSample(
        point: InkPoint(
          x: offset + index * 8.0,
          y: 0,
          pressure: 0.6,
          t: index * 8,
        ),
        micros: index * 8000,
      ),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('tuner stays bounded and persists after local strokes', () async {
    SharedPreferences.setMockInitialValues({});
    final tuner = PredictionTuner(fingerprint: 'test-device');
    await tuner.load();
    for (var index = 0; index < 9; index += 1) {
      await tuner.observe(
        stroke(offset: index * 3.0),
        scale: 1,
        frameBudgetMs: 8.3,
      );
    }
    expect(tuner.leadScale, inInclusiveRange(0.75, 1.25));

    final restored = PredictionTuner(fingerprint: 'test-device');
    await restored.load();
    expect(restored.leadScale, tuner.leadScale);
    expect(restored.acceptedUpdates, tuner.acceptedUpdates);
  });

  test('adapts only when recent strokes consistently over-predict', () async {
    SharedPreferences.setMockInitialValues({});
    final tuner = PredictionTuner(fingerprint: 'adaptive');
    await tuner.load();
    for (var index = 0; index < 12; index += 1) {
      await tuner.observe(curvedStroke(index), scale: 2, frameBudgetMs: 8.3);
    }
    expect(tuner.acceptedUpdates, greaterThan(0));
    expect(tuner.leadScale, lessThan(1.0));
    expect(tuner.leadScale, greaterThanOrEqualTo(0.75));
  });

  test('short strokes do not move the profile', () async {
    SharedPreferences.setMockInitialValues({});
    final tuner = PredictionTuner(fingerprint: 'short');
    await tuner.load();
    await tuner.observe(stroke(count: 4), scale: 1, frameBudgetMs: 8.3);
    expect(tuner.acceptedUpdates, 0);
    expect(tuner.leadScale, 1.0);
  });

  test('corrupt or out-of-range profiles are clamped', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'inklayer:prediction-tuner:bad': '{"scale": 99, "updates": "nonsense"}',
    });
    final tuner = PredictionTuner(fingerprint: 'bad');
    await tuner.load();
    expect(tuner.leadScale, 1.25);
    expect(tuner.acceptedUpdates, 0);
  });

  test('reset restores defaults and clears persisted profile', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'inklayer:prediction-tuner:reset': '{"scale": 1.2, "updates": 4}',
    });
    final tuner = PredictionTuner(fingerprint: 'reset');
    await tuner.load();
    expect(tuner.leadScale, 1.2);
    await tuner.reset();
    expect(tuner.leadScale, 1.0);
    expect(tuner.acceptedUpdates, 0);

    final restored = PredictionTuner(fingerprint: 'reset');
    await restored.load();
    expect(restored.leadScale, 1.0);
  });
}
