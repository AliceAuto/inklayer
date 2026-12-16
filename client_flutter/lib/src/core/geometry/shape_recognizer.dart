/// Lightweight, on-device shape recognition for freehand strokes.
///
/// Recognition is deliberately conservative: if the drawing is not clearly a
/// line, arrow, rectangle, ellipse, triangle or polygon, callers keep the
/// original freehand ink. The result is a normal pen stroke in canonical PDF
/// space, so no PDF/CRDT protocol change is needed.
///
/// All tolerances are relative to the stroke diagonal, so recognition does not
/// depend on pen sample rate, page size or zoom level. Closed outlines are
/// fitted independently (oriented rectangle, oriented ellipse, polygon) and the
/// best-scoring candidate wins instead of the first one that happens to pass;
/// this is what keeps a circle from being flattened into a rectangle and lets a
/// rotated rectangle snap to right angles instead of falling back to freehand.
library;

import 'dart:math' as math;

import '../model/ink.dart';

enum RecognizedShapeKind { line, arrow, rectangle, ellipse, triangle, polygon }

class RecognizedShape {
  const RecognizedShape({required this.kind, required this.points});

  final RecognizedShapeKind kind;
  final List<InkPoint> points;
}

/// Tuning knobs for [recognizeShape].
class ShapeRecognitionOptions {
  const ShapeRecognitionOptions({
    this.minDiagonal = 10,
    this.snapAngleDegrees = 3,
  });

  /// Smallest accepted bounding-box diagonal, in canonical PDF points.
  ///
  /// Callers that know the current zoom can pass `(10 / scale).clamp(1, 10)`
  /// so a small shape drawn while zoomed in is still recognized.
  final double minDiagonal;

  /// Lines and rectangles within this many degrees of a page axis snap to it.
  ///
  /// Zero disables axis snapping.
  final double snapAngleDegrees;
}

/// Returns a cleaned shape, or null when the stroke is not recognizable.
RecognizedShape? recognizeShape(
  List<InkPoint> raw, {
  ShapeRecognitionOptions options = const ShapeRecognitionOptions(),
}) {
  final points = _sanitize(raw);
  if (points.length < 3) return null;

  final box = _bbox(points);
  final width = box.maxX - box.minX;
  final height = box.maxY - box.minY;
  final diagonal = math.sqrt(width * width + height * height);
  if (diagonal < options.minDiagonal) return null;

  final pathLength = _pathLength(points);
  if (pathLength < diagonal * 0.8) return null;

  final gap = (points.last - points.first).length;
  // Hand-drawn closed shapes often stop a little short. The previous 12%/22%
  // window rejected visible gaps that a user still expects to close.
  final closed =
      gap <= math.max(1.0, math.min(pathLength * 0.18, diagonal * 0.30));
  final pressure = _medianPressure(raw);
  final duration = raw.last.t.clamp(0, 65535).toDouble();

  if (closed) {
    final sampled = _resample(points, 96, closed: true);
    final rectangle = _fitRectangle(
      sampled,
      diagonal,
      pressure,
      duration,
      options.snapAngleDegrees,
    );
    final ellipse = _fitEllipse(sampled, diagonal, pressure, duration);
    final polygon = _fitPolygon(
      sampled,
      pathLength,
      diagonal,
      pressure,
      duration,
    );
    final best = _bestClosed(rectangle, ellipse, polygon);
    if (best != null) return best;
  }

  // A stroke that closes on itself can still be an arrow or a line (for
  // example a narrow V or a retraced shaft), so fall back to open fits.
  final open = _resample(points, 80, closed: false);
  final arrow = _fitArrow(open, diagonal, pressure, duration);
  if (arrow != null) return arrow;
  return _fitLine(open, diagonal, options, pressure, duration);
}

