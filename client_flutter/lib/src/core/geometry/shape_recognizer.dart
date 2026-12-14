/// Lightweight, on-device shape recognition for freehand strokes.
///
/// Recognition is deliberately conservative: if the drawing is not clearly a
/// line, arrow, rectangle, ellipse or triangle, callers keep the original
/// freehand ink. The result is a normal pen stroke in canonical PDF space, so
/// no PDF/CRDT protocol change is needed.
library;

import 'dart:math' as math;

import '../model/ink.dart';

enum RecognizedShapeKind { line, arrow, rectangle, ellipse, triangle }

class RecognizedShape {
  const RecognizedShape({required this.kind, required this.points});

  final RecognizedShapeKind kind;
  final List<InkPoint> points;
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

  _V normalized() {
    final len = length;
    return len < 1e-9 ? const _V(0, 0) : _V(x / len, y / len);
  }
}

/// Returns a cleaned shape, or null when the stroke is not recognizable.
RecognizedShape? recognizeShape(List<InkPoint> raw) {
  if (raw.length < 3) return null;
  final points = <_V>[
    for (final point in raw)
      if (point.x.isFinite && point.y.isFinite) _V(point.x, point.y),
  ];
  if (points.length < 3) return null;

  final bbox = _bbox(points);
  final width = bbox.maxX - bbox.minX;
  final height = bbox.maxY - bbox.minY;
  final diagonal = math.sqrt(width * width + height * height);
  if (diagonal < 10) return null;

  var pathLength = 0.0;
  for (var index = 1; index < points.length; index += 1) {
    pathLength += (points[index] - points[index - 1]).length;
  }
  if (pathLength < diagonal * 0.8) return null;

  final closed =
      (points.last - points.first).length <= math.max(8.0, diagonal * 0.22);
  final sampled = _resample(points, closed ? 72 : 64, closed: closed);
  final pressure = _averagePressure(raw);
  final duration = raw.last.t.clamp(0, 65535).toDouble();

  if (closed) {
    final rectangle = _tryRectangle(
      sampled,
      bbox,
      diagonal,
      pressure,
      duration,
    );
    if (rectangle != null) return rectangle;
    final ellipse = _tryEllipse(sampled, bbox, pressure, duration);
    if (ellipse != null) return ellipse;
    final triangle = _tryTriangle(sampled, diagonal, pressure, duration);
    if (triangle != null) return triangle;
  } else {
    final arrow = _tryArrow(sampled, diagonal, pressure, duration);
    if (arrow != null) return arrow;
    final line = _tryLine(sampled, pressure, duration);
    if (line != null) return line;
  }
  return null;
}

class _Box {
  const _Box(this.minX, this.minY, this.maxX, this.maxY);

  final double minX;
  final double minY;
  final double maxX;
  final double maxY;

