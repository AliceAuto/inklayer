/// In-memory view of one page's CRDT ink plus transient local/remote strokes.
library;

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../core/geometry/stroke_outline.dart';
import '../core/model/ink.dart';

/// The stroke currently under the pen, before it is committed to the CRDT.
class ActiveInk {
  ActiveInk({
    required this.id,
    required this.tool,
    required this.color,
    required this.width,
    required this.startedAt,
  }) : outline = LiveOutline(width);

  final String id;
  final Tool tool;
  final int color;
  final double width;
  final int startedAt;
  final List<InkPoint> points = <InkPoint>[];
  final LiveOutline outline;

  bool get isEmpty => points.isEmpty;

  void addPoint(InkPoint point) {
    points.add(point);
    outline.push(point);
  }

  void rebuildOutline() {
    outline.reset(width);
    for (final point in points) {
      outline.push(point);
    }
  }

  /// Incremental outline path; only the tail is re-tangented when a sample
  /// arrives, so a long stroke does not rebuild its polygon every frame.
  ui.Path buildPath() {
    final path = ui.Path();
    outline.trace(_PathSink(path));
    return path;
  }
}

/// Render-only leading-edge tail. It is deliberately separate from
/// [ActiveInk]: predicted points never reach the CRDT, wire protocol, PDF
/// baker or undo stack.
class PredictedInk {
  PredictedInk({
    required List<InkPoint> points,
    required this.tool,
    required this.color,
    required this.width,
    this.debug = false,
    this.confidence = 1.0,
  }) : points = List<InkPoint>.unmodifiable(points);

  final List<InkPoint> points;
  final Tool tool;
  final int color;
  final double width;

  /// High-contrast diagnostic rendering (Ctrl+Shift+P), never persisted.
  final bool debug;

  /// Kalman confidence 0..1; uncertain tails fade instead of claiming a
  /// precise future position.
  final double confidence;
}

class _PathSink implements PathSink {
  _PathSink(this.path);

  final ui.Path path;

  @override
  void beginPath() {}

  @override
  void moveTo(double x, double y) => path.moveTo(x, y);

  @override
  void lineTo(double x, double y) => path.lineTo(x, y);

  @override
  void closePath() => path.close();
}

/// Snapshot-backed page model. All coordinates are canonical PDF points.
class InkPageModel extends ChangeNotifier {
  List<Stroke> _strokes = const <Stroke>[];
  List<TextAnnotation> _texts = const <TextAnnotation>[];
  Set<String> _hiddenIds = const <String>{};
  final Map<String, ui.Path> _pathCache = <String, ui.Path>{};
  ActiveInk? _active;
  PredictedInk? _prediction;
  final Map<String, Stroke> _remoteLive = <String, Stroke>{};
  ui.Picture? _strokePicture;
  bool _strokePictureDirty = true;

  /// Bumped only when committed strokes/texts change. The PDF base layer
  /// listens to this instead of the active-stroke notifier, so writing a long
  /// stroke does not repaint tiles and the committed picture every frame.
  final ValueNotifier<int> committedRevision = ValueNotifier<int>(0);

  List<Stroke> get strokes => _strokes;

  List<TextAnnotation> get texts => _texts;

  ActiveInk? get active => _active;

  PredictedInk? get prediction => _prediction;

  Map<String, Stroke> get remoteLive => _remoteLive;

  /// Strokes temporarily omitted from the committed picture, used while a
  /// lasso selection is being dragged in the overlay.
  Set<String> get hiddenIds => _hiddenIds;

  void setHiddenStrokeIds(Set<String> ids) {
    if (_hiddenIds.length == ids.length && _hiddenIds.containsAll(ids)) {
      return;
    }
    _hiddenIds = Set<String>.unmodifiable(ids);
    _invalidateStrokePicture();
    notifyListeners();
  }