/// Closed candidates are scored by fit error. A four-sided polygon that already
/// fits a right-angled rectangle keeps the rectangle so corners snap; a
/// five/six-sided polygon only replaces an ellipse when it is clearly a better
/// fit (protects wobbly circles from turning into hexagons).
RecognizedShape? _bestClosed(
  _Candidate? rectangle,
  _Candidate? ellipse,
  _Candidate? polygon,
) {
  _Candidate? best;
  for (final candidate in <_Candidate?>[rectangle, ellipse]) {
    if (candidate != null && (best == null || candidate.error < best.error)) {
      best = candidate;
    }
  }
  if (polygon == null) return best?.shape;
  if (best == null) return polygon.shape;
  if (polygon.corners == 4 && best.kind == RecognizedShapeKind.rectangle) {
    return best.shape;
  }
  if (polygon.corners >= 5 && best.kind == RecognizedShapeKind.ellipse) {
    if (polygon.error < best.error * 0.6) return polygon.shape;
    return best.shape;
  }
  return polygon.error < best.error ? polygon.shape : best.shape;
}

class _Candidate {
  const _Candidate(this.shape, this.error, {this.corners = 0});

  final RecognizedShape shape;

  /// Mean fit error relative to the stroke diagonal (or radius for ellipses).
  final double error;

  final int corners;

  RecognizedShapeKind get kind => shape.kind;
}

class _V {
  const _V(this.x, this.y);

  final double x;
  final double y;

  _V operator -(_V other) => _V(x - other.x, y - other.y);
  _V operator +(_V other) => _V(x + other.x, y + other.y);
  _V operator *(double scale) => _V(x * scale, y * scale);

  double get length => math.sqrt(x * x + y * y);

  double dot(_V other) => x * other.x + y * other.y;

  double cross(_V other) => x * other.y - y * other.x;

  _V normalized() {
    final len = length;
    return len < 1e-9 ? const _V(0, 0) : _V(x / len, y / len);
  }
}

class _Box {
  const _Box(this.minX, this.minY, this.maxX, this.maxY);

  final double minX;
  final double minY;
  final double maxX;
  final double maxY;
}

class _Extent {
  const _Extent(this.minU, this.maxU, this.minV, this.maxV);

  final double minU;
  final double maxU;
  final double minV;
  final double maxV;

  double get width => maxU - minU;
  double get height => maxV - minV;
}

class _RectangleFit {
  const _RectangleFit(this.angle, this.extent, this.error);

  final double angle;
  final _Extent extent;
  final double error;
}

class _EllipseFit {
  const _EllipseFit(
    this.angle,
    this.cu,
    this.cv,
    this.rx,
    this.ry,
    this.error,
    this.maxDeviation,
  );

  final double angle;
  final double cu;
  final double cv;
  final double rx;
  final double ry;
  final double error;
  final double maxDeviation;
}

List<_V> _sanitize(List<InkPoint> raw) {
  final points = <_V>[];
  for (final point in raw) {
    if (!point.x.isFinite || !point.y.isFinite) continue;
    final value = _V(point.x, point.y);
    if (points.isNotEmpty && (value - points.last).length < 1e-6) continue;
    points.add(value);
  }
  return points;
}

_Box _bbox(List<_V> points) {
  var minX = points.first.x;
  var maxX = points.first.x;
  var minY = points.first.y;
  var maxY = points.first.y;
  for (final point in points) {
    minX = math.min(minX, point.x);
    maxX = math.max(maxX, point.x);
    minY = math.min(minY, point.y);
    maxY = math.max(maxY, point.y);
  }
  return _Box(minX, minY, maxX, maxY);
}

double _pathLength(List<_V> points) {
  var length = 0.0;
  for (var index = 1; index < points.length; index += 1) {
    length += (points[index] - points[index - 1]).length;
  }
  return length;
}

/// Median pressure keeps a single stylus spike from thickening a whole shape.
double _medianPressure(List<InkPoint> points) {
  final values = <double>[
    for (final point in points)
      if (point.pressure.isFinite) point.pressure.clamp(0.05, 1.0).toDouble(),
  ];
  if (values.isEmpty) return 0.8;
  values.sort();
  return values[values.length ~/ 2];
}

