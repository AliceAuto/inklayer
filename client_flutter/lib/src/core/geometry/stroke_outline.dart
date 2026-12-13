/// Deterministic stroke outline shared with `server/src/pdf/ink_geom.rs`.
///
/// perfect-freehand is excellent for long strokes but its degenerate output for
/// taps and very short dashes is a closed "lollipop" that fills as a half-disc.
/// The PDF baker already has a small, deterministic outline generator; using the
/// same algorithm on the client removes that edge case and makes the on-screen
/// ink match the baked annotation.
///
/// This is a pure-Dart port of `client/src/engine/render/strokeOutline.ts`. It
/// intentionally avoids `dart:ui`: geometry comes back as [Pt] values and the
/// live path can be traced into any [PathSink].
library;

// Protocol constants mirror the upstream TypeScript names.
// ignore_for_file: constant_identifier_names

import 'dart:math' as math;

import '../model/ink.dart';
import 'coord_transformer.dart';

/// Fraction of the base radius modulated by pressure.
const double INK_THINNING = 0.6;

/// Smallest rendered radius, in PDF points.
const double MIN_RADIUS_PT = 0.15;

/// Number of line segments in each round end cap.
const int CAP_SEGMENTS = 6;

/// Squared 0.05 pt distance below which consecutive samples are duplicates.
const double DEDUPE_EPSILON_SQ = 0.0025;

/// Number of segments in the dot produced for a single-point stroke.
const int CIRCLE_SEGMENTS = 20;

double _hypot(double x, double y) => math.sqrt(x * x + y * y);

double _radiusFor(double baseRadius, double pressure) {
  final clamped = math.max(0.0, math.min(1.0, pressure));
  return math.max(
    MIN_RADIUS_PT,
    baseRadius * (1 - INK_THINNING + INK_THINNING * clamped),
  );
}

List<Pt> _circle(double x, double y, double radius) {
  final out = <Pt>[];
  for (var index = 0; index < CIRCLE_SEGMENTS; index += 1) {
    final angle = (index / CIRCLE_SEGMENTS) * math.pi * 2;
    out.add(Pt(x + math.cos(angle) * radius, y + math.sin(angle) * radius));
  }
  return out;
}

List<InkPoint> _dedupe(List<InkPoint> points) {
  final out = <InkPoint>[];
  for (final point in points) {
    if (!point.x.isFinite || !point.y.isFinite) continue;
    if (out.isNotEmpty) {
      final last = out.last;
      final dx = point.x - last.x;
      final dy = point.y - last.y;
      if (dx * dx + dy * dy < DEDUPE_EPSILON_SQ) continue;
    }
    out.add(point);
  }
  return out;
}

({double x, double y}) _normalize(double x, double y) {
  final rawLength = _hypot(x, y);
  final length = rawLength == 0 || rawLength.isNaN ? 1.0 : rawLength;
  return (x: x / length, y: y / length);
}

double _distance(Pt a, Pt b) => _hypot(a.x - b.x, a.y - b.y);

/// Closed outline polygon in canonical PDF points.
///
/// Returns an empty list when every sample is filtered out. A single point
/// becomes a 20-segment circle; two or more points become a stroked capsule
/// with six-segment round caps.
List<Pt> strokeOutline(List<InkPoint> points, double width) {
  final pts = _dedupe(points);
  if (pts.isEmpty) return <Pt>[];
  final baseRadius = math.max(0.05, width) * 0.5;
  if (pts.length == 1) {
    final only = pts.first;
    return _circle(only.x, only.y, _radiusFor(baseRadius, only.pressure));
  }

  final radii = <double>[
    for (final point in pts) _radiusFor(baseRadius, point.pressure),
  ];
  final tangents = <({double x, double y})>[];
  for (var index = 0; index < pts.length; index += 1) {
    final point = pts[index];
    if (index == 0) {
      tangents.add(_normalize(pts[1].x - point.x, pts[1].y - point.y));
    } else if (index == pts.length - 1) {
      final previous = pts[index - 1];
      tangents.add(_normalize(point.x - previous.x, point.y - previous.y));
    } else {
      final previous = pts[index - 1];
      final next = pts[index + 1];
      tangents.add(_normalize(next.x - previous.x, next.y - previous.y));
    }
  }

  final left = <Pt>[];
  final right = <Pt>[];
  for (var index = 0; index < pts.length; index += 1) {
    final point = pts[index];
    final tangent = tangents[index];
    final nx = -tangent.y;
    final ny = tangent.x;
    final radius = radii[index];
    left.add(Pt(point.x + nx * radius, point.y + ny * radius));
    right.add(Pt(point.x - nx * radius, point.y - ny * radius));
  }

  final polygon = <Pt>[...left];
  final end = pts.last;
  final endRadius = radii.last;
  final endTangent = tangents.last;
  final endLeftAngle = math.atan2(endTangent.y, endTangent.x) + math.pi / 2;
  for (var index = 1; index <= CAP_SEGMENTS; index += 1) {
    final angle = endLeftAngle - (index * math.pi) / CAP_SEGMENTS;
    polygon.add(
      Pt(
        end.x + endRadius * math.cos(angle),
        end.y + endRadius * math.sin(angle),
      ),
    );
  }

  for (var index = right.length - 1; index >= 0; index -= 1) {
    polygon.add(right[index]);
  }

  final start = pts.first;
  final startRadius = radii.first;
  final startTangent = tangents.first;
  final startRightAngle =
      math.atan2(startTangent.y, startTangent.x) - math.pi / 2;
  for (var index = 1; index <= CAP_SEGMENTS; index += 1) {
    final angle = startRightAngle - (index * math.pi) / CAP_SEGMENTS;
    polygon.add(
      Pt(
        start.x + startRadius * math.cos(angle),
        start.y + startRadius * math.sin(angle),
      ),
    );
  }

  if (polygon.length > 1 && _distance(polygon.first, polygon.last) < 0.02) {
    polygon.removeLast();
  }
  return polygon;
}

