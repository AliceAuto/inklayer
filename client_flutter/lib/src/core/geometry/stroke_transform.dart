/// Pure stroke transforms used by lasso move/scale/rotate.
library;

import 'dart:math' as math;

import '../model/ink.dart';

/// Returns [stroke] translated by [dx]/[dy] canonical PDF points, with a new
/// id so the CRDT can represent the edit as delete + insert and undo can
/// restore the original object cleanly.
Stroke translateStroke({
  required Stroke stroke,
  required String id,
  required double dx,
  required double dy,
}) {
  final points = <InkPoint>[
    for (final point in stroke.points)
      point.copyWith(x: point.x + dx, y: point.y + dy),
  ];
  final box = stroke.bbox.length == 4
      ? <double>[
          stroke.bbox[0] + dx,
          stroke.bbox[1] + dy,
          stroke.bbox[2] + dx,
          stroke.bbox[3] + dy,
        ]
      : bboxOf(points, stroke.width);
  return _rewrite(stroke, id, points, stroke.width, box);
}

/// Scales [stroke] around a canonical anchor. Width scales with the geometry
/// so a resized selection keeps its visual weight relative to the page.
Stroke scaleStroke({
  required Stroke stroke,
  required String id,
  required double factor,
  required double centerX,
  required double centerY,
}) {
  final safeFactor = factor.clamp(0.1, 10.0).toDouble();
  final points = <InkPoint>[
    for (final point in stroke.points)
      point.copyWith(
        x: centerX + (point.x - centerX) * safeFactor,
        y: centerY + (point.y - centerY) * safeFactor,
      ),
  ];
  return _rewrite(
    stroke,
    id,
    points,
    (stroke.width * safeFactor).clamp(0.2, 80.0).toDouble(),
  );
}

/// Rotates [stroke] by [radians] around a canonical anchor. With canonical
/// y-up, a positive angle is counter-clockwise; pass a negative angle for the
/// clockwise direction shown by the UI.
Stroke rotateStroke({
  required Stroke stroke,
  required String id,
  required double radians,
  required double centerX,
  required double centerY,
}) {
  final cos = math.cos(radians);
  final sin = math.sin(radians);
  final points = <InkPoint>[
    for (final point in stroke.points)
      InkPoint(
        x: centerX + (point.x - centerX) * cos - (point.y - centerY) * sin,
        y: centerY + (point.x - centerX) * sin + (point.y - centerY) * cos,
        pressure: point.pressure,
        t: point.t,
      ),
  ];
  return _rewrite(stroke, id, points, stroke.width);
}

Stroke _rewrite(
  Stroke stroke,
  String id,
  List<InkPoint> points,
  double width, [
  List<double>? bbox,
]) {
  return Stroke(
    id: id,
    page: stroke.page,
    tool: stroke.tool,
    color: stroke.color,
    width: width,
    points: points,
    bbox: bbox ?? bboxOf(points, width),
    created: stroke.created,
    author: stroke.author,
  );
}