/// Arc-length resampling keeps classification independent of pen sample rate.
List<_V> _resample(List<_V> points, int count, {required bool closed}) {
  final source = <_V>[...points];
  if (closed) source.add(points.first);
  final lengths = <double>[0];
  for (var index = 1; index < source.length; index += 1) {
    lengths.add(lengths.last + (source[index] - source[index - 1]).length);
  }
  final total = lengths.last;
  if (total < 1e-6) return List<_V>.filled(count, source.first);
  final result = <_V>[];
  var cursor = 0;
  for (var index = 0; index < count; index += 1) {
    final target = total * index / (count - 1);
    while (cursor < lengths.length - 2 && lengths[cursor + 1] < target) {
      cursor += 1;
    }
    final span = lengths[cursor + 1] - lengths[cursor];
    final t = span < 1e-9 ? 0.0 : (target - lengths[cursor]) / span;
    result.add(source[cursor] + (source[cursor + 1] - source[cursor]) * t);
  }
  return result;
}

/// Twice the signed polygon area. Sign encodes winding direction.
double _twiceSignedArea(List<_V> points) {
  var sum = 0.0;
  for (var index = 0; index < points.length; index += 1) {
    final a = points[index];
    final b = points[(index + 1) % points.length];
    sum += a.x * b.y - b.x * a.y;
  }
  return sum;
}

_V _rotate(double u, double v, double cos, double sin) =>
    _V(u * cos - v * sin, u * sin + v * cos);

double _principalAngle(List<_V> points) {
  var cx = 0.0;
  var cy = 0.0;
  for (final point in points) {
    cx += point.x;
    cy += point.y;
  }
  cx /= points.length;
  cy /= points.length;
  var xx = 0.0;
  var yy = 0.0;
  var xy = 0.0;
  for (final point in points) {
    final dx = point.x - cx;
    final dy = point.y - cy;
    xx += dx * dx;
    yy += dy * dy;
    xy += dx * dy;
  }
  return 0.5 * math.atan2(2 * xy, xx - yy);
}

double _angleDistance(double a, double b) {
  var delta = (a - b).abs() % (math.pi / 2);
  if (delta > math.pi / 4) delta = math.pi / 2 - delta;
  return delta;
}

_Extent _extentAt(List<_V> points, double angle) {
  final cos = math.cos(angle);
  final sin = math.sin(angle);
  var minU = double.infinity;
  var maxU = double.negativeInfinity;
  var minV = double.infinity;
  var maxV = double.negativeInfinity;
  for (final point in points) {
    final u = point.x * cos + point.y * sin;
    final v = -point.x * sin + point.y * cos;
    minU = math.min(minU, u);
    maxU = math.max(maxU, u);
    minV = math.min(minV, v);
    maxV = math.max(maxV, v);
  }
  return _Extent(minU, maxU, minV, maxV);
}

List<_V> _convexHull(List<_V> points) {
  if (points.length < 3) return List<_V>.of(points);
  final sorted = <_V>[...points]
    ..sort((a, b) {
      final byX = a.x.compareTo(b.x);
      return byX != 0 ? byX : a.y.compareTo(b.y);
    });
  final lower = <_V>[];
  for (final point in sorted) {
    while (lower.length >= 2 &&
        (lower.last - lower[lower.length - 2]).cross(
              point - lower[lower.length - 2],
            ) <=
            0) {
      lower.removeLast();
    }
    lower.add(point);
  }
  final upper = <_V>[];
  for (final point in sorted.reversed) {
    while (upper.length >= 2 &&
        (upper.last - upper[upper.length - 2]).cross(
              point - upper[upper.length - 2],
            ) <=
            0) {
      upper.removeLast();
    }
    upper.add(point);
  }
  lower.removeLast();
  upper.removeLast();
  return <_V>[...lower, ...upper];
}