/// Minimal path sink, so this module stays free of `dart:ui` imports.
abstract interface class PathSink {
  void beginPath();

  void moveTo(double x, double y);

  void lineTo(double x, double y);

  void closePath();
}

/// Incremental form of [strokeOutline], built for the one stroke that is still
/// growing: the one under the pen.
///
/// [strokeOutline] rebuilds everything from scratch, so repainting a live
/// stroke costs O(n) of dedupe, tangent and polygon allocation per display
/// frame. Here a point only perturbs the two most recent tangents — the
/// previous tail stops being an end cap and becomes an interior vertex — so
/// appending is O(1) and painting walks the cached sides directly, without
/// materialising a polygon. [polygon] exists so callers (and tests) can prove
/// the result is identical to the batch algorithm the PDF baker uses.
class LiveOutline {
  LiveOutline(double width) : _baseRadius = math.max(0.05, width) * 0.5;

  double _baseRadius;

  final List<InkPoint> _pts = <InkPoint>[];

  final List<double> _radii = <double>[];

  final List<double> _tx = <double>[];

  final List<double> _ty = <double>[];

  final List<Pt> _left = <Pt>[];

  final List<Pt> _right = <Pt>[];

  /// Raw points offered so far, including the ones dedupe rejected.
  int _fed = 0;

  /// Points accepted after dedupe.
  int get size => _pts.length;

  /// Raw points consumed; lets a caller resume feeding from a growing list.
  int get consumed => _fed;

  void reset(double width) {
    _baseRadius = math.max(0.05, width) * 0.5;
    _pts.clear();
    _radii.clear();
    _tx.clear();
    _ty.clear();
    _left.clear();
    _right.clear();
    _fed = 0;
  }

  /// Appends one sample. Returns `false` when dedupe rejected it.
  bool push(InkPoint point) {
    _fed += 1;
    if (!point.x.isFinite || !point.y.isFinite) return false;
    if (_pts.isNotEmpty) {
      final last = _pts.last;
      final dx = point.x - last.x;
      final dy = point.y - last.y;
      if (dx * dx + dy * dy < DEDUPE_EPSILON_SQ) return false;
    }
    final index = _pts.length;
    _pts.add(point);
    _radii.add(_radiusFor(_baseRadius, point.pressure));
    _tx.add(0);
    _ty.add(0);
    _left.add(const Pt(0, 0));
    _right.add(const Pt(0, 0));
    _retangent(index);
    // The former tail is now an interior vertex: its tangent must widen from
    // the one-sided end form to the centred form.
    if (index >= 1) _retangent(index - 1);
    return true;
  }

  /// Appends every not-yet-consumed point of a growing list.
  void feed(List<InkPoint> points) {
    for (var index = _fed; index < points.length; index += 1) {
      push(points[index]);
    }
    // A caller may restart from a shorter list; stay consistent with it.
    if (_fed > points.length) _fed = points.length;
  }

