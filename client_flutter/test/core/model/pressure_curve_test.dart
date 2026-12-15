import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/model/pressure_curve.dart';

void main() {
  test('curves keep the endpoints and order soft > linear > firm', () {
    for (final curve in PressureCurve.values) {
      expect(curve.apply(0), 0);
      expect(curve.apply(1), 1);
    }
    const value = 0.5;
    expect(
      PressureCurve.soft.apply(value),
      greaterThan(PressureCurve.linear.apply(value)),
    );
    expect(
      PressureCurve.linear.apply(value),
      greaterThan(PressureCurve.firm.apply(value)),
    );
  });

  test('fromId restores known ids and falls back to linear', () {
    expect(PressureCurve.fromId('soft'), PressureCurve.soft);
    expect(PressureCurve.fromId('firm'), PressureCurve.firm);
    expect(PressureCurve.fromId('unknown'), PressureCurve.linear);
    expect(PressureCurve.fromId(null), PressureCurve.linear);
  });

  test('contrast keeps endpoints and never clips the light/heavy ends', () {
    for (final gain in <double>[0.5, 0.75, 1.0, 1.35, 2.0]) {
      expect(applyPressureContrast(0, gain), 0);
      expect(applyPressureContrast(1, gain), 1);
      expect(applyPressureContrast(0.5, gain), closeTo(0.5, 1e-9));
      // The old clamp mapped everything below ~0.13 to zero at gain 1.35.
      expect(applyPressureContrast(0.02, gain), greaterThan(0));
      expect(applyPressureContrast(0.98, gain), lessThan(1));
    }
    expect(applyPressureContrast(0.31, 1.0), closeTo(0.31, 1e-9));
  });

  test('contrast is monotone for the whole accepted gain range', () {
    for (final gain in <double>[0.5, 1.0, 1.35, 2.0]) {
      var previous = applyPressureContrast(0, gain);
      for (var step = 1; step <= 100; step += 1) {
        final current = applyPressureContrast(step / 100, gain);
        expect(
          current,
          greaterThanOrEqualTo(previous),
          reason: 'gain $gain at ${step / 100}',
        );
        previous = current;
      }
    }
  });

  test('gain above 1 lowers light pressure and raises heavy pressure', () {
    expect(
      applyPressureContrast(0.25, 1.35),
      lessThan(applyPressureContrast(0.25, 1.0)),
    );
    expect(
      applyPressureContrast(0.75, 1.35),
      greaterThan(applyPressureContrast(0.75, 1.0)),
    );
  });

  test('shapePressure applies contrast before the curve', () {
    for (final curve in PressureCurve.values) {
      expect(shapePressure(0, gain: 1.8, curve: curve), 0);
      expect(shapePressure(1, gain: 1.8, curve: curve), 1);
    }
    const raw = 0.4;
    expect(
      shapePressure(raw, gain: 1.35, curve: PressureCurve.linear),
      closeTo(applyPressureContrast(raw, 1.35), 1e-12),
    );
    expect(
      shapePressure(raw, gain: 1.35, curve: PressureCurve.firm),
      lessThan(shapePressure(raw, gain: 1.35, curve: PressureCurve.linear)),
    );
  });
}