_Candidate? _fitRectangle(
  List<_V> points,
  double diagonal,
  double pressure,
  double duration,
  double snapAngleDegrees,
) {
  final snap = snapAngleDegrees * math.pi / 180;
  final hull = _convexHull(points);
  final angles = <double>[];
  void addAngle(double rawAngle) {
    var angle = rawAngle % (math.pi / 2);
    if (angle < 0) angle += math.pi / 2;
    if (snap > 0 && (angle < snap || math.pi / 2 - angle < snap)) {
      angle = 0;
    }
    for (final existing in angles) {
      if (_angleDistance(existing, angle) < math.pi / 90) return;
    }
    angles.add(angle);
  }

  addAngle(_principalAngle(points));
  for (var index = 0; index < hull.length; index += 1) {
    final edge = hull[(index + 1) % hull.length] - hull[index];
    if (edge.length < diagonal * 0.08) continue;
    addAngle(math.atan2(edge.y, edge.x));
  }

  _RectangleFit? best;
  for (final angle in angles) {
    final fit = _rectangleFitAt(points, angle, diagonal);
    if (fit != null && (best == null || fit.error < best.error)) {
      best = fit;
    }
  }
  if (best == null) return null;
  return _rectangleCandidate(best, points, pressure, duration);
}

_RectangleFit? _rectangleFitAt(List<_V> points, double angle, double diagonal) {
  final extent = _extentAt(points, angle);
  final width = extent.width;
  final height = extent.height;
  if (width < diagonal * 0.18 || height < diagonal * 0.18) return null;

  final cos = math.cos(angle);
  final sin = math.sin(angle);
  final support = List<int>.filled(4, 0);
  var edgeDistance = 0.0;
  for (final point in points) {
    final u = point.x * cos + point.y * sin;
    final v = -point.x * sin + point.y * cos;
    final distances = <double>[
      (v - extent.minV).abs(),
      (v - extent.maxV).abs(),
      (u - extent.minU).abs(),
      (u - extent.maxU).abs(),
    ];
    var nearest = 0;
    for (var index = 1; index < 4; index += 1) {
      if (distances[index] < distances[nearest]) nearest = index;
    }
    edgeDistance += distances[nearest];
    support[nearest] += 1;
  }

  final minSupport = math.max(3, (points.length * 0.06).round());
  for (final count in support) {
    if (count < minSupport) return null;
  }
  final error = edgeDistance / points.length / diagonal;
  if (error > 0.032) return null;

  // A right-angled rectangle turns at its four fitted corners. A rhombus or
  // parallelogram also passes the edge-distance test, but two of its vertices
  // sit in the middle of the fitted box's edges, so the box corners would be
  // far from the ink and the shape must fall through to the polygon fit.
  final cornerUs = <double>[extent.minU, extent.maxU, extent.maxU, extent.minU];
  final cornerVs = <double>[extent.minV, extent.minV, extent.maxV, extent.maxV];
  for (var index = 0; index < 4; index += 1) {
    final corner = _rotate(cornerUs[index], cornerVs[index], cos, sin);
    var nearest = double.infinity;
    for (final point in points) {
      nearest = math.min(nearest, (point - corner).length);
    }
    if (nearest > diagonal * 0.06) return null;
  }
  return _RectangleFit(angle, extent, error);
}

_Candidate _rectangleCandidate(
  _RectangleFit fit,
  List<_V> points,
  double pressure,
  double duration,
) {
  final cos = math.cos(fit.angle);
  final sin = math.sin(fit.angle);
  final extent = fit.extent;
  var corners = <_V>[
    _rotate(extent.minU, extent.minV, cos, sin),
    _rotate(extent.maxU, extent.minV, cos, sin),
    _rotate(extent.maxU, extent.maxV, cos, sin),
    _rotate(extent.minU, extent.maxV, cos, sin),
  ];
  // Match the user's drawing direction so start point and corner order feel
  // natural when the stroke is edited or replayed.
  if (_twiceSignedArea(points) * _twiceSignedArea(corners) < 0) {
    corners = corners.reversed.toList();
  }
  final start = _nearestCornerIndex(points.first, corners);
  final ordered = <_V>[
    for (var index = 0; index < 4; index += 1) corners[(start + index) % 4],
    corners[start],
  ];
  final samples = <_V>[
    for (var index = 0; index < ordered.length - 1; index += 1)
      ..._interpolate(ordered[index], ordered[index + 1], 16),
    ordered.last,
  ];
  return _Candidate(
    RecognizedShape(
      kind: RecognizedShapeKind.rectangle,
      points: _toInk(samples, pressure, duration),
    ),
    fit.error,
    corners: 4,
  );
}

