/// In-memory view of one page's CRDT ink plus transient local/remote strokes.
library;

import 'dart:math' as math;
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
    this.smartShape = false,
  }) : outline = LiveOutline(width);

  final String id;
  final Tool tool;
  final int color;
  final double width;
  final int startedAt;

  /// True when this stroke was started with the shape pen. Captured at
  /// pointer-down so switching tools mid-stroke cannot change the result.
  final bool smartShape;
  final List<InkPoint> points = <InkPoint>[];
  final LiveOutline outline;
  ui.Path? _cachedPath;
  int _cachedPointCount = -1;
  // Pressure buckets for the wet stroke. Three buckets made width visibly
  // stepped; sixteen keeps the live stroke within ~5% of the final outline
  // while still costing one draw call per non-empty bucket.
  static const int _wetBucketCount = 16;
  final List<ui.Path> _wetPaths = <ui.Path>[
    for (var index = 0; index < _wetBucketCount; index += 1) ui.Path(),
  ];
  final List<bool> _wetUsed = List<bool>.filled(_wetBucketCount, false);

  /// Number of pressure buckets used by the low-latency wet-ink renderer.
  int get wetBucketCount => _wetBucketCount;

  /// Append-only polyline bucket in canonical space. The live overlay draws
  /// these cheap stroke paths; the exact variable-width outline is produced
  /// when the stroke is committed.
  ui.Path wetPath(int index) => _wetPaths[index];

  /// Whether a pressure bucket received at least one segment.
  bool isWetBucketUsed(int index) => _wetUsed[index];

  double wetWidth(int index) {
    final pressure = (index + 0.5) / _wetBucketCount;
    return width * (0.2 + 0.8 * pressure);
  }

  double wetDotRadius(double pressure) {
    return width * 0.5 * (0.2 + 0.8 * pressure.clamp(0.0, 1.0));
  }

  void _appendWetSegment(InkPoint previous, InkPoint point) {
    final pressure = (previous.pressure + point.pressure) * 0.5;
    final bucket = (pressure * _wetBucketCount).floor().clamp(
      0,
      _wetBucketCount - 1,
    );
    _wetUsed[bucket] = true;
    final path = _wetPaths[bucket];
    path.moveTo(previous.x, previous.y);
    path.lineTo(point.x, point.y);
  }

  bool get isEmpty => points.isEmpty;

  void addPoint(InkPoint point) {
    final previous = points.isEmpty ? null : points.last;
    points.add(point);
    outline.push(point);
    if (previous != null) _appendWetSegment(previous, point);
  }

  void rebuildOutline() {
    outline.reset(width);
    for (final path in _wetPaths) {
      path.reset();
    }
    for (var index = 0; index < _wetBucketCount; index += 1) {
      _wetUsed[index] = false;
    }
    InkPoint? previous;
    for (final point in points) {
      outline.push(point);
      if (previous != null) _appendWetSegment(previous, point);
      previous = point;
    }
    _cachedPath = null;
    _cachedPointCount = -1;
  }

  /// Build the live outline once per sample. Prediction frames repaint the
  /// overlay without adding points, so caching by point count avoids rebuilding
  /// an O(n) path every display frame.
  ui.Path buildPath() {
    final cached = _cachedPath;
    if (cached != null && _cachedPointCount == points.length) return cached;
    final polygon = outline.polygon();
    final path = ui.Path();
    if (polygon.isNotEmpty) {
      path.addPolygon(<ui.Offset>[
        for (final point in polygon) ui.Offset(point.x, point.y),
      ], true);
    }
    _cachedPath = path;
    _cachedPointCount = points.length;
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

class _InkChunk {
  _InkChunk(this.strokes);

  final List<Stroke> strokes;
  ui.Picture? picture;

  void dispose() {
    picture?.dispose();
    picture = null;
  }
}

/// Snapshot-backed page model. All coordinates are canonical PDF points.
class InkPageModel extends ChangeNotifier {
  List<Stroke> _strokes = const <Stroke>[];
  List<TextAnnotation> _texts = const <TextAnnotation>[];
  Set<String> _hiddenIds = const <String>{};
  Set<String> _hiddenTextIds = const <String>{};
  final Map<String, ui.Path> _pathCache = <String, ui.Path>{};
  ActiveInk? _active;
  PredictedInk? _prediction;
  final Map<String, Stroke> _remoteLive = <String, Stroke>{};
  final List<_InkChunk> _chunks = <_InkChunk>[];
  bool _chunksValid = true;
  static const int _chunkStrokes = 48;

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
    _invalidateChunks();
    notifyListeners();
  }

  /// Texts temporarily omitted from the committed layer while a lasso
  /// selection is dragged; the overlay draws them at the live offset.
  Set<String> get hiddenTextIds => _hiddenTextIds;

  void setHiddenTextIds(Set<String> ids) {
    if (_hiddenTextIds.length == ids.length && _hiddenTextIds.containsAll(ids)) {
      return;
    }
    _hiddenTextIds = Set<String>.unmodifiable(ids);
    committedRevision.value += 1;
    notifyListeners();
  }

  /// Replace one text in place (move/scale/rotate keeps its CRDT id).
  void replaceText(TextAnnotation text) {
    final index = _texts.indexWhere((entry) => entry.id == text.id);
    if (index < 0) {
      _texts = List<TextAnnotation>.unmodifiable(<TextAnnotation>[
        ..._texts,
        text,
      ]);
    } else {
      final next = List<TextAnnotation>.of(_texts);
      next[index] = text;
      _texts = List<TextAnnotation>.unmodifiable(next);
    }
    committedRevision.value += 1;
    notifyListeners();
  }

  /// Draw committed ink as a small number of cached pictures. Appending a
  /// stroke only re-records the last chunk instead of the whole page.
  void drawCommitted(ui.Canvas canvas) {
    _ensureChunks();
    for (final chunk in _chunks) {
      final picture = chunk.picture;
      if (picture != null) canvas.drawPicture(picture);
    }
  }

  void _ensureChunks() {
    if (_chunksValid) return;
    for (final chunk in _chunks) {
      chunk.dispose();
    }
    _chunks.clear();
    var index = 0;
    while (index < _strokes.length) {
      final end = math.min(index + _chunkStrokes, _strokes.length);
      final slice = <Stroke>[
        for (var cursor = index; cursor < end; cursor += 1)
          if (!_hiddenIds.contains(_strokes[cursor].id)) _strokes[cursor],
      ];
      if (slice.isNotEmpty) {
        final chunk = _InkChunk(slice);
        chunk.picture = _recordChunk(slice);
        _chunks.add(chunk);
      }
      index = end;
    }
    _chunksValid = true;
  }

  ui.Picture _recordChunk(List<Stroke> strokes) {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    for (final stroke in strokes) {
      canvas.drawPath(
        pathFor(stroke),
        ui.Paint()
          ..style = ui.PaintingStyle.fill
          ..isAntiAlias = true
          ..color = colorFromRgba(stroke.color, stroke.tool.alpha),
      );
    }
    return recorder.endRecording();
  }

  void _invalidateChunks() {
    for (final chunk in _chunks) {
      chunk.dispose();
    }
    _chunks.clear();
    _chunksValid = false;
    committedRevision.value += 1;
  }

  void replaceSnapshot(List<Stroke> strokes, List<TextAnnotation> texts) {
    _strokes = List<Stroke>.unmodifiable(strokes);
    _texts = List<TextAnnotation>.unmodifiable(texts);
    _hiddenIds = const <String>{};
    _hiddenTextIds = const <String>{};
    _pathCache.clear();
    _invalidateChunks();
    notifyListeners();
  }

  void addStroke(Stroke stroke) {
    _strokes = List<Stroke>.unmodifiable(<Stroke>[..._strokes, stroke]);
    _pathCache.remove(stroke.id);
    if (_chunksValid && _hiddenIds.isEmpty) {
      final last = _chunks.isEmpty ? null : _chunks.last;
      if (last != null && last.strokes.length < _chunkStrokes) {
        last.strokes.add(stroke);
        last.picture?.dispose();
        last.picture = _recordChunk(last.strokes);
      } else {
        final chunk = _InkChunk(<Stroke>[stroke]);
        chunk.picture = _recordChunk(chunk.strokes);
        _chunks.add(chunk);
      }
      committedRevision.value += 1;
    } else {
      _invalidateChunks();
    }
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
    if (_hiddenTextIds.any(ids.contains)) {
      _hiddenTextIds = Set<String>.unmodifiable(
        _hiddenTextIds.where((id) => !ids.contains(id)),
      );
    }
    for (final id in ids) {
      _pathCache.remove(id);
    }
    _invalidateChunks();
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
    for (final chunk in _chunks) {
      chunk.dispose();
    }
    _chunks.clear();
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
