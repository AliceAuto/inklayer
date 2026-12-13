/// Two-finger pan/pinch math, rotation-aware via [CoordTransformer].
///
/// Ported from `client/src/engine/gestures.ts`.
library;

import 'dart:math' as math;

import 'coord_transformer.dart';

/// Computes the viewport after a pinch/pan gesture.
///
/// [startMid] and [currentMid] are canvas-local CSS pixels; [ratio] is the
/// change in finger distance. The canonical point under the initial midpoint
/// stays under the current midpoint, so the content tracks the gesture
/// exactly.
Viewport pinchToViewport(
  PageBox page,
  Viewport startViewport,
  Pt startMid,
  Pt currentMid,
  double ratio,
) {
  final scale = clamp(startViewport.scale * ratio, MIN_SCALE, MAX_SCALE);
  final before = CoordTransformer(page, startViewport);
  final anchor = before.screenToCanonical(startMid.x, startMid.y);
  final after = CoordTransformer(page, Viewport(scale: scale));
  final mapped = after.canonicalToScreen(anchor.x, anchor.y);
  return Viewport(
    scale: scale,
    panX: currentMid.x - mapped.x,
    panY: currentMid.y - mapped.y,
  );
}

/// Midpoint between [a] and [b].
Pt midpoint(Pt a, Pt b) {
  return Pt((a.x + b.x) / 2, (a.y + b.y) / 2);
}

/// Euclidean distance between [a] and [b].
double distance(Pt a, Pt b) {
  final dx = a.x - b.x;
  final dy = a.y - b.y;
  return math.sqrt(dx * dx + dy * dy);
}