int _nearestCornerIndex(_V point, List<_V> corners) {
  var best = 0;
  var bestDistance = double.infinity;
  for (var index = 0; index < corners.length; index += 1) {
    final distance = (corners[index] - point).length;
    if (distance < bestDistance) {
      bestDistance = distance;
      best = index;
    }
  }
  return best;
}

_Candidate? _fitEllipse(
  List<_V> points,
  double diagonal,
  double pressure,
  double duration,
) {
  _EllipseFit? best;
  const steps = 36;
  for (var index = 0; index < steps; index += 1) {
    final fit = _ellipseFitAt(points, (math.pi / 2) * index / steps);
    if (fit != null && (best == null || fit.error < best.error)) {
      best = fit;
    }
  }
  // Refine the best coarse angle; 0.625 degree steps are well below the
  // tolerance that matters for a hand-drawn shape.
  if (best != null) {
    final step = (math.pi / 2) / steps;
    for (var index = -4; index <= 4; index += 1) {
      final current = best!;
      final fit = _ellipseFitAt(points, current.angle + step * index / 4);
      if (fit != null && fit.error < current.error) best = fit;
    }
  }
  if (best == null) return null;
  final aspect = math.min(best.rx, best.ry) / math.max(best.rx, best.ry);
  final strict = best.error <= 0.10 && best.maxDeviation <= 0.45;
  // A round-ish freehand loop with visible wobble should still become a clean
  // ellipse instead of falling back to ink. Polygons/rectangles are compared
  // separately and win when they fit better.
  final rounded =
      best.error <= 0.22 && best.maxDeviation <= 0.60 && aspect >= 0.55;
  if (!strict && !rounded) return null;

  final cos = math.cos(best.angle);
  final sin = math.sin(best.angle);
  final firstU = points.first.x * cos + points.first.y * sin;
  final firstV = -points.first.x * sin + points.first.y * cos;
  final startAngle = math.atan2(
    (firstV - best.cv) / best.ry,
    (firstU - best.cu) / best.rx,
  );
  final direction = _twiceSignedArea(points) >= 0 ? 1.0 : -1.0;
  final samples = <_V>[
    for (var index = 0; index <= 96; index += 1)
      _ellipsePoint(best, startAngle + direction * math.pi * 2 * index / 96),
  ];
  return _Candidate(
    RecognizedShape(
      kind: RecognizedShapeKind.ellipse,
      points: _toInk(samples, pressure, duration),
    ),
    best.error,
  );
}

_EllipseFit? _ellipseFitAt(List<_V> points, double angle) {
  final extent = _extentAt(points, angle);
  final cu = (extent.minU + extent.maxU) / 2;
  final cv = (extent.minV + extent.maxV) / 2;
  final rx = extent.width / 2;
  final ry = extent.height / 2;
  if (rx < 1e-6 || ry < 1e-6) return null;
  final ratio = math.min(rx, ry) / math.max(rx, ry);
  // Extremely eccentric fits are really lines; leave those to the line fit.
  if (ratio < 0.15) return null;

  final cos = math.cos(angle);
  final sin = math.sin(angle);
  var sumSquares = 0.0;
  var maxDeviation = 0.0;
  for (final point in points) {
    final u = point.x * cos + point.y * sin;
    final v = -point.x * sin + point.y * cos;
    final dx = (u - cu) / rx;
    final dy = (v - cv) / ry;
    final radius = math.sqrt(dx * dx + dy * dy);
    final deviation = (radius - 1.0).abs();
    sumSquares += deviation * deviation;
    maxDeviation = math.max(maxDeviation, deviation);
  }
  if (maxDeviation > 0.60) return null;
  final rms = math.sqrt(sumSquares / points.length);
  return _EllipseFit(angle, cu, cv, rx, ry, rms, maxDeviation);
}

