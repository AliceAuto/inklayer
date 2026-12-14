/// Pen pressure response curves applied before a sample enters the CRDT.
library;

import 'dart:math' as math;

enum PressureCurve {
  soft('soft', 0.72),
  linear('linear', 1.0),
  firm('firm', 1.45);

  const PressureCurve(this.id, this.exponent);

  final String id;
  final double exponent;

  double apply(double pressure) {
    final clamped = pressure.clamp(0.0, 1.0).toDouble();
    return math.pow(clamped, exponent).toDouble();
  }

  /// Restores a persisted id, defaulting to linear for older settings.
  static PressureCurve fromId(String? id) {
    for (final curve in PressureCurve.values) {
      if (curve.id == id) return curve;
    }
    return PressureCurve.linear;
  }
}
