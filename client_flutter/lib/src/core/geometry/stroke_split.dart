import '../model/ink.dart';

/// Split a stroke into the runs that survive an eraser circle.
///
/// The eraser is object-level today; this helper is the pure geometry part of
/// partial erase. Hit samples are removed, and each remaining run becomes a
/// separate stroke. Runs of one point are dropped because they are not useful
/// fragments (the original was a dot or a very short tap).
List<List<InkPoint>> survivingRuns(
  List<InkPoint> points, {
  required double eraserX,
  required double eraserY,
  required double radius,
  required double strokeWidth,
}) {
  if (points.isEmpty) return const <List<InkPoint>>[];
  final hitRadius = radius + strokeWidth / 2;
  final runs = <List<InkPoint>>[];
  var current = <InkPoint>[];
  for (final point in points) {
    final dx = point.x - eraserX;
    final dy = point.y - eraserY;
    final hit = dx * dx + dy * dy <= hitRadius * hitRadius;
    if (hit) {
      if (current.length >= 2) runs.add(current);
      current = <InkPoint>[];
    } else {
      current.add(point);
    }
  }
  if (current.length >= 2) runs.add(current);
  return runs;
}