_V _ellipsePoint(_EllipseFit fit, double angle) {
  final cos = math.cos(fit.angle);
  final sin = math.sin(fit.angle);
  final u = fit.cu + fit.rx * math.cos(angle);
  final v = fit.cv + fit.ry * math.sin(angle);
  return _rotate(u, v, cos, sin);
}

_Candidate? _fitPolygon(
  List<_V> points,
  double pathLength,
  double diagonal,
  double pressure,
  double duration,
) {
  // Try the faithful simplification first. Wobbly hand-drawn corners that RDP
  // over-segments get progressively coarser retries before giving up.
  for (final factor in const <double>[0.055, 0.075, 0.095]) {
    final candidate = _fitPolygonAt(
      points,
      pathLength,
      diagonal,
      pressure,
      duration,
      math.max(1.0, diagonal * factor),
    );
    if (candidate != null) return candidate;
  }
  return null;
}

_Candidate? _fitPolygonAt(
  List<_V> points,
  double pathLength,
  double diagonal,
  double pressure,
  double duration,
  double tolerance,
) {
  final simplified = _simplify(points, tolerance);
  final corners = <_V>[...simplified];
  if (corners.length > 1 &&
      (corners.last - corners.first).length <= tolerance) {
    corners.removeLast();
  }

  // Remove duplicate corners and short overshoot spikes (a pen that runs past
  // a corner and doubles back leaves a low-angle protrusion).
  var pruned = true;
  while (pruned && corners.length > 3) {
    pruned = false;
    for (var index = 0; index < corners.length; index += 1) {
      final previous = corners[(index - 1 + corners.length) % corners.length];
      final next = corners[(index + 1) % corners.length];
      final duplicated = (corners[index] - previous).length < diagonal * 0.03;
      final spike = _isSpike(
        corners[index],
        previous,
        next,
        math.max(1.0, diagonal * 0.08),
      );
      if (duplicated || spike) {
        corners.removeAt(index);
        pruned = true;
        break;
      }
    }
  }
  // Collapse near-straight vertices and sharp closure cusps that RDP leaves
  // behind on rounded hand-drawn corners. This is what turns a wobbly
  // four-lobe circle into a usable polygon instead of falling back to ink.
  var collapsed = true;
  while (collapsed && corners.length > 3) {
    collapsed = false;
    for (var index = 0; index < corners.length; index += 1) {
      final previous = corners[(index - 1 + corners.length) % corners.length];
      final next = corners[(index + 1) % corners.length];
      final incoming = (previous - corners[index]).normalized();
      final outgoing = (next - corners[index]).normalized();
      final angle = math.acos(incoming.dot(outgoing).clamp(-1.0, 1.0));
      if (angle > math.pi * 160 / 180 ||
          (angle < math.pi * 8 / 180 && corners.length > 3)) {
        corners.removeAt(index);
        collapsed = true;
        break;
      }
    }
  }
  if (corners.length < 3 || corners.length > 6) return null;

  var perimeter = 0.0;
  for (var index = 0; index < corners.length; index += 1) {
    final edge =
        (corners[(index + 1) % corners.length] - corners[index]).length;
    if (edge < diagonal * 0.06) return null;
    perimeter += edge;
  }
  if (perimeter < 1e-6) return null;
  if (_twiceSignedArea(corners).abs() / 2 < diagonal * diagonal * 0.04) {
    return null;
  }
  if (pathLength < perimeter * 0.75 || pathLength > perimeter * 1.6) {
    return null;
  }

  var totalDistance = 0.0;
  final edgeMaximum = List<double>.filled(corners.length, 0.0);
  for (final point in points) {
    var nearestEdge = 0;
    var nearestDistance = double.infinity;
    for (var index = 0; index < corners.length; index += 1) {
      final distance = _segmentDistance(
        point,
        corners[index],
        corners[(index + 1) % corners.length],
      );
      if (distance < nearestDistance) {
        nearestDistance = distance;
        nearestEdge = index;
      }
    }
    totalDistance += nearestDistance;
    edgeMaximum[nearestEdge] = math.max(
      edgeMaximum[nearestEdge],
      nearestDistance,
    );
  }
  final error = totalDistance / points.length / diagonal;
  if (error > 0.04) return null;
  // Every side must be straight on its own. A lobed closed blob can have a
  // low mean distance to a pentagon but bulges away from individual edges.
  for (final maximum in edgeMaximum) {
    if (maximum > diagonal * 0.08) return null;
  }

  for (var index = 0; index < corners.length; index += 1) {
    final previous = corners[(index - 1 + corners.length) % corners.length];
    final next = corners[(index + 1) % corners.length];
    final incoming = (previous - corners[index]).normalized();
    final outgoing = (next - corners[index]).normalized();
    final angle = math.acos(incoming.dot(outgoing).clamp(-1.0, 1.0));
    if (angle < math.pi * 7.5 / 180 || angle > math.pi * 170 / 180) {
      return null;
    }
  }

  final samples = <_V>[
    for (var index = 0; index < corners.length; index += 1)
      ..._interpolate(
        corners[index],
        corners[(index + 1) % corners.length],
        18,
      ),
    corners.first,
  ];
  return _Candidate(
    RecognizedShape(
      kind: corners.length == 3
          ? RecognizedShapeKind.triangle
          : RecognizedShapeKind.polygon,
      points: _toInk(samples, pressure, duration),
    ),
    error,
    corners: corners.length,
  );
}