  /// All committed ink recorded once in canonical space. Pan/zoom and active
  /// pen samples never rebuild this picture.
  ui.Picture get strokePicture {
    final cached = _strokePicture;
    if (!_strokePictureDirty && cached != null) return cached;
    cached?.dispose();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    for (final stroke in _strokes) {
      if (_hiddenIds.contains(stroke.id)) continue;
      canvas.drawPath(
        pathFor(stroke),
        ui.Paint()
          ..style = ui.PaintingStyle.fill
          ..isAntiAlias = true
          ..color = colorFromRgba(stroke.color, stroke.tool.alpha),
      );
    }
    final picture = recorder.endRecording();
    _strokePicture = picture;
    _strokePictureDirty = false;
    return picture;
  }

  void _invalidateStrokePicture() {
    _strokePicture?.dispose();
    _strokePicture = null;
    _strokePictureDirty = true;
    committedRevision.value += 1;
  }

  void replaceSnapshot(List<Stroke> strokes, List<TextAnnotation> texts) {
    _strokes = List<Stroke>.unmodifiable(strokes);
    _texts = List<TextAnnotation>.unmodifiable(texts);
    _hiddenIds = const <String>{};
    _pathCache.clear();
    _invalidateStrokePicture();
    notifyListeners();
  }

  void addStroke(Stroke stroke) {
    _strokes = List<Stroke>.unmodifiable(<Stroke>[..._strokes, stroke]);
    _pathCache.remove(stroke.id);
    _invalidateStrokePicture();
    notifyListeners();
  }

  void removeIds(Set<String> ids) {
    if (ids.isEmpty) return;
    _strokes = List<Stroke>.unmodifiable(
      _strokes.where((stroke) => !ids.contains(stroke.id)),
    );
    _texts = List<TextAnnotation>.unmodifiable(
      _texts.where((text) => !ids.contains(text.id)),
    );
    if (_hiddenIds.any(ids.contains)) {
      _hiddenIds = Set<String>.unmodifiable(
        _hiddenIds.where((id) => !ids.contains(id)),
      );
    }
    for (final id in ids) {
      _pathCache.remove(id);
    }
    _invalidateStrokePicture();
    notifyListeners();
  }

  void setActive(ActiveInk? active) {
    _active = active;
    notifyListeners();
  }

  void touchActive() {
    if (_active != null) notifyListeners();
  }

  void setPrediction(PredictedInk? prediction) {
    _prediction = prediction;
  }

  void clearPrediction() {
    if (_prediction == null) return;
    _prediction = null;
    notifyListeners();
  }

  void putRemoteLive(Stroke stroke) {
    _remoteLive[stroke.id] = stroke;
    notifyListeners();
  }

  void removeRemoteLive(String id) {
    if (_remoteLive.remove(id) != null) notifyListeners();
  }

  void clearRemoteLive() {
    if (_remoteLive.isEmpty) return;
    _remoteLive.clear();
    notifyListeners();
  }

  ui.Path pathFor(Stroke stroke) {
    final cached = _pathCache[stroke.id];
    if (cached != null) return cached;
    final path = buildStrokePath(stroke.points, stroke.width);
    _pathCache[stroke.id] = path;
    return path;
  }

  @override
  void dispose() {
    _invalidateStrokePicture();
    committedRevision.dispose();
    super.dispose();
  }
}

/// Traces a deterministic variable-width outline into a Flutter path.
ui.Path buildStrokePath(List<InkPoint> points, double width) {
  final path = ui.Path();
  final polygon = strokeOutline(points, width);
  if (polygon.isEmpty) return path;
  path.moveTo(polygon.first.x, polygon.first.y);
  for (var index = 1; index < polygon.length; index += 1) {
    path.lineTo(polygon[index].x, polygon[index].y);
  }
  path.close();
  return path;
}

/// `0xRRGGBBAA` (wire/CRDT) → Flutter `0xAARRGGBB`, with an opacity factor.
ui.Color colorFromRgba(int rgba, [double opacity = 1.0]) {
  final alpha = ((rgba & 0xff) * opacity).round().clamp(0, 255);
  return ui.Color((alpha << 24) | ((rgba >> 8) & 0xffffff));
}