  double get centerX => (minX + maxX) / 2;
  double get centerY => (minY + maxY) / 2;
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

double _averagePressure(List<InkPoint> points) {
  var total = 0.0;
  var count = 0;
  for (final point in points) {
    if (point.pressure.isFinite) {
      total += point.pressure;
      count += 1;
    }
  }
  return count == 0 ? 0.8 : (total / count).clamp(0.05, 1.0).toDouble();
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

RecognizedShape? _tryLine(List<_V> points, double pressure, double duration) {
  final start = points.first;
  final end = points.last;
  final chord = end - start;
  final chordLength = chord.length;
  if (chordLength < 10) return null;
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
  final samples = <_V>[
    for (var index = 0; index < 12; index += 1) start + chord * (index / 11),
  ];
  return RecognizedShape(
    kind: RecognizedShapeKind.line,
    points: _toInk(samples, pressure, duration),
  );
}

RecognizedShape? _tryArrow(
  List<_V> points,
  double diagonal,
  double pressure,
  double duration,
) {
  final simplified = _simplify(points, diagonal * 0.055);
  if (simplified.length < 3 || simplified.length > 5) return null;
  final tip = simplified[simplified.length - 2];
  final headEnd = simplified.last;
  final beforeTip = simplified.length >= 3
      ? simplified[simplified.length - 3]
      : simplified.first;
  final incoming = (tip - beforeTip).normalized();
  final outgoing = (headEnd - tip).normalized();
  if (incoming.length < 0.5 || outgoing.length < 0.5) return null;
  final angle = math.acos(incoming.dot(outgoing).clamp(-1.0, 1.0));
  if (angle < math.pi / 6) return null;
  final headLength = (headEnd - tip).length;
  if (headLength < diagonal * 0.06 || headLength > diagonal * 0.45) {
    return null;
  }
  final tail = simplified.first;
  final shaft = tip - tail;
  if (shaft.length < diagonal * 0.4) return null;
  final direction = shaft.normalized();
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

RecognizedShape? _tryRectangle(
  List<_V> points,
  _Box box,
  double diagonal,
  double pressure,
  double duration,
) {
  final width = box.maxX - box.minX;
  final height = box.maxY - box.minY;
  if (width < diagonal * 0.2 || height < diagonal * 0.2) return null;
  var edgeDistance = 0.0;
  var nearTop = 0;
  var nearBottom = 0;
  var nearLeft = 0;
  var nearRight = 0;
  for (final point in points) {
    final distances = <double>[
      (point.y - box.minY).abs(),
      (point.y - box.maxY).abs(),
      (point.x - box.minX).abs(),
      (point.x - box.maxX).abs(),
    ];
    final nearest = distances.reduce(math.min);
    edgeDistance += nearest;
    if (nearest == distances[0]) nearBottom += 1;
    if (nearest == distances[1]) nearTop += 1;
    if (nearest == distances[2]) nearLeft += 1;
    if (nearest == distances[3]) nearRight += 1;
  }
  if (edgeDistance / points.length > diagonal * 0.032) return null;
  final minSupport = math.max(2, points.length ~/ 12);
  if (nearTop < minSupport ||
      nearBottom < minSupport ||
      nearLeft < minSupport ||
      nearRight < minSupport) {
    return null;
  }
  final corners = <_V>[
    _V(box.minX, box.minY),
    _V(box.maxX, box.minY),
    _V(box.maxX, box.maxY),
    _V(box.minX, box.maxY),
  ];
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
  return RecognizedShape(
    kind: RecognizedShapeKind.rectangle,
    points: _toInk(samples, pressure, duration),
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

RecognizedShape? _tryEllipse(
  List<_V> points,
  _Box box,
  double pressure,
  double duration,
) {
  final rx = (box.maxX - box.minX) / 2;
  final ry = (box.maxY - box.minY) / 2;
  if (rx < 6 || ry < 6) return null;
  final ratios = <double>[];
  var angleCoverage = 0.0;
  double? previousAngle;
  for (final point in points) {
    final dx = (point.x - box.centerX) / rx;
    final dy = (point.y - box.centerY) / ry;
    final radius = math.sqrt(dx * dx + dy * dy);
    if (radius.isFinite) ratios.add(radius);
    final angle = math.atan2(dy, dx);
    if (previousAngle != null) {
      var delta = angle - previousAngle;
      while (delta > math.pi) {
        delta -= math.pi * 2;
      }
      while (delta < -math.pi) {
        delta += math.pi * 2;
      }
      angleCoverage += delta.abs();
    }
    previousAngle = angle;
  }
  if (ratios.length < 8 || angleCoverage < math.pi * 1.5) return null;
  final mean = ratios.reduce((a, b) => a + b) / ratios.length;
  var variance = 0.0;
  for (final ratio in ratios) {
    variance += (ratio - mean) * (ratio - mean);
  }
  final deviation = math.sqrt(variance / ratios.length) / mean;
  if (deviation > 0.14) return null;
  // Rectangles also pass radial checks at their corners; require that most
  // samples are away from the bbox edges.
  var interior = 0;
  for (final point in points) {
    final edge = math.min(
      math.min((point.x - box.minX).abs(), (point.x - box.maxX).abs()),
      math.min((point.y - box.minY).abs(), (point.y - box.maxY).abs()),
    );
    if (edge > math.min(rx, ry) * 0.16) interior += 1;
  }
  if (interior < points.length * 0.25) return null;
  final startAngle = math.atan2(
    (points.first.y - box.centerY) / ry,
    (points.first.x - box.centerX) / rx,
  );
  final samples = <_V>[
    for (var index = 0; index <= 96; index += 1)
      _V(
        box.centerX + rx * math.cos(startAngle + math.pi * 2 * index / 96),
        box.centerY + ry * math.sin(startAngle + math.pi * 2 * index / 96),
      ),
  ];
  return RecognizedShape(
    kind: RecognizedShapeKind.ellipse,
    points: _toInk(samples, pressure, duration),
  );
}

RecognizedShape? _tryTriangle(
  List<_V> points,
  double diagonal,
  double pressure,
  double duration,
) {
  final simplified = _simplify(points, diagonal * 0.06);
  final corners = <_V>[...simplified];
  if (corners.length > 1 &&
      (corners.last - corners.first).length < diagonal * 0.15) {
    corners.removeLast();
  }
  if (corners.length != 3) return null;
  final a = corners[0];
  final b = corners[1];
  final c = corners[2];
  final area =
      ((b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)).abs() / 2;
  if (area < diagonal * diagonal * 0.08) return null;
  final ordered = <_V>[a, b, c, a];
  final samples = <_V>[
    for (var index = 0; index < 3; index += 1)
      ..._interpolate(ordered[index], ordered[index + 1], 18),
    a,
  ];
  return RecognizedShape(
    kind: RecognizedShapeKind.triangle,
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