bool _isSpike(_V corner, _V previous, _V next, double maxEdge) {
  final toPrevious = previous - corner;
  final toNext = next - corner;
  if (toPrevious.length > maxEdge || toNext.length > maxEdge) return false;
  final angle = math.acos(
    toPrevious.normalized().dot(toNext.normalized()).clamp(-1.0, 1.0),
  );
  return angle < math.pi / 12;
}

RecognizedShape? _fitArrow(
  List<_V> points,
  double diagonal,
  double pressure,
  double duration,
) {
  final simplified = _simplify(points, math.max(1.0, diagonal * 0.045));
  if (simplified.length < 3 || simplified.length > 5) return null;
  final tip = simplified[simplified.length - 2];
  final headEnd = simplified.last;
  final beforeTip = simplified[simplified.length - 3];
  final tail = simplified.first;
  final shaft = tip - tail;
  if (shaft.length < diagonal * 0.4) return null;

  // The shaft must be straight; the head is allowed to leave the line.
  final direction = shaft.normalized();
  final deviations = <double>[
    for (final point in points) (point - tail).cross(direction).abs(),
  ]..sort();
  final shaftError = deviations[(deviations.length * 0.6).floor()];
  if (shaftError > math.max(1.0, shaft.length * 0.035)) return null;

  final incoming = (tip - beforeTip).normalized();
  final outgoing = (headEnd - tip).normalized();
  if (incoming.length < 0.5 || outgoing.length < 0.5) return null;
  final angle = math.acos(incoming.dot(outgoing).clamp(-1.0, 1.0));
  if (angle < math.pi / 7 || angle > math.pi * 0.85) return null;

  final headLength = (headEnd - tip).length;
  if (headLength < math.max(diagonal * 0.05, shaft.length * 0.1)) return null;
  if (headLength > math.min(shaft.length * 0.6, diagonal * 0.5)) return null;

  final normal = _V(-direction.y, direction.x);
  // Mirror the detected head side so the arrow is symmetric.
  final side = (headEnd - tip).dot(normal) >= 0 ? 1.0 : -1.0;
  final back = tip - direction * headLength;
  final left = back + normal * (headLength * side);
  final right = back - normal * (headLength * side);
  final samples = <_V>[
    ..._interpolate(tail, tip, 10),
    ..._interpolate(tip, left, 3),
    ..._interpolate(left, tip, 3),
    ..._interpolate(tip, right, 3),
  ];
  return RecognizedShape(
    kind: RecognizedShapeKind.arrow,
    points: _toInk(samples, pressure, duration),
  );
}

