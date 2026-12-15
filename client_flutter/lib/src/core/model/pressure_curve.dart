/// Pen pressure response curves applied before a sample enters the CRDT.
library;

import 'dart:math' as math;

/// Lowest and highest contrast the gain stage accepts. The native overlays
/// clamp the same range, so live ink and the committed stroke cannot disagree.
const double pressureGainMin = 0.5;
const double pressureGainMax = 2.0;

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

/// Endpoint-preserving contrast around the 0.5 pivot.
///
/// The obvious "gain" — `0.5 + (p - 0.5) * gain` — clips: at the default gain
/// of 1.35 every pressure below 0.13 collapses to zero width and every
/// pressure above 0.87 to full width. Those are exactly the light and heavy
/// ends where a stylus is most expressive, so the clamp flattened the most
/// interesting part of the input range.
///
/// This version blends the input toward a smoothstep instead. The blend weight
/// is capped at one, which keeps the mapping strictly monotone and keeps both
/// endpoints fixed (0 → 0, 1 → 1) for every accepted gain. Pressure below
/// 0.5 is pushed thinner and above 0.5 thicker, matching the old intent
/// without the dead zones.
double applyPressureContrast(double pressure, double gain) {
  final p = pressure.clamp(0.0, 1.0).toDouble();
  final weight = (gain - 1).clamp(-1.0, 1.0).toDouble();
  if (weight == 0) return p;
  final smooth = p * p * (3 - 2 * p);
  return (p + weight * (smooth - p)).clamp(0.0, 1.0).toDouble();
}

/// Raw pressure → the value stored in the CRDT: contrast, then the curve.
///
/// Both stages are monotone and endpoint-preserving, so 0 stays 0, 1 stays 1,
/// and no part of the range is flattened for any gain/curve combination.
double shapePressure(
  double pressure, {
  required double gain,
  required PressureCurve curve,
}) {
  return curve.apply(applyPressureContrast(pressure, gain));
}
