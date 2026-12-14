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
}