RecognizedShape? _fitLine(
  List<_V> points,
  double diagonal,
  ShapeRecognitionOptions options,
  double pressure,
  double duration,
) {
  var start = points.first;
  var end = points.last;
  final chord = end - start;
  final chordLength = chord.length;
  if (chordLength < options.minDiagonal) return null;

  var maxDeviation = 0.0;
  var totalDeviation = 0.0;
  for (final point in points) {
    final offset = point - start;
    final deviation =
        (offset.x * chord.y - offset.y * chord.x).abs() / chordLength;
    maxDeviation = math.max(maxDeviation, deviation);
    totalDeviation += deviation;
  }
  if (maxDeviation > chordLength * 0.07) return null;
  if (totalDeviation / points.length > chordLength * 0.028) return null;

  if (options.snapAngleDegrees > 0) {
    final angle = math.atan2(chord.y, chord.x);
    final snap = options.snapAngleDegrees * math.pi / 180;
    if (angle.abs() <= snap || math.pi - angle.abs() <= snap) {
      final y = (start.y + end.y) / 2;
      start = _V(start.x, y);
      end = _V(end.x, y);
    } else if ((math.pi / 2 - angle.abs()).abs() <= snap) {
      final x = (start.x + end.x) / 2;
      start = _V(x, start.y);
      end = _V(x, end.y);
    }
  }

  final samples = <_V>[
    for (var index = 0; index < 12; index += 1)
      start + (end - start) * (index / 11),
  ];
  return RecognizedShape(
    kind: RecognizedShapeKind.line,
    points: _toInk(samples, pressure, duration),
  );
}

List<_V> _simplify(List<_V> points, double tolerance) {
  if (points.length < 3) return List<_V>.of(points);
  final keep = List<bool>.filled(points.length, false);
  keep[0] = true;
  keep[points.length - 1] = true;
  final stack = <List<int>>[
    <int>[0, points.length - 1],
  ];
  while (stack.isNotEmpty) {
    final range = stack.removeLast();
    final first = range[0];
    final last = range[1];
    var maxDistance = 0.0;
    var farthest = -1;
    for (var index = first + 1; index < last; index += 1) {
      final distance = _segmentDistance(
        points[index],
        points[first],
        points[last],
      );
      if (distance > maxDistance) {
        maxDistance = distance;
        farthest = index;
      }
    }
    if (farthest >= 0 && maxDistance > tolerance) {
      keep[farthest] = true;
      stack.add(<int>[first, farthest]);
      stack.add(<int>[farthest, last]);
    }
  }
  return <_V>[
    for (var index = 0; index < points.length; index += 1)
      if (keep[index]) points[index],
  ];
}

double _segmentDistance(_V point, _V start, _V end) {
  final segment = end - start;
  final lengthSquared = segment.dot(segment);
  if (lengthSquared < 1e-9) return (point - start).length;
  final t = ((point - start).dot(segment) / lengthSquared).clamp(0.0, 1.0);
  return (point - (start + segment * t)).length;
}

List<_V> _interpolate(_V start, _V end, int count) {
  return <_V>[
    for (var index = 0; index < count; index += 1)
      start + (end - start) * (index / count),
  ];
}

List<InkPoint> _toInk(List<_V> points, double pressure, double duration) {
  final lengths = <double>[0];
  for (var index = 1; index < points.length; index += 1) {
    lengths.add(lengths.last + (points[index] - points[index - 1]).length);
  }
  final total = lengths.last;
  return <InkPoint>[
    for (var index = 0; index < points.length; index += 1)
      InkPoint(
        x: points[index].x,
        y: points[index].y,
        pressure: pressure,
        t: (total < 1e-6 ? 0 : (lengths[index] / total * duration).round())
            .clamp(0, 65535),
      ),
  ];
}