  void _retangent(int index) {
    final count = _pts.length;
    final point = _pts[index];
    var dx = 1.0;
    var dy = 0.0;
    if (count > 1) {
      if (index == 0) {
        final next = _pts[1];
        dx = next.x - point.x;
        dy = next.y - point.y;
      } else if (index == count - 1) {
        final previous = _pts[count - 2];
        dx = point.x - previous.x;
        dy = point.y - previous.y;
      } else {
        final previous = _pts[index - 1];
        final next = _pts[index + 1];
        dx = next.x - previous.x;
        dy = next.y - previous.y;
      }
    }
    final rawLength = _hypot(dx, dy);
    final length = rawLength == 0 || rawLength.isNaN ? 1.0 : rawLength;
    final tx = dx / length;
    final ty = dy / length;
    _tx[index] = tx;
    _ty[index] = ty;
    final radius = _radii[index];
    // Normal is (-ty, tx), matching `strokeOutline`.
    _left[index] = Pt(point.x - ty * radius, point.y + tx * radius);
    _right[index] = Pt(point.x + ty * radius, point.y - tx * radius);
  }

  /// Batch-equivalent polygon; must equal [strokeOutline] for the same input.
  List<Pt> polygon() {
    final count = _pts.length;
    if (count == 0) return <Pt>[];
    if (count == 1) {
      final only = _pts.first;
      return _circle(only.x, only.y, _radii.first);
    }
    final polygon = <Pt>[for (final point in _left) Pt(point.x, point.y)];
    final end = _pts[count - 1];
    final endRadius = _radii[count - 1];
    final endLeftAngle =
        math.atan2(_ty[count - 1], _tx[count - 1]) + math.pi / 2;
    for (var index = 1; index <= CAP_SEGMENTS; index += 1) {
      final angle = endLeftAngle - (index * math.pi) / CAP_SEGMENTS;
      polygon.add(
        Pt(
          end.x + endRadius * math.cos(angle),
          end.y + endRadius * math.sin(angle),
        ),
      );
    }
    for (var index = _right.length - 1; index >= 0; index -= 1) {
      final point = _right[index];
      polygon.add(Pt(point.x, point.y));
    }
    final start = _pts.first;
    final startRadius = _radii.first;
    final startRightAngle = math.atan2(_ty[0], _tx[0]) - math.pi / 2;
    for (var index = 1; index <= CAP_SEGMENTS; index += 1) {
      final angle = startRightAngle - (index * math.pi) / CAP_SEGMENTS;
      polygon.add(
        Pt(
          start.x + startRadius * math.cos(angle),
          start.y + startRadius * math.sin(angle),
        ),
      );
    }
    if (polygon.length > 1 && _distance(polygon.first, polygon.last) < 0.02) {
      polygon.removeLast();
    }
    return polygon;
  }

  /// Traces the current outline without allocating a polygon.
  void trace(PathSink sink) {
    final count = _pts.length;
    if (count == 0) return;
    sink.beginPath();
    if (count == 1) {
      final only = _pts.first;
      final radius = _radii.first;
      for (var index = 0; index < CIRCLE_SEGMENTS; index += 1) {
        final angle = (index / CIRCLE_SEGMENTS) * math.pi * 2;
        final x = only.x + math.cos(angle) * radius;
        final y = only.y + math.sin(angle) * radius;
        if (index == 0) {
          sink.moveTo(x, y);
        } else {
          sink.lineTo(x, y);
        }
      }
      sink.closePath();
      return;
    }
    final first = _left[0];
    sink.moveTo(first.x, first.y);
    for (var index = 1; index < count; index += 1) {
      final point = _left[index];
      sink.lineTo(point.x, point.y);
    }
    final end = _pts[count - 1];
    final endRadius = _radii[count - 1];
    final endLeftAngle =
        math.atan2(_ty[count - 1], _tx[count - 1]) + math.pi / 2;
    for (var index = 1; index <= CAP_SEGMENTS; index += 1) {
      final angle = endLeftAngle - (index * math.pi) / CAP_SEGMENTS;
      sink.lineTo(
        end.x + endRadius * math.cos(angle),
        end.y + endRadius * math.sin(angle),
      );
    }
    for (var index = count - 1; index >= 0; index -= 1) {
      final point = _right[index];
      sink.lineTo(point.x, point.y);
    }
    final start = _pts.first;
    final startRadius = _radii.first;
    final startRightAngle = math.atan2(_ty[0], _tx[0]) - math.pi / 2;
    for (var index = 1; index <= CAP_SEGMENTS; index += 1) {
      final angle = startRightAngle - (index * math.pi) / CAP_SEGMENTS;
      sink.lineTo(
        start.x + startRadius * math.cos(angle),
        start.y + startRadius * math.sin(angle),
      );
    }
    sink.closePath();
  }
}
