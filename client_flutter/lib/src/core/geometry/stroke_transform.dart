/// Pure stroke transforms used by lasso move (and future scale/rotate).
library;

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
  return Stroke(
    id: id,
    page: stroke.page,
    tool: stroke.tool,
    color: stroke.color,
    width: stroke.width,
    points: points,
    bbox: box,
    created: stroke.created,
    author: stroke.author,
  );
}
