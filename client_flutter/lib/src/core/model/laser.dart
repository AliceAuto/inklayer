/// Ephemeral laser-pointer trail. Never written to the CRDT or PDF.
library;

import '../geometry/coord_transformer.dart';

class LaserTrail {
  LaserTrail({
    required this.points,
    required this.createdAt,
    required this.color,
    required this.width,
  });

  static const int fadeStartMs = 260;
  static const int lifetimeMs = 850;

  final List<Pt> points;
  final int createdAt;
  final int color;
  final double width;

  bool expiredAt(int nowMs) => nowMs - createdAt >= lifetimeMs;

  double alphaAt(int nowMs) {
    final age = nowMs - createdAt;
    if (age <= fadeStartMs) return 1;
    if (age >= lifetimeMs) return 0;
    return 1 - (age - fadeStartMs) / (lifetimeMs - fadeStartMs);
  }
}
