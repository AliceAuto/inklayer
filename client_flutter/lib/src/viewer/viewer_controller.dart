/// One open document: viewport, tools, input state machine and sync.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:uuid/uuid.dart';

import '../api/api_client.dart';
import '../core/geometry/coord_transformer.dart';
import '../core/geometry/gestures.dart';
import '../core/geometry/selection_box.dart';
import '../core/geometry/shape_assets.dart';
import '../core/geometry/shape_recognizer.dart';
import '../core/geometry/stroke_split.dart';
import '../core/geometry/stroke_transform.dart';
import '../core/geometry/text_transform.dart';
import '../core/gestures/ink_predictor.dart';
import '../core/gestures/prediction_tuner.dart';
import '../core/model/ink.dart';
import '../core/model/laser.dart';
import '../core/model/pressure_curve.dart';
import '../core/model/pressure_shaper.dart';
import '../core/sync/wire.dart';
import '../export/page_svg.dart';
import '../models/doc.dart';
import '../platform/ink_telemetry.dart';
import '../render/ink_page.dart';
import '../render/tile_source.dart';
import '../rust/api/store.dart';
import '../sync/local_state_store.dart';
import '../sync/sync_controller.dart';

enum ViewerTool { pen, highlighter, marker, shape, laser, eraser, lasso }

/// Whether the server has acknowledged the latest local edits with a bake.
enum InkSaveState { saved, saving, error }

/// Handles around the selection frame, in canonical corner order.
enum _SelectionHandle { bottomLeft, bottomRight, topRight, topLeft, rotate }

const double _palmWindowMs = 500;
const double _palmContactPx = 60;
const int _maxActivePoints = 8192;

class BrushSettings {
  BrushSettings({
    this.penWidth = 2.2,
    this.highlighterWidth = 14,
    this.markerWidth = 4.5,
    this.eraserRadius = 6,
    this.laserWidth = 2.5,
    this.penColor = 0x111827ff,
    this.highlighterColor = 0xffd400ff,
    this.markerColor = 0x2563ebff,
    this.laserColor = 0xff3b30ff,
    this.pressureCurve = PressureCurve.linear,
    this.pressureGain = 1.35,
  });

  double penWidth;
  double highlighterWidth;
  double markerWidth;
  double eraserRadius;
  double laserWidth;
  int penColor;
  int highlighterColor;
  int markerColor;
  int laserColor;
  PressureCurve pressureCurve;
  double pressureGain;

  double widthFor(ViewerTool tool) => switch (tool) {
    ViewerTool.pen || ViewerTool.shape => penWidth,
    ViewerTool.highlighter => highlighterWidth,
    ViewerTool.marker => markerWidth,
    ViewerTool.eraser => eraserRadius,
    ViewerTool.lasso => 1,
    ViewerTool.laser => laserWidth,
  };

  int colorFor(ViewerTool tool) => switch (tool) {
    ViewerTool.pen || ViewerTool.shape => penColor,
    ViewerTool.highlighter => highlighterColor,
    ViewerTool.marker => markerColor,
    ViewerTool.eraser => 0,
    ViewerTool.lasso => 0,
    ViewerTool.laser => laserColor,
  };
}

class _PanGesture {
  _PanGesture(this.startViewport, this.startPoint);

  final Viewport startViewport;
  final Pt startPoint;
}

class _PinchGesture {
  _PinchGesture(
    this.startViewport,
    this.startMid,
    this.startDistance,
    this.startPointers,
  );

  final Viewport startViewport;
  final Pt startMid;
  final double startDistance;
  final Map<int, Pt> startPointers;
}

class UndoEntry {
  UndoEntry({
    this.added = const <String>[],
    this.deleted = const <String>[],
    this.texts = const <TextAnnotation>[],
  });

  final List<String> added;
  final List<String> deleted;
  final List<TextAnnotation> texts;
}

/// MVC controller for the viewer. Rendering is delegated to [InkPageModel] and
/// [PagePainter]; network/CRDT to [SyncController].
class ViewerController extends ChangeNotifier {
  ViewerController._({
    required this.api,
    required DocManifest manifest,
    required this.docId,
    required this.author,
    required this.serverUrl,
    required this.token,
    required this.localState,
    required this.deviceKind,
    this.onUpdateAvailable,
    this.onTextRequest,
    this.onTextEditRequest,
    this.forceTouchPan = false,
    int initialPage = 1,
    this.controlRequestId,
    this.readOnly = false,
  }) : _manifest = manifest,
       _pageIndex = _clampPage(manifest, initialPage),
       transformer = CoordTransformer(
         _pageBoxFor(manifest, _clampPage(manifest, initialPage)),
       );

  static Future<ViewerController> open({
    required ApiClient api,
    required DocManifest manifest,
    required String docId,
    required String author,
    required String serverUrl,
    required String token,
    required int deviceKind,
    LocalStateStore? localState,
    VoidCallback? onUpdateAvailable,
    ValueChanged<Pt>? onTextRequest,
    ValueChanged<TextAnnotation>? onTextEditRequest,
    bool forceTouchPan = false,
    int initialPage = 1,
    String? controlRequestId,
    bool readOnly = false,
  }) async {
    final controller = ViewerController._(
      api: api,
      manifest: manifest,
      docId: docId,
      author: author,
      serverUrl: serverUrl,
      token: token,
      localState: localState ?? LocalStateStore(),
      deviceKind: deviceKind,
      onUpdateAvailable: onUpdateAvailable,
      onTextRequest: onTextRequest,
      onTextEditRequest: onTextEditRequest,
      forceTouchPan: forceTouchPan,
      initialPage: initialPage,
      controlRequestId: controlRequestId,
      readOnly: readOnly,
    );
    await controller._initialize();
    return controller;
  }

  final ApiClient api;
  final String docId;
  final String author;
  final String serverUrl;
  final String token;
  final LocalStateStore localState;
  final int deviceKind;
  final VoidCallback? onUpdateAvailable;
  final ValueChanged<Pt>? onTextRequest;
  final ValueChanged<TextAnnotation>? onTextEditRequest;

  /// Tablets keep one finger for panning; only a pen/mouse draws. Users can
  /// turn this off from the viewer menu to draw with a finger as well.
  bool forceTouchPan;

  /// Control request that caused this document to open, if any.
  String? controlRequestId;

  /// Link/control requests with `intent=view` open without edit tools.
  final bool readOnly;

  final InkPageModel ink = InkPageModel();
  final ValueNotifier<int> viewportRevision = ValueNotifier<int>(0);
  final BrushSettings brushes = BrushSettings();
  final List<UndoEntry> _undoStack = <UndoEntry>[];

  DocManifest _manifest;
  int _pageIndex;
  CoordTransformer transformer;
  TileSource? _tileSource;
  SyncController? _sync;
  InkStore? _store;
  String? _editSessionId;
  Timer? _sessionHeartbeat;
  InkSaveState _saveState = InkSaveState.saved;

  SyncStatus _status = SyncStatus.offline;
  String? _error;
  String? _lastSyncError;
  ViewerTool _tool = ViewerTool.pen;
  double _zoom = 1;
  double _canvasWidth = 1;
  double _canvasHeight = 1;
  double _devicePixelRatio = 1;
  bool _firstLayout = true;

  int? _pointerId;
  int? _panPointerId;
  bool _erasing = false;
  bool _penDetected = false;
  bool _penActive = false;
  int _lastPenAt = 0;
  final PressureShaper _pressureShaper = PressureShaper();
  int _strokeStartMicros = 0;
  ActiveInk? _active;
  Pt? _eraserHover;
  final List<Pt> _lasso = <Pt>[];
  final Set<String> _selectedIds = <String>{};
  final Set<String> _selectedTextIds = <String>{};
  bool _lassoSelecting = false;
  bool _movingSelection = false;
  Pt _moveStartCanonical = const Pt(0, 0);
  Pt _selectionOffset = const Pt(0, 0);
  List<Stroke> _movingStrokes = const <Stroke>[];
  List<TextAnnotation> _movingTexts = const <TextAnnotation>[];
  bool _resizingSelection = false;
  bool _rotatingSelection = false;
  double _selectionScale = 1;
  double _selectionRotation = 0;
  Pt _selectionScaleAnchor = const Pt(0, 0);
  Pt _selectionScaleAxis = const Pt(1, 0);
  double _selectionScaleStartProjection = 1;
  Pt _selectionRotationCenter = const Pt(0, 0);
  double _selectionRotationStartAngle = 0;
  final List<LaserTrail> _laserTrails = <LaserTrail>[];
  LaserTrail? _laserActive;
  Timer? _laserTimer;
  final InkPredictor _predictor = InkPredictor();
  PredictionTuner? _predictionTuner;
  final List<TimedInkSample> _strokeTimedSamples = <TimedInkSample>[];
  int _lastPredictionSampleAtMs = 0;
  double _frameBudgetMs = 8.3;
  double _frameCostMs = 0;
  double _predictionQuality = 1.0;
  bool _liveSendScheduled = false;
  bool _textPlacement = false;
  bool _predictionEnabled = true;
  bool _nativeInkEnabled = false;
  bool _fingerDrawEnabled = false;
  bool _predictionDebug = false;
  double _predictionGain = 1.0;
  double _predictionHorizonMs = 8.0;
  _PanGesture? _pan;
  _PinchGesture? _pinch;
  final Map<int, Pt> _touchPoints = <int, Pt>{};
  final Map<String, Timer> _liveTimers = <String, Timer>{};
  final Map<String, int> _selfLive = <String, int>{};

  Timer? _persistTimer;
  Timer? _liveExpiryTimer;
  bool _disposed = false;

  DocManifest get manifest => _manifest;

  int get pageIndex => _pageIndex;

  int get pageCount => _manifest.pageCount;

  TileSource? get tileSource => _tileSource;

  SyncController? get sync => _sync;

  SyncStatus get status => _status;

  String? get error => _error;

  ViewerTool get tool => _tool;

  bool get predictionEnabled => _predictionEnabled;

  /// Android-only experimental native wet-ink overlay. Disabled by default
  /// until validated on device; Flutter wet ink remains the fallback.
  bool get nativeInkEnabled => _nativeInkEnabled;

  void setNativeInkEnabled(bool value) {
    if (_nativeInkEnabled == value) return;
    _nativeInkEnabled = value;
    notifyListeners();
  }

  /// Toggle one-finger panning on tablets. Pen/mouse input is unaffected.
  void setForceTouchPan(bool value) {
    if (forceTouchPan == value) return;
    forceTouchPan = value;
    notifyListeners();
  }

  bool get fingerDrawEnabled => _fingerDrawEnabled;

  /// When enabled, a finger keeps drawing even after a pen was used. Palm
  /// rejection still applies while the pen is down or just lifted.
  void setFingerDrawEnabled(bool value) {
    if (_fingerDrawEnabled == value) return;
    _fingerDrawEnabled = value;
    notifyListeners();
  }

  bool get textPlacement => _textPlacement;

  void toggleTextPlacement() {
    if (readOnly) return;
    _textPlacement = !_textPlacement;
    if (_textPlacement) {
      _clearPrediction();
      _predictor.clear();
    }
    notifyListeners();
  }

  /// Called after brush width/color fields are edited in the settings dialog.
  void refreshBrushSettings() => notifyListeners();

  void setPressureCurve(PressureCurve curve) {
    if (brushes.pressureCurve == curve) return;
    brushes.pressureCurve = curve;
    notifyListeners();
  }

  void setPressureGain(double gain) {
    final clamped = gain.clamp(pressureGainMin, pressureGainMax).toDouble();
    if (brushes.pressureGain == clamped) return;
    brushes.pressureGain = clamped;
    notifyListeners();
  }

  /// Gain and curve for pressure that is already temporally filtered.
  ///
  /// The native overlays filter their own samples (they have to draw them
  /// immediately) and send the filtered raw value, so this path must not
  /// filter again — shaping has to happen exactly once.
  double _shapePressure(double pressure) => shapePressure(
    pressure,
    gain: brushes.pressureGain,
    curve: brushes.pressureCurve,
  );

  bool get predictionDebug => _predictionDebug;

  bool get predictionVisible => ink.prediction != null;

  Pt? get eraserHover => _eraserHover;

  /// The eraser hit test uses a screen-space radius, so the preview radius is
  /// exactly the same number the hit test uses.
  double get eraserRadiusPx => brushes.eraserRadius;

  void updateEraserHover(Pt point) {
    if (_tool != ViewerTool.eraser) {
      clearEraserHover();
      return;
    }
    final previous = _eraserHover;
    if (previous != null &&
        (previous.x - point.x).abs() < 0.35 &&
        (previous.y - point.y).abs() < 0.35) {
      return;
    }
    _eraserHover = point;
    notifyListeners();
  }

  void clearEraserHover() {
    if (_eraserHover == null) return;
    _eraserHover = null;
    notifyListeners();
  }

  int get activeSampleCount => _active?.points.length ?? 0;

  double get predictionLeadPx {
    final predicted = ink.prediction;
    if (predicted == null || predicted.points.length < 2) return 0;
    final first = predicted.points.first;
    final last = predicted.points.last;
    final a = transformer.canonicalToScreen(first.x, first.y);
    final b = transformer.canonicalToScreen(last.x, last.y);
    final dx = b.x - a.x;
    final dy = b.y - a.y;
    return math.sqrt(dx * dx + dy * dy);
  }

  /// Optional hit test for floating UI chrome (tool dock, banners). Pointer
  /// events that land on chrome must never start ink, even if a platform
  /// delivers a duplicate event or a gap in an overlay.
  bool Function(Offset globalPosition)? _pointerGuard;

  void setPointerGuard(bool Function(Offset globalPosition)? guard) {
    _pointerGuard = guard;
  }

  bool _blockedByChrome(Offset globalPosition) {
    final guard = _pointerGuard;
    return guard != null && guard(globalPosition);
  }

  /// 0.5x–2.0x lead budget. The UI exposes this as a phone-friendly slider.
  double get predictionGain => _predictionGain;

  void setPredictionGain(double value) {
    final next = value.clamp(0.5, 2.0).toDouble();
    if ((next - _predictionGain).abs() < 0.001) return;
    _predictionGain = next;
    _clearPrediction();
    notifyListeners();
  }

  /// Toggles render-only leading-edge prediction. Disabling it never affects
  /// committed points; it only removes the translucent tail.
  void setPredictionEnabled(bool enabled) {
    if (_predictionEnabled == enabled) return;
    _predictionEnabled = enabled;
    if (!enabled) {
      _clearPrediction();
    } else if (_active != null) {
      _lastPredictionSampleAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    notifyListeners();
  }

  /// Diagnostic mode: paint the predicted tail in opaque magenta. Hidden from
  /// normal UI; Ctrl+Shift+P toggles it for latency tuning.
  void togglePredictionDebug() {
    _predictionDebug = !_predictionDebug;
    _clearPrediction();
    notifyListeners();
  }

  double get zoom => _zoom;

  bool get canUndo => _undoStack.isNotEmpty;

  /// Server-side bake acknowledgement for the status pill.
  InkSaveState get saveState => _saveState;

  /// Render the current page with baked ink as PNG bytes.
  Future<Uint8List> exportCurrentPagePng() {
    final page = _currentPage;
    final box = _pageBoxFor(_manifest, page.index);
    return api.pagePng(
      docId: docId,
      page: page.index,
      crop: <double>[box.left, box.bottom, box.width, box.height],
    );
  }

  /// Build an SVG with a raster page background and vector ink on top.
  Future<String> exportCurrentPageSvg() async {
    final page = _currentPage;
    final box = _pageBoxFor(_manifest, page.index);
    final background = await api.pagePng(
      docId: docId,
      page: page.index,
      crop: <double>[box.left, box.bottom, box.width, box.height],
      transparent: false,
      includeInk: false,
      annotations: false,
    );
    return buildPageSvg(
      transformer: CoordTransformer(box),
      strokes: ink.strokes,
      texts: ink.texts,
      backgroundPng: background,
    );
  }

  List<Pt> get lassoPoints => List<Pt>.unmodifiable(_lasso);
  Set<String> get selectedIds => Set<String>.unmodifiable(_selectedIds);
  Set<String> get selectedTextIds => Set<String>.unmodifiable(_selectedTextIds);
  int get selectionCount => _selectedIds.length + _selectedTextIds.length;
  bool get hasSelection => selectionCount > 0;
  bool get movingSelection => _movingSelection;
  bool get resizingSelection => _resizingSelection;
  bool get rotatingSelection => _rotatingSelection;
  bool get transformingSelection =>
      _movingSelection || _resizingSelection || _rotatingSelection;
  Pt get selectionOffset => _selectionOffset;

  SelectionPreview get selectionPreview => SelectionPreview(
    offset: _movingSelection ? _selectionOffset : const Pt(0, 0),
    scale: _resizingSelection ? _selectionScale : 1,
    rotation: _rotatingSelection ? _selectionRotation : 0,
    scaleAnchor: _selectionScaleAnchor,
    rotationCenter: _selectionRotationCenter,
  );

  SelectionBox? get selectionBox => _computeSelectionBox();

  List<LaserTrail> get laserTrails => <LaserTrail>[
    ..._laserTrails,
    ?_laserActive,
  ];

  void clearSelection() {
    if (_selectedIds.isEmpty && _selectedTextIds.isEmpty && _lasso.isEmpty) {
      return;
    }
    _selectedIds.clear();
    _selectedTextIds.clear();
    _lasso.clear();
    _lassoSelecting = false;
    _resetSelectionMove();
    notifyListeners();
  }

  /// Markdown image + `vesselpdf://` deep link for the current selection.
  ///
  /// Mirrors the web client's “复制双链” action so pasted notes open the same
  /// page and region.
  String? selectionLinkMarkdown() {
    if (!hasSelection) return null;
    var minX = double.infinity;
    var minY = double.infinity;
    var maxX = double.negativeInfinity;
    var maxY = double.negativeInfinity;
    for (final stroke in ink.strokes) {
      if (!_selectedIds.contains(stroke.id) || stroke.bbox.length != 4) {
        continue;
      }
      minX = math.min(minX, stroke.bbox[0]);
      minY = math.min(minY, stroke.bbox[1]);
      maxX = math.max(maxX, stroke.bbox[2]);
      maxY = math.max(maxY, stroke.bbox[3]);
    }
    for (final text in ink.texts) {
      if (!_selectedTextIds.contains(text.id)) continue;
      final box = textBBox(text);
      minX = math.min(minX, box[0]);
      minY = math.min(minY, box[1]);
      maxX = math.max(maxX, box[2]);
      maxY = math.max(maxY, box[3]);
    }
    if (!minX.isFinite || !minY.isFinite) return null;
    const pad = 6.0;
    final rect = <double>[
      minX - pad,
      minY - pad,
      maxX - minX + pad * 2,
      maxY - minY + pad * 2,
    ].map((value) => value.toStringAsFixed(2)).join(',');
    final ids = _selectedIds.join(',');
    final base = serverUrl.replaceFirst(RegExp(r'/+$'), '');
    final image = '$base/api/v1/docs/$docId/crop?page=$pageIndex&rect=$rect';
    final deepLink =
        'vesselpdf://open?doc=$docId&page=$pageIndex&rect=$rect&strokes=$ids';
    return '[![手写批注 P.$pageIndex]($image)]($deepLink)';
  }

  void deleteSelection() {
    if (readOnly || !hasSelection) return;
    final store = _store;
    if (store == null) return;
    final ids = <String>[..._selectedIds, ..._selectedTextIds];
    _resetSelectionMove();
    try {
      final update = store.deleteIds(ids: ids);
      _sync?.sendLocalUpdate(update);
      _undoStack.add(UndoEntry(deleted: ids));
      _selectedIds.clear();
      _selectedTextIds.clear();
      _lasso.clear();
      unawaited(_refreshSnapshot());
      _schedulePersist();
    } catch (error) {
      _error = '删除选中对象失败：$error';
    }
    notifyListeners();
  }

  /// Duplicate the current selection with a small offset (Ctrl+D).
  void duplicateSelection() {
    if (readOnly || !hasSelection) return;
    final store = _store;
    if (store == null) return;
    final originals = <Stroke>[
      for (final stroke in ink.strokes)
        if (_selectedIds.contains(stroke.id)) stroke,
    ];
    final textOriginals = <TextAnnotation>[
      for (final text in ink.texts)
        if (_selectedTextIds.contains(text.id)) text,
    ];
    if (originals.isEmpty && textOriginals.isEmpty) return;
    final copies = <Stroke>[
      for (final stroke in originals)
        translateStroke(stroke: stroke, id: const Uuid().v7(), dx: 12, dy: -12),
    ];
    final textCopies = <TextAnnotation>[
      for (final text in textOriginals)
        TextAnnotation(
          id: const Uuid().v7(),
          page: text.page,
          x: text.x + 12,
          y: text.y - 12,
          width: text.width,
          fontSize: text.fontSize,
          color: text.color,
          text: text.text,
          created: text.created,
          author: text.author,
          rotation: text.rotation,
        ),
    ];
    try {
      for (final stroke in copies) {
        final update = store.insertStroke(
          stroke: StrokeView(
            id: stroke.id,
            page: stroke.page,
            tool: stroke.tool.code,
            color: stroke.color,
            width: stroke.width,
            points: encodePoints(stroke.points),
            bbox: Float32List.fromList(stroke.bbox),
            created: stroke.created,
            author: stroke.author,
          ),
        );
        _sync?.sendLocalUpdate(update);
      }
      for (final text in textCopies) {
        final update = store.insertText(text: _textView(text));
        _sync?.sendLocalUpdate(update);
      }
      _undoStack.add(
        UndoEntry(
          added: <String>[
            for (final stroke in copies) stroke.id,
            for (final text in textCopies) text.id,
          ],
        ),
      );
      for (final stroke in copies) {
        ink.addStroke(stroke);
      }
      for (final text in textCopies) {
        ink.replaceText(text);
      }
      _selectedIds
        ..clear()
        ..addAll(copies.map((stroke) => stroke.id));
      _selectedTextIds
        ..clear()
        ..addAll(textCopies.map((text) => text.id));
      _schedulePersist();
    } catch (error) {
      _error = '复制选中对象失败：$error';
    }
    notifyListeners();
  }

  /// Insert a preset shape at the centre of the visible page area as a normal
  /// pen stroke, then select it so it can be moved/scaled/rotated immediately.
  void insertShapeAsset(ShapeAssetKind kind) {
    if (readOnly) return;
    final store = _store;
    if (store == null) return;
    final scale = transformer.scale <= 0 ? 1.0 : transformer.scale;
    final size = (110.0 / scale).clamp(24.0, 180.0).toDouble();
    final height = switch (kind) {
      ShapeAssetKind.rectangle || ShapeAssetKind.ellipse => size * 0.7,
      _ => size,
    };
    final screenCenter = Pt(_canvasWidth / 2, _canvasHeight / 2);
    final canonical = transformer.screenToCanonical(
      screenCenter.x,
      screenCenter.y,
    );
    final crop = transformer.page.crop;
    final marginX = size / 2 + 6 / scale;
    final marginY = height / 2 + 6 / scale;
    double clampAxis(double value, double low, double high, double fallback) {
      if (low > high) return fallback;
      return value.clamp(low, high).toDouble();
    }

    final cx = clampAxis(
      canonical.x,
      crop[0] + marginX,
      crop[2] - marginX,
      (crop[0] + crop[2]) / 2,
    );
    final cy = clampAxis(
      canonical.y,
      crop[1] + marginY,
      crop[3] - marginY,
      (crop[1] + crop[3]) / 2,
    );
    final points = shapeAssetPoints(
      kind,
      centerX: cx,
      centerY: cy,
      width: size,
      height: height,
    );
    if (points.isEmpty) return;
    final width = brushes.widthFor(ViewerTool.shape);
    final color = brushes.colorFor(ViewerTool.shape);
    final stroke = Stroke(
      id: const Uuid().v7(),
      page: _pageIndex,
      tool: Tool.pen,
      color: color,
      width: width,
      points: points,
      bbox: bboxOf(points, width),
      created: DateTime.now().millisecondsSinceEpoch,
      author: author,
    );
    try {
      final update = store.insertStroke(
        stroke: StrokeView(
          id: stroke.id,
          page: stroke.page,
          tool: stroke.tool.code,
          color: stroke.color,
          width: stroke.width,
          points: encodePoints(stroke.points),
          bbox: Float32List.fromList(stroke.bbox),
          created: stroke.created,
          author: stroke.author,
        ),
      );
      _sync?.sendLocalUpdate(update);
      ink.addStroke(stroke);
      _undoStack.add(UndoEntry(added: <String>[stroke.id]));
      if (_tool != ViewerTool.lasso) setTool(ViewerTool.lasso);
      _selectedIds
        ..clear()
        ..add(stroke.id);
      _selectedTextIds.clear();
      _lasso.clear();
      _lassoSelecting = false;
      _schedulePersist();
    } catch (error) {
      _error = '插入图形失败：$error';
    }
    notifyListeners();
  }

  /// Scale the current selection around its combined bbox center.
  void scaleSelection(double factor) {
    if (readOnly || !hasSelection || !factor.isFinite) return;
    if (factor <= 0) return;
    final center = _selectionCenter();
    if (center == null) return;
    _applySelectionTransform(
      buildStroke: (stroke, id) => scaleStroke(
        stroke: stroke,
        id: id,
        factor: factor,
        centerX: center.x,
        centerY: center.y,
      ),
      buildText: (text) =>
          scaleText(text, factor: factor, centerX: center.x, centerY: center.y),
    );
  }

  /// Rotate the current selection around its combined bbox center. Positive
  /// radians are counter-clockwise in canonical/PDF space; the UI passes a
  /// negative angle for a clockwise turn.
  void rotateSelection(double radians) {
    if (readOnly || !hasSelection || !radians.isFinite) return;
    final center = _selectionCenter();
    if (center == null) return;
    _applySelectionTransform(
      buildStroke: (stroke, id) => rotateStroke(
        stroke: stroke,
        id: id,
        radians: radians,
        centerX: center.x,
        centerY: center.y,
      ),
      buildText: (text) => rotateText(
        text,
        radians: radians,
        centerX: center.x,
        centerY: center.y,
      ),
    );
  }

  /// Recolor the current selection while keeping its geometry.
  void recolorSelection(int color) {
    if (readOnly || !hasSelection) return;
    _applySelectionTransform(
      buildStroke: (stroke, id) => Stroke(
        id: id,
        page: stroke.page,
        tool: stroke.tool,
        color: color,
        width: stroke.width,
        points: stroke.points,
        bbox: stroke.bbox,
        created: stroke.created,
        author: stroke.author,
      ),
      buildText: (text) => text.copyWith(color: color),
    );
  }

  SelectionBox? _computeSelectionBox() {
    var minX = double.infinity;
    var minY = double.infinity;
    var maxX = double.negativeInfinity;
    var maxY = double.negativeInfinity;
    for (final stroke in ink.strokes) {
      if (!_selectedIds.contains(stroke.id) || stroke.bbox.length != 4) {
        continue;
      }
      minX = math.min(minX, stroke.bbox[0]);
      minY = math.min(minY, stroke.bbox[1]);
      maxX = math.max(maxX, stroke.bbox[2]);
      maxY = math.max(maxY, stroke.bbox[3]);
    }
    for (final text in ink.texts) {
      if (!_selectedTextIds.contains(text.id)) continue;
      final box = textBBox(text);
      minX = math.min(minX, box[0]);
      minY = math.min(minY, box[1]);
      maxX = math.max(maxX, box[2]);
      maxY = math.max(maxY, box[3]);
    }
    if (!minX.isFinite || !minY.isFinite) return null;
    return SelectionBox(minX: minX, minY: minY, maxX: maxX, maxY: maxY);
  }

  Pt? _selectionCenter() => _computeSelectionBox()?.center;

  void _applySelectionTransform({
    Stroke Function(Stroke stroke, String id)? buildStroke,
    TextAnnotation Function(TextAnnotation text)? buildText,
  }) {
    final store = _store;
    if (store == null) return;
    final strokeOriginals = <Stroke>[
      for (final stroke in ink.strokes)
        if (_selectedIds.contains(stroke.id)) stroke,
    ];
    final textOriginals = <TextAnnotation>[
      for (final text in ink.texts)
        if (_selectedTextIds.contains(text.id)) text,
    ];
    if (strokeOriginals.isEmpty && textOriginals.isEmpty) return;
    final transformedStrokes = <Stroke>[
      if (buildStroke != null)
        for (final stroke in strokeOriginals)
          buildStroke(stroke, const Uuid().v7()),
    ];
    final transformedTexts = <TextAnnotation>[
      if (buildText != null)
        for (final text in textOriginals) buildText(text),
    ];
    _resetSelectionMove();
    try {
      final originalStrokeIds = <String>[
        for (final stroke in strokeOriginals) stroke.id,
      ];
      if (originalStrokeIds.isNotEmpty) {
        final update = store.deleteIds(ids: originalStrokeIds);
        _sync?.sendLocalUpdate(update);
      }
      for (final stroke in transformedStrokes) {
        final insert = store.insertStroke(
          stroke: StrokeView(
            id: stroke.id,
            page: stroke.page,
            tool: stroke.tool.code,
            color: stroke.color,
            width: stroke.width,
            points: encodePoints(stroke.points),
            bbox: Float32List.fromList(stroke.bbox),
            created: stroke.created,
            author: stroke.author,
          ),
        );
        _sync?.sendLocalUpdate(insert);
      }
      for (final text in transformedTexts) {
        final insert = store.insertText(text: _textView(text));
        _sync?.sendLocalUpdate(insert);
      }
      _undoStack.add(
        UndoEntry(
          added: <String>[for (final stroke in transformedStrokes) stroke.id],
          deleted: originalStrokeIds,
          texts: textOriginals,
        ),
      );
      if (originalStrokeIds.isNotEmpty) {
        ink.removeIds(originalStrokeIds.toSet());
      }
      for (final stroke in transformedStrokes) {
        ink.addStroke(stroke);
      }
      for (final text in transformedTexts) {
        ink.replaceText(text);
      }
      _selectedIds
        ..clear()
        ..addAll(transformedStrokes.map((stroke) => stroke.id));
      _selectedTextIds.retainWhere(
        (id) => transformedTexts.any((text) => text.id == id),
      );
      _schedulePersist();
    } catch (error) {
      _error = '变换选中对象失败：$error';
    }
    notifyListeners();
  }

  void _resetSelectionMove() {
    final wasHidden = ink.hiddenIds.isNotEmpty;
    final textsHidden = ink.hiddenTextIds.isNotEmpty;
    _movingSelection = false;
    _resizingSelection = false;
    _rotatingSelection = false;
    _selectionOffset = const Pt(0, 0);
    _selectionScale = 1;
    _selectionRotation = 0;
    _movingStrokes = const <Stroke>[];
    _movingTexts = const <TextAnnotation>[];
    if (wasHidden) ink.setHiddenStrokeIds(const <String>{});
    if (textsHidden) ink.setHiddenTextIds(const <String>{});
  }

  TilePageInfo get tilePage {
    final page = _currentPage;
    return TilePageInfo(
      index: page.index,
      pageBox: _pageBoxFor(_manifest, page.index),
      epoch: _manifest.epoch,
      contentTag: _manifest.contentHash,
    );
  }

  ManifestPage get _currentPage {
    final pages = _manifest.pages;
    if (pages.isEmpty) {
      return const ManifestPage(
        index: 1,
        width: 1,
        height: 1,
        displayWidth: 1,
        displayHeight: 1,
        cropbox: <double>[0, 0, 1, 1],
        rotation: 0,
        objectId: '',
      );
    }
    return pages.firstWhere(
      (page) => page.index == _pageIndex,
      orElse: () => pages.first,
    );
  }

  Future<void> _initialize() async {
    _store = createStore(docId: docId);
    final cached = await localState.load(docId);
    if (cached != null && cached.isNotEmpty) {
      try {
        _store!.loadState(bytes: cached);
      } catch (_) {
        // A corrupt local cache must not prevent opening the server document.
      }
    }
    await _refreshSnapshot();
    _tileSource = TileSource(
      baseUrl: serverUrl,
      docId: docId,
      token: token,
      cacheLimit: defaultTargetPlatform == TargetPlatform.android ? 64 : 96,
    );
    _sync = SyncController(
      serverUrl: serverUrl,
      docIdHex: docId,
      token: token,
      store: _store!,
      deviceName: author,
      deviceKind: deviceKind,
      callbacks: SyncCallbacks(
        onStatus: (status) {
          _status = status;
          // A transient reconnect error should disappear once the session is
          // live again; unrelated save errors keep their own message.
          if (status == SyncStatus.live &&
              _error != null &&
              _error == _lastSyncError) {
            _error = null;
            _lastSyncError = null;
          }
          notifyListeners();
        },
        onWelcome: (info) {
          if (info.epoch != _manifest.epoch) {
            unawaited(_refreshManifest());
          }
        },
        onRemoteInkChanged: (_) {
          unawaited(_refreshSnapshot());
          _schedulePersist();
        },
        onLiveStroke: _onRemoteLive,
        onDocEvent: _onDocEvent,
        onError: (message) {
          _lastSyncError = message;
          _error = message;
          notifyListeners();
        },
      ),
    );
    await _sync!.connect();
    if (!readOnly) _startEditSession();
    _refreshTileSourceListeners();
    SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
    notifyListeners();
  }

  void _startEditSession() {
    unawaited(() async {
      try {
        final session = await api.beginSession(docId, clientId: author);
        if (_disposed) {
          try {
            await api.endSession(session.sessionId);
          } catch (_) {
            // Best-effort cleanup; the server lease expires anyway.
          }
          return;
        }
        _editSessionId = session.sessionId;
        final requestId = controlRequestId;
        if (requestId != null && requestId.isNotEmpty) {
          unawaited(
            api
                .reportControlStatus(requestId, 'editing', clientId: author)
                .catchError((_) {}),
          );
        }
        _sessionHeartbeat?.cancel();
        _sessionHeartbeat = Timer.periodic(const Duration(seconds: 15), (_) {
          final id = _editSessionId;
          if (id != null) unawaited(_heartbeatEditSession(id));
        });
      } catch (error) {
        // Older servers do not expose sessions yet; drawing must still work.
        debugPrint('edit session begin skipped: $error');
      }
    }());
  }

  Future<void> _heartbeatEditSession(String sessionId) async {
    try {
      await api.heartbeatSession(sessionId);
    } catch (error) {
      if (error is ApiException && error.statusCode == 404) {
        _sessionHeartbeat?.cancel();
        _sessionHeartbeat = null;
        if (_editSessionId == sessionId) _editSessionId = null;
      }
      debugPrint('edit session heartbeat failed: $error');
    }
  }

  void _endEditSession() {
    _sessionHeartbeat?.cancel();
    _sessionHeartbeat = null;
    final id = _editSessionId;
    final requestId = controlRequestId;
    _editSessionId = null;
    if (id == null) return;
    unawaited(() async {
      try {
        await api.endSession(id, flush: true);
        if (requestId != null && requestId.isNotEmpty) {
          await api.reportControlStatus(requestId, 'ended', clientId: author);
        }
      } catch (error) {
        debugPrint('edit session end failed: $error');
      }
    }());
  }

  void setControlRequestId(String? requestId) {
    controlRequestId = requestId;
    if (requestId == null || requestId.isEmpty || _editSessionId == null) {
      return;
    }
    unawaited(
      api
          .reportControlStatus(requestId, 'editing', clientId: author)
          .catchError((_) {}),
    );
  }

  void _refreshTileSourceListeners() {
    final source = _tileSource;
    if (source == null) return;
    source.revision.addListener(_onTilesChanged);
  }

  void _onTilesChanged() {
    if (!_disposed) notifyListeners();
  }

  void attachViewport(Size size, double devicePixelRatio) {
    if (size.width <= 0 || size.height <= 0) return;
    final changed =
        size.width != _canvasWidth ||
        size.height != _canvasHeight ||
        devicePixelRatio != _devicePixelRatio;
    _canvasWidth = size.width;
    _canvasHeight = size.height;
    _devicePixelRatio = devicePixelRatio;
    _frameBudgetMs = _frameDurationMs();
    if (!changed) return;
    if (_firstLayout) {
      _firstLayout = false;
      fitPage();
    } else {
      viewportRevision.value += 1;
      notifyListeners();
    }
  }

  void fitPage() {
    final display = transformer.displaySize;
    final availableWidth = math.max(1.0, _canvasWidth - 48);
    final availableHeight = math.max(1.0, _canvasHeight - 48);
    final scale = math
        .min(availableWidth / display.width, availableHeight / display.height)
        .clamp(MIN_SCALE, 8.0);
    final panX = (_canvasWidth - display.width * scale) / 2;
    final panY = (_canvasHeight - display.height * scale) / 2;
    _setViewport(Viewport(scale: scale, panX: panX, panY: panY));
  }

  void zoomBy(double factor) {
    zoomAt(factor, Pt(_canvasWidth / 2, _canvasHeight / 2));
  }

  void zoomAt(double factor, Pt focal) {
    final before = transformer.screenToCanonical(focal.x, focal.y);
    final scale = (transformer.scale * factor).clamp(MIN_SCALE, MAX_SCALE);
    final probe = CoordTransformer(transformer.page, Viewport(scale: scale));
    final mapped = probe.canonicalToScreen(before.x, before.y);
    _setViewport(
      Viewport(
        scale: scale,
        panX: focal.x - mapped.x,
        panY: focal.y - mapped.y,
      ),
    );
  }

  void resetZoom() {
    zoomAt(1.0 / transformer.scale, Pt(_canvasWidth / 2, _canvasHeight / 2));
  }

  void _setViewport(Viewport viewport) {
    transformer.setViewport(viewport);
    _zoom = transformer.scale;
    viewportRevision.value += 1;
    notifyListeners();
  }

  void goToPage(int page) {
    final maxPage = pageCount < 1 ? 1 : pageCount;
    final clamped = page < 1 ? 1 : (page > maxPage ? maxPage : page);
    if (clamped == _pageIndex) return;
    _clearPrediction();
    _predictor.clear();
    _lasso.clear();
    _selectedIds.clear();
    _selectedTextIds.clear();
    _lassoSelecting = false;
    _resetSelectionMove();
    _clearLaser();
    _pageIndex = clamped;
    final pageBox = _pageBoxFor(_manifest, clamped);
    final currentScale = transformer.scale;
    transformer = CoordTransformer(pageBox);
    _fitAfterPageChange(currentScale);
    _refreshSnapshot();
    notifyListeners();
  }

  void _fitAfterPageChange(double scale) {
    final display = transformer.displaySize;
    final panX = (_canvasWidth - display.width * scale) / 2;
    final panY = (_canvasHeight - display.height * scale) / 2;
    transformer.setViewport(Viewport(scale: scale, panX: panX, panY: panY));
    _zoom = transformer.scale;
    viewportRevision.value += 1;
  }

  void setTool(ViewerTool tool) {
    if (readOnly || _tool == tool) return;
    if (_active != null) _commitActive();
    if (_laserActive != null) _finishLaser();
    _clearPrediction();
    _predictor.clear();
    if (tool != ViewerTool.eraser) _eraserHover = null;
    if (tool != ViewerTool.lasso) {
      _lasso.clear();
      _selectedIds.clear();
      _selectedTextIds.clear();
      _lassoSelecting = false;
      _resetSelectionMove();
    }
    _textPlacement = false;
    _tool = tool;
    notifyListeners();
  }

  TextAnnotation? _hitTextAt(Pt point) {
    for (final text in ink.texts.reversed) {
      if (textContains(text, point, padding: 4)) return text;
    }
    return null;
  }

  void updateText(
    TextAnnotation existing, {
    required String text,
    required double fontSize,
  }) {
    if (readOnly) return;
    final value = text.trim();
    final store = _store;
    if (value.isEmpty || store == null) return;
    final record = TextView(
      id: existing.id,
      page: existing.page,
      x: existing.x,
      y: existing.y,
      width: existing.width,
      fontSize: fontSize.clamp(6.0, 96.0),
      color: existing.color,
      text: value,
      created: existing.created,
      author: existing.author,
      rotation: existing.rotation,
    );
    try {
      final update = store.insertText(text: record);
      _sync?.sendLocalUpdate(update);
      _undoStack.add(UndoEntry(texts: <TextAnnotation>[existing]));
      unawaited(_refreshSnapshot());
      _schedulePersist();
    } catch (error) {
      _error = '更新文本失败：$error';
    }
    notifyListeners();
  }

  void insertText({
    required String text,
    required double x,
    required double y,
    double width = 220,
    double fontSize = 14,
    int? color,
  }) {
    if (readOnly) return;
    final value = text.trim();
    final store = _store;
    if (value.isEmpty || store == null) return;
    final record = TextView(
      id: const Uuid().v7(),
      page: _pageIndex,
      x: quantize(x),
      y: quantize(y),
      width: width.clamp(24.0, 2000.0),
      fontSize: fontSize.clamp(6.0, 96.0),
      color: color ?? brushes.penColor,
      text: value,
      created: DateTime.now().millisecondsSinceEpoch,
      author: author,
      rotation: 0,
    );
    try {
      final update = store.insertText(text: record);
      _sync?.sendLocalUpdate(update);
      _undoStack.add(UndoEntry(added: <String>[record.id]));
      unawaited(_refreshSnapshot());
      _schedulePersist();
    } catch (error) {
      _error = '插入文本失败：$error';
    }
    notifyListeners();
  }

  void undo() {
    if (readOnly || _undoStack.isEmpty) return;
    final entry = _undoStack.removeLast();
    final store = _store;
    if (store == null) return;
    try {
      if (entry.added.isNotEmpty) {
        final update = store.deleteIds(ids: entry.added);
        _sync?.sendLocalUpdate(update);
      }
      if (entry.deleted.isNotEmpty) {
        final update = store.restoreIds(ids: entry.deleted);
        _sync?.sendLocalUpdate(update);
      }
      for (final text in entry.texts) {
        final update = store.insertText(
          text: TextView(
            id: text.id,
            page: text.page,
            x: text.x,
            y: text.y,
            width: text.width,
            fontSize: text.fontSize,
            color: text.color,
            text: text.text,
            created: text.created,
            author: text.author,
            rotation: text.rotation,
          ),
        );
        _sync?.sendLocalUpdate(update);
      }
      unawaited(_refreshSnapshot());
      _schedulePersist();
    } catch (error) {
      _error = '撤销失败：$error';
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Pointer input
  // ---------------------------------------------------------------------------

  void onPointerDown(PointerDownEvent event) {
    if (_blockedByChrome(event.position)) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final local = event.localPosition;
    final point = Pt(local.dx, local.dy);
    final isPen =
        event.kind == PointerDeviceKind.stylus ||
        event.kind == PointerDeviceKind.invertedStylus;
    final isTouch = event.kind == PointerDeviceKind.touch;
    final isMouse = event.kind == PointerDeviceKind.mouse;

    if (readOnly) {
      if (isMouse) {
        _beginMousePan(event.pointer, point);
      } else if (isTouch) {
        _touchPoints[event.pointer] = point;
        if (_touchPoints.length >= 2) {
          _beginPinch();
        } else {
          _beginPan(point);
        }
      }
      return;
    }

    if (_tool == ViewerTool.lasso) {
      if (isMouse &&
          (event.buttons & kSecondaryMouseButton != 0 ||
              event.buttons & kMiddleMouseButton != 0)) {
        _beginMousePan(event.pointer, point);
        return;
      }
      if (isTouch) {
        // A second finger during a selection drag means pan/pinch; drop the
        // in-progress lasso or move so the gesture does not fight the viewport.
        if (_lassoSelecting || transformingSelection) {
          _lassoSelecting = false;
          _lasso.clear();
          _resetSelectionMove();
          _pointerId = null;
          notifyListeners();
        }
        if (_penActive) {
          if (now - _lastPenAt < 1500) return;
          _penActive = false;
        }
        if ((_penActive || now - _lastPenAt < _palmWindowMs) &&
            event.radiusMajor * 2 > _palmContactPx) {
          return;
        }
        _touchPoints[event.pointer] = point;
        if (_touchPoints.length >= 2) {
          _beginPinch();
          return;
        }
        // Tablets, or a device where a pen was just seen, reserve one-finger
        // touch for panning. Phones can lasso with a finger.
        if (forceTouchPan ||
            (!_fingerDrawEnabled &&
                (_penDetected || now - _lastPenAt < _palmWindowMs))) {
          _beginPan(point);
          return;
        }
      }
      if (isPen || isMouse || isTouch) {
        if (hasSelection) {
          final handle = _selectionHandleAt(point);
          if (handle != null) {
            _beginSelectionHandleDrag(event.pointer, point, handle);
            return;
          }
        }
        if (hasSelection && _hitSelection(point)) {
          _beginSelectionMove(event.pointer, point);
          return;
        }
        _resetSelectionMove();
        _lassoSelecting = true;
        _pointerId = event.pointer;
        _lasso
          ..clear()
          ..add(point);
        _selectedIds.clear();
        _selectedTextIds.clear();
        notifyListeners();
      }
      return;
    }

    if (_textPlacement) {
      if (isMouse && event.buttons & kSecondaryMouseButton != 0) {
        _textPlacement = false;
        notifyListeners();
        return;
      }
      final canonical = transformer.screenToCanonical(point.x, point.y);
      if (canonical.x.isFinite && canonical.y.isFinite) {
        final existing = _hitTextAt(canonical);
        if (existing != null) {
          onTextEditRequest?.call(existing);
        } else {
          onTextRequest?.call(canonical);
        }
      }
      notifyListeners();
      return;
    }

    if (isPen) {
      _penDetected = true;
      _penActive = true;
      _lastPenAt = now;
      _cancelActive();
      _pan = null;
      _pinch = null;
      _panPointerId = null;
      _touchPoints.clear();
      _pointerId = event.pointer;
    } else if (isTouch) {
      if (_penActive) {
        if (now - _lastPenAt < 1500) return;
        _penActive = false;
      }
      if ((_penActive || now - _lastPenAt < _palmWindowMs) &&
          event.radiusMajor * 2 > _palmContactPx) {
        return;
      }
      _touchPoints[event.pointer] = point;
      if (_touchPoints.length >= 2) {
        _beginPinch();
        return;
      }
      if (forceTouchPan ||
          (!_fingerDrawEnabled &&
              (_penDetected || now - _lastPenAt < _palmWindowMs))) {
        _beginPan(point);
        return;
      }
      _pointerId = event.pointer;
    } else if (isMouse) {
      if (event.buttons & kSecondaryMouseButton != 0 ||
          event.buttons & kMiddleMouseButton != 0) {
        _beginMousePan(event.pointer, point);
        return;
      }
      if (event.buttons & kPrimaryMouseButton == 0) return;
      _pointerId = event.pointer;
    }

    if (_tool == ViewerTool.laser) {
      _startLaser(event.pointer, point);
      return;
    }
    if (_tool == ViewerTool.eraser) {
      _erasing = true;
      updateEraserHover(point);
      _eraseAt(point);
      return;
    }
    _startStroke(event, point, isPen: isPen, isTouch: isTouch);
  }

  void onPointerMove(PointerMoveEvent event) {
    final local = event.localPosition;
    final point = Pt(local.dx, local.dy);
    if (_resizingSelection && _pointerId == event.pointer) {
      final canonical = transformer.screenToCanonical(point.x, point.y);
      if (!canonical.x.isFinite || !canonical.y.isFinite) return;
      final projection =
          (canonical.x - _selectionScaleAnchor.x) * _selectionScaleAxis.x +
          (canonical.y - _selectionScaleAnchor.y) * _selectionScaleAxis.y;
      final factor = (projection / _selectionScaleStartProjection)
          .clamp(0.1, 10.0)
          .toDouble();
      if (factor != _selectionScale) {
        _selectionScale = factor;
        notifyListeners();
      }
      return;
    }
    if (_rotatingSelection && _pointerId == event.pointer) {
      final canonical = transformer.screenToCanonical(point.x, point.y);
      if (!canonical.x.isFinite || !canonical.y.isFinite) return;
      final angle = math.atan2(
        canonical.y - _selectionRotationCenter.y,
        canonical.x - _selectionRotationCenter.x,
      );
      final delta = normalizeRadians(angle - _selectionRotationStartAngle);
      if (delta != _selectionRotation) {
        _selectionRotation = delta;
        notifyListeners();
      }
      return;
    }
    if (_movingSelection && _pointerId == event.pointer) {
      final canonical = transformer.screenToCanonical(point.x, point.y);
      if (!canonical.x.isFinite || !canonical.y.isFinite) return;
      _selectionOffset = Pt(
        canonical.x - _moveStartCanonical.x,
        canonical.y - _moveStartCanonical.y,
      );
      notifyListeners();
      return;
    }
    if (_lassoSelecting && _pointerId == event.pointer) {
      _lasso.add(point);
      notifyListeners();
      return;
    }
    final isTouch = event.kind == PointerDeviceKind.touch;
    if (isTouch && _touchPoints.containsKey(event.pointer)) {
      _touchPoints[event.pointer] = point;
      if (_pinch != null) {
        _updatePinch();
        return;
      }
      if (_pan != null) {
        _updatePan(point);
        return;
      }
    }
    if (_panPointerId == event.pointer && _pan != null) {
      _updatePan(point);
      return;
    }
    if (_pointerId != event.pointer) return;
    if (_erasing) {
      updateEraserHover(point);
      _eraseAt(point);
      return;
    }
    if (_laserActive != null && _pointerId == event.pointer) {
      _extendLaser(point);
      return;
    }
    final active = _active;
    if (active == null) return;
    final canonical = transformer.screenToCanonical(point.x, point.y);
    final sample = _samplePoint(
      canonical: canonical,
      event: event,
      isPen:
          event.kind == PointerDeviceKind.stylus ||
          event.kind == PointerDeviceKind.invertedStylus,
      isTouch: isTouch,
    );
    if (sample == null) return;
    final last = active.points.isEmpty ? null : active.points.last;
    if (last != null) {
      // 0.25 CSS px dedupe in screen space. Canonical 0.05 pt was too dense
      // at high zoom and too sparse when zoomed out.
      final minDistance = 0.25 / transformer.scale;
      final dx = sample.x - last.x;
      final dy = sample.y - last.y;
      if (dx * dx + dy * dy < minDistance * minDistance) return;
    }
    active.addPoint(sample);
    if (active.points.length >= _maxActivePoints) {
      final reduced = <InkPoint>[];
      for (var index = 0; index < active.points.length; index += 2) {
        reduced.add(active.points[index]);
      }
      if (reduced.last != active.points.last) reduced.add(active.points.last);
      active.points
        ..clear()
        ..addAll(reduced);
      active.rebuildOutline();
      _predictor.clear();
      _strokeTimedSamples.clear();
    }
    _sendLive(active);
    _strokeTimedSamples.add(
      TimedInkSample(point: sample, micros: event.timeStamp.inMicroseconds),
    );
    _updatePrediction(active, sample, event.timeStamp.inMicroseconds);
    InkTelemetry.instance.addSample(
      eventMicros: event.timeStamp.inMicroseconds,
      x: sample.x,
      y: sample.y,
      pressure: sample.pressure,
      predicted: ink.prediction != null,
      leadPx: predictionLeadPx,
      confidence: _predictor.confidence,
    );
    ink.touchActive();
  }

  void onPointerUp(PointerUpEvent event) {
    final isPen =
        event.kind == PointerDeviceKind.stylus ||
        event.kind == PointerDeviceKind.invertedStylus;
    if (isPen) {
      _penActive = false;
      _lastPenAt = DateTime.now().millisecondsSinceEpoch;
    }
    if (_resizingSelection && _pointerId == event.pointer) {
      _touchPoints.remove(event.pointer);
      _finishSelectionResize();
      _pointerId = null;
      return;
    }
    if (_rotatingSelection && _pointerId == event.pointer) {
      _touchPoints.remove(event.pointer);
      _finishSelectionRotate();
      _pointerId = null;
      return;
    }
    if (_movingSelection && _pointerId == event.pointer) {
      _touchPoints.remove(event.pointer);
      _finishSelectionMove();
      _pointerId = null;
      return;
    }
    if (_lassoSelecting && _pointerId == event.pointer) {
      _touchPoints.remove(event.pointer);
      _finishLasso();
      _pointerId = null;
      return;
    }
    if (_panPointerId == event.pointer) {
      _panPointerId = null;
      _pan = null;
      _pointerId = null;
      return;
    }
    if (_touchPoints.remove(event.pointer) != null) {
      if (_pinch != null) {
        _pinch = null;
        if (_touchPoints.length == 1) {
          final remaining = _touchPoints.values.first;
          _beginPan(remaining);
        } else if (_touchPoints.isEmpty) {
          _pointerId = null;
        }
        return;
      }
      if (_pan != null && _touchPoints.isEmpty) {
        _pan = null;
        _pointerId = null;
        return;
      }
    }
    if (_pointerId != event.pointer) return;
    _pointerId = null;
    if (_erasing) {
      _erasing = false;
      if (event.kind != PointerDeviceKind.mouse) {
        _eraserHover = null;
      }
      notifyListeners();
      return;
    }
    if (_laserActive != null) {
      _finishLaser();
      notifyListeners();
      return;
    }
    _commitActive();
  }

  void onPointerCancel(PointerCancelEvent event) {
    _eraserHover = null;
    if (transformingSelection && _pointerId == event.pointer) {
      _resetSelectionMove();
      _pointerId = null;
    }
    if (_lassoSelecting) {
      _lassoSelecting = false;
      _lasso.clear();
      _pointerId = null;
    }
    if (_pointerId == event.pointer) {
      _pointerId = null;
      _clearPrediction();
      _predictor.clear();
      _active = null;
      ink.setActive(null);
    }
    _laserActive = null;
    _touchPoints.remove(event.pointer);
    if (_pinch != null && _touchPoints.length < 2) _pinch = null;
    if (_pan != null && _touchPoints.isEmpty) {
      _pan = null;
      _panPointerId = null;
    }
    _erasing = false;
    notifyListeners();
  }

  void onPointerSignal(PointerSignalEvent event) {
    if (_blockedByChrome(event.position)) return;
    if (event is! PointerScrollEvent) return;
    final local = event.localPosition;
    final factor = math.exp(-event.scrollDelta.dy * 0.0015);
    zoomAt(factor, Pt(local.dx, local.dy));
  }

  void _startLaser(int pointer, Pt screen) {
    final canonical = transformer.screenToCanonical(screen.x, screen.y);
    if (!canonical.x.isFinite || !canonical.y.isFinite) return;
    _pointerId = pointer;
    _laserActive = LaserTrail(
      points: <Pt>[Pt(canonical.x, canonical.y)],
      createdAt: DateTime.now().millisecondsSinceEpoch,
      color: brushes.colorFor(ViewerTool.laser),
      width: brushes.widthFor(ViewerTool.laser),
    );
    _laserTimer ??= Timer.periodic(
      const Duration(milliseconds: 24),
      (_) => _tickLaser(),
    );
    notifyListeners();
  }

  void _extendLaser(Pt screen) {
    final trail = _laserActive;
    if (trail == null) return;
    final canonical = transformer.screenToCanonical(screen.x, screen.y);
    if (!canonical.x.isFinite || !canonical.y.isFinite) return;
    final last = trail.points.last;
    final dx = canonical.x - last.x;
    final dy = canonical.y - last.y;
    if (dx * dx + dy * dy < 0.16) return;
    if (trail.points.length >= 4096) {
      trail.points.removeRange(0, 2048);
    }
    trail.points.add(Pt(canonical.x, canonical.y));
    notifyListeners();
  }

  void _finishLaser() {
    final trail = _laserActive;
    _laserActive = null;
    if (trail != null && trail.points.isNotEmpty) {
      _laserTrails.add(trail);
    }
    _tickLaser();
  }

  void _tickLaser() {
    if (_disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _laserTrails.removeWhere((trail) => trail.expiredAt(now));
    if (_laserActive == null && _laserTrails.isEmpty) {
      _laserTimer?.cancel();
      _laserTimer = null;
    }
    notifyListeners();
  }

  void _clearLaser() {
    _laserActive = null;
    _laserTrails.clear();
    _laserTimer?.cancel();
    _laserTimer = null;
  }

  void _finishLasso() {
    _lassoSelecting = false;
    if (_lasso.length < 3) {
      _lasso.clear();
      _selectedIds.clear();
      _selectedTextIds.clear();
      notifyListeners();
      return;
    }
    final path = ui.Path()
      ..addPolygon(<ui.Offset>[
        for (final point in _lasso) ui.Offset(point.x, point.y),
      ], true);
    final selected = <String>{};
    for (final stroke in ink.strokes) {
      for (var index = 0; index < stroke.points.length; index += 3) {
        final point = stroke.points[index];
        final screen = transformer.canonicalToScreen(point.x, point.y);
        if (path.contains(ui.Offset(screen.x, screen.y))) {
          selected.add(stroke.id);
          break;
        }
      }
    }
    final selectedTexts = <String>{};
    for (final text in ink.texts) {
      for (final corner in textCorners(text)) {
        final screen = transformer.canonicalToScreen(corner.x, corner.y);
        if (path.contains(ui.Offset(screen.x, screen.y))) {
          selectedTexts.add(text.id);
          break;
        }
      }
    }
    _selectedIds
      ..clear()
      ..addAll(selected);
    _selectedTextIds
      ..clear()
      ..addAll(selectedTexts);
    _lasso.clear();
    notifyListeners();
  }

  Pt _handleCorner(SelectionBox box, _SelectionHandle handle) {
    return switch (handle) {
      _SelectionHandle.bottomLeft => Pt(box.minX, box.minY),
      _SelectionHandle.bottomRight => Pt(box.maxX, box.minY),
      _SelectionHandle.topRight => Pt(box.maxX, box.maxY),
      _SelectionHandle.topLeft => Pt(box.minX, box.maxY),
      _SelectionHandle.rotate => box.center,
    };
  }

  Pt _oppositeCorner(SelectionBox box, _SelectionHandle handle) {
    return switch (handle) {
      _SelectionHandle.bottomLeft => Pt(box.maxX, box.maxY),
      _SelectionHandle.bottomRight => Pt(box.minX, box.maxY),
      _SelectionHandle.topRight => Pt(box.minX, box.minY),
      _SelectionHandle.topLeft => Pt(box.maxX, box.minY),
      _SelectionHandle.rotate => box.center,
    };
  }

  List<Pt> _selectionScreenCorners(SelectionBox box) => <Pt>[
    transformer.canonicalToScreen(box.minX, box.minY),
    transformer.canonicalToScreen(box.maxX, box.minY),
    transformer.canonicalToScreen(box.maxX, box.maxY),
    transformer.canonicalToScreen(box.minX, box.maxY),
  ];

  /// Screen position of the rotation handle: outward from the centre of the
  /// canonical top edge, so it follows page rotation and viewport scaling.
  Pt _rotationHandleScreen(SelectionBox box, List<Pt> corners) {
    final topMid = Pt(
      (corners[3].x + corners[2].x) / 2,
      (corners[3].y + corners[2].y) / 2,
    );
    final center = transformer.canonicalToScreen(box.center.x, box.center.y);
    final dx = topMid.x - center.x;
    final dy = topMid.y - center.y;
    final length = math.sqrt(dx * dx + dy * dy);
    if (length < 1e-6) return Pt(topMid.x, topMid.y - 28);
    return Pt(topMid.x + dx / length * 28, topMid.y + dy / length * 28);
  }

  double _screenDistance(Pt a, Pt b) {
    final dx = a.x - b.x;
    final dy = a.y - b.y;
    return math.sqrt(dx * dx + dy * dy);
  }

  _SelectionHandle? _selectionHandleAt(Pt screen) {
    final box = _computeSelectionBox();
    if (box == null) return null;
    final corners = _selectionScreenCorners(box);
    const hitRadius = 18.0;
    for (var index = 0; index < corners.length; index += 1) {
      if (_screenDistance(screen, corners[index]) <= hitRadius) {
        return _SelectionHandle.values[index];
      }
    }
    final rotate = _rotationHandleScreen(box, corners);
    if (_screenDistance(screen, rotate) <= hitRadius + 2) {
      return _SelectionHandle.rotate;
    }
    return null;
  }

  void _beginSelectionHandleDrag(
    int pointer,
    Pt screen,
    _SelectionHandle handle,
  ) {
    final box = _computeSelectionBox();
    if (box == null) return;
    final canonical = transformer.screenToCanonical(screen.x, screen.y);
    if (!canonical.x.isFinite || !canonical.y.isFinite) return;
    _resetSelectionMove();
    _lassoSelecting = false;
    _lasso.clear();
    _pointerId = pointer;
    if (handle == _SelectionHandle.rotate) {
      _rotatingSelection = true;
      _selectionRotationCenter = box.center;
      _selectionRotationStartAngle = math.atan2(
        canonical.y - _selectionRotationCenter.y,
        canonical.x - _selectionRotationCenter.x,
      );
      _selectionRotation = 0;
    } else {
      _resizingSelection = true;
      final grabbed = _handleCorner(box, handle);
      final anchor = _oppositeCorner(box, handle);
      final dx = grabbed.x - anchor.x;
      final dy = grabbed.y - anchor.y;
      final length = math.sqrt(dx * dx + dy * dy);
      _selectionScaleAnchor = anchor;
      _selectionScaleAxis = length < 1e-9
          ? const Pt(1, 0)
          : Pt(dx / length, dy / length);
      final projection =
          (canonical.x - anchor.x) * _selectionScaleAxis.x +
          (canonical.y - anchor.y) * _selectionScaleAxis.y;
      _selectionScaleStartProjection = math.max(1e-6, projection);
      _selectionScale = 1;
    }
    if (_selectedIds.isNotEmpty) {
      ink.setHiddenStrokeIds(Set<String>.of(_selectedIds));
    }
    if (_selectedTextIds.isNotEmpty) {
      ink.setHiddenTextIds(Set<String>.of(_selectedTextIds));
    }
    notifyListeners();
  }

  void _finishSelectionResize() {
    final factor = _selectionScale;
    final anchor = _selectionScaleAnchor;
    if ((factor - 1).abs() < 0.01) {
      _resetSelectionMove();
      notifyListeners();
      return;
    }
    _applySelectionTransform(
      buildStroke: (stroke, id) => scaleStroke(
        stroke: stroke,
        id: id,
        factor: factor,
        centerX: anchor.x,
        centerY: anchor.y,
      ),
      buildText: (text) =>
          scaleText(text, factor: factor, centerX: anchor.x, centerY: anchor.y),
    );
  }

  void _finishSelectionRotate() {
    final radians = _selectionRotation;
    final center = _selectionRotationCenter;
    if (radians.abs() < 0.01) {
      _resetSelectionMove();
      notifyListeners();
      return;
    }
    _applySelectionTransform(
      buildStroke: (stroke, id) => rotateStroke(
        stroke: stroke,
        id: id,
        radians: radians,
        centerX: center.x,
        centerY: center.y,
      ),
      buildText: (text) => rotateText(
        text,
        radians: radians,
        centerX: center.x,
        centerY: center.y,
      ),
    );
  }

  /// True when [screen] is close enough to a selected object to start a drag.
  bool _hitSelection(Pt screen) {
    final canonical = transformer.screenToCanonical(screen.x, screen.y);
    if (!canonical.x.isFinite || !canonical.y.isFinite) return false;
    final tolerance = 10.0 / transformer.scale;
    for (final stroke in ink.strokes) {
      if (!_selectedIds.contains(stroke.id)) continue;
      final radius = tolerance + stroke.width / 2;
      final radiusSquared = radius * radius;
      for (final point in stroke.points) {
        final dx = point.x - canonical.x;
        final dy = point.y - canonical.y;
        if (dx * dx + dy * dy <= radiusSquared) return true;
      }
    }
    for (final text in ink.texts) {
      if (!_selectedTextIds.contains(text.id)) continue;
      if (textContains(text, canonical, padding: tolerance)) return true;
    }
    return false;
  }

  void _beginSelectionMove(int pointer, Pt screen) {
    final canonical = transformer.screenToCanonical(screen.x, screen.y);
    if (!canonical.x.isFinite || !canonical.y.isFinite) return;
    _movingStrokes = <Stroke>[
      for (final stroke in ink.strokes)
        if (_selectedIds.contains(stroke.id)) stroke,
    ];
    _movingTexts = <TextAnnotation>[
      for (final text in ink.texts)
        if (_selectedTextIds.contains(text.id)) text,
    ];
    if (_movingStrokes.isEmpty && _movingTexts.isEmpty) return;
    _lassoSelecting = false;
    _lasso.clear();
    _movingSelection = true;
    _pointerId = pointer;
    _moveStartCanonical = canonical;
    _selectionOffset = const Pt(0, 0);
    if (_selectedIds.isNotEmpty) {
      ink.setHiddenStrokeIds(Set<String>.of(_selectedIds));
    }
    if (_selectedTextIds.isNotEmpty) {
      ink.setHiddenTextIds(Set<String>.of(_selectedTextIds));
    }
    notifyListeners();
  }

  void _finishSelectionMove() {
    final originals = _movingStrokes;
    final textOriginals = _movingTexts;
    final offset = _selectionOffset;
    final store = _store;
    final moved = <Stroke>[
      for (final stroke in originals)
        translateStroke(
          stroke: stroke,
          id: const Uuid().v7(),
          dx: offset.x,
          dy: offset.y,
        ),
    ];
    final movedTexts = <TextAnnotation>[
      for (final text in textOriginals)
        translateText(text, dx: offset.x, dy: offset.y),
    ];
    final originalsHidden = ink.hiddenIds.isNotEmpty;
    final textsHidden = ink.hiddenTextIds.isNotEmpty;
    _movingSelection = false;
    _selectionOffset = const Pt(0, 0);
    _movingStrokes = const <Stroke>[];
    _movingTexts = const <TextAnnotation>[];
    final tooSmall = offset.x.abs() < 0.01 && offset.y.abs() < 0.01;
    if (originals.isEmpty && textOriginals.isEmpty ||
        tooSmall ||
        store == null) {
      if (originalsHidden) ink.setHiddenStrokeIds(const <String>{});
      if (textsHidden) ink.setHiddenTextIds(const <String>{});
      notifyListeners();
      return;
    }
    try {
      final originalIds = <String>[for (final stroke in originals) stroke.id];
      if (originalIds.isNotEmpty) {
        final update = store.deleteIds(ids: originalIds);
        _sync?.sendLocalUpdate(update);
      }
      for (final stroke in moved) {
        final insert = store.insertStroke(
          stroke: StrokeView(
            id: stroke.id,
            page: stroke.page,
            tool: stroke.tool.code,
            color: stroke.color,
            width: stroke.width,
            points: encodePoints(stroke.points),
            bbox: Float32List.fromList(stroke.bbox),
            created: stroke.created,
            author: stroke.author,
          ),
        );
        _sync?.sendLocalUpdate(insert);
      }
      for (final text in movedTexts) {
        final insert = store.insertText(text: _textView(text));
        _sync?.sendLocalUpdate(insert);
      }
      _undoStack.add(
        UndoEntry(
          added: <String>[for (final stroke in moved) stroke.id],
          deleted: originalIds,
          texts: textOriginals,
        ),
      );
      ink.setHiddenStrokeIds(const <String>{});
      ink.setHiddenTextIds(const <String>{});
      if (originalIds.isNotEmpty) ink.removeIds(originalIds.toSet());
      for (final stroke in moved) {
        ink.addStroke(stroke);
      }
      for (final text in movedTexts) {
        ink.replaceText(text);
      }
      _selectedIds
        ..clear()
        ..addAll(moved.map((stroke) => stroke.id));
      _schedulePersist();
    } catch (error) {
      _error = '移动选中对象失败：$error';
      if (originalsHidden) ink.setHiddenStrokeIds(const <String>{});
      if (textsHidden) ink.setHiddenTextIds(const <String>{});
    }
    notifyListeners();
  }

  void _beginPan(Pt point) {
    _pinch = null;
    _pan = _PanGesture(
      Viewport(
        scale: transformer.scale,
        panX: transformer.pan.x,
        panY: transformer.pan.y,
      ),
      point,
    );
    _pointerId = null;
  }

  void _beginMousePan(int pointer, Pt point) {
    _pinch = null;
    _pan = _PanGesture(
      Viewport(
        scale: transformer.scale,
        panX: transformer.pan.x,
        panY: transformer.pan.y,
      ),
      point,
    );
    _touchPoints.clear();
    _pointerId = pointer;
    _panPointerId = pointer;
  }

  void _updatePan(Pt point) {
    final pan = _pan;
    if (pan == null) return;
    final viewport = pinchToViewport(
      transformer.page,
      pan.startViewport,
      pan.startPoint,
      point,
      1,
    );
    _setViewport(viewport);
  }

  void _beginPinch() {
    if (_touchPoints.length < 2) return;
    final points = _touchPoints.values.toList(growable: false);
    final mid = midpoint(points[0], points[1]);
    _pan = null;
    _pinch = _PinchGesture(
      Viewport(
        scale: transformer.scale,
        panX: transformer.pan.x,
        panY: transformer.pan.y,
      ),
      mid,
      math.max(1, distance(points[0], points[1])),
      Map<int, Pt>.of(_touchPoints),
    );
    _pointerId = null;
  }

  void _updatePinch() {
    final pinch = _pinch;
    if (pinch == null || _touchPoints.length < 2) return;
    final ids = _touchPoints.keys.toList();
    final first = _touchPoints[ids[0]];
    final second = _touchPoints[ids[1]];
    if (first == null || second == null) return;
    final currentMid = midpoint(first, second);
    final ratio = math.max(1, distance(first, second)) / pinch.startDistance;
    _setViewport(
      pinchToViewport(
        transformer.page,
        pinch.startViewport,
        pinch.startMid,
        currentMid,
        ratio,
      ),
    );
  }

  void _startStroke(
    PointerDownEvent event,
    Pt screen, {
    required bool isPen,
    required bool isTouch,
  }) {
    final canonical = transformer.screenToCanonical(screen.x, screen.y);
    final tool = switch (_tool) {
      ViewerTool.pen || ViewerTool.shape => Tool.pen,
      ViewerTool.highlighter => Tool.highlighter,
      ViewerTool.marker => Tool.marker,
      ViewerTool.eraser => Tool.pen,
      ViewerTool.lasso => Tool.pen,
      ViewerTool.laser => Tool.pen,
    };
    final active = ActiveInk(
      id: const Uuid().v7(),
      tool: tool,
      color: brushes.colorFor(_tool),
      width: brushes.widthFor(_tool),
      startedAt: DateTime.now().millisecondsSinceEpoch,
      smartShape: _tool == ViewerTool.shape,
    );
    _strokeStartMicros = event.timeStamp.inMicroseconds;
    _pressureShaper.beginStroke();
    _predictor.clear();
    _predictionHorizonMs = _frameDurationMs();
    _strokeTimedSamples.clear();
    _ensurePredictionTuner();
    _clearPrediction();
    final sample = _samplePoint(
      canonical: canonical,
      event: event,
      isPen: isPen,
      isTouch: isTouch,
    );
    if (sample == null) return;
    active.addPoint(sample);
    _predictor.add(sample, event.timeStamp.inMicroseconds);
    _strokeTimedSamples.add(
      TimedInkSample(point: sample, micros: event.timeStamp.inMicroseconds),
    );
    _active = active;
    ink.setActive(active);
    _lastPredictionSampleAtMs = DateTime.now().millisecondsSinceEpoch;
    _selfLive[_wireId(active.id)] = DateTime.now().millisecondsSinceEpoch;
    InkTelemetry.instance.startStroke(
      tool: tool.name,
      width: active.width,
      page: _pageIndex,
      scale: transformer.scale,
      devicePixelRatio: _devicePixelRatio,
      frameBudgetMs: _frameBudgetMs,
    );
    _sendLive(active);
    notifyListeners();
  }

  void _ensurePredictionTuner() {
    if (_predictionTuner != null) return;
    // Tuning is a multiplier on the current frame budget, so the profile is
    // keyed by device class (platform + DPR), not by a window-dependent frame
    // time. Resizing a desktop window must not orphan the learned profile.
    final fingerprint =
        '${defaultTargetPlatform.name}-'
        '${_devicePixelRatio.toStringAsFixed(2)}';
    final tuner = PredictionTuner(fingerprint: fingerprint);
    _predictionTuner = tuner;
    unawaited(
      tuner.load().then((_) {
        if (!_disposed) notifyListeners();
      }),
    );
  }

  /// Learned lead multiplier; stays in 0.75–1.25 and is applied to both the
  /// horizon and the lead cap, on top of the user's prediction gain.
  double get predictionTuningLead => _predictionTuner?.leadScale ?? 1.0;

  int get predictionTuningUpdates => _predictionTuner?.acceptedUpdates ?? 0;

  Future<void> resetPredictionTuning() async {
    _ensurePredictionTuner();
    await _predictionTuner!.reset();
    _clearPrediction();
    if (!_disposed) notifyListeners();
  }

  double get _tunedLeadScale => _predictionTuner?.leadScale ?? 1.0;

  InkPoint? _samplePoint({
    required Pt canonical,
    required PointerEvent event,
    required bool isPen,
    required bool isTouch,
  }) {
    if (!canonical.x.isFinite || !canonical.y.isFinite) return null;
    var pressure = 1.0;
    if (isPen) {
      final raw = event.pressure > 0 ? event.pressure : 0.35;
      pressure = _pressureShaper.filter(raw, event.timeStamp.inMicroseconds);
    } else if (isTouch) {
      pressure = event.pressure > 0 ? event.pressure : 0.5;
    }
    pressure = _shapePressure(pressure);
    final elapsed =
        ((event.timeStamp.inMicroseconds - _strokeStartMicros) / 1000)
            .round()
            .clamp(0, 65535);
    return InkPoint(
      x: quantize(canonical.x),
      y: quantize(canonical.y),
      pressure: pressure.clamp(0.0, 1.0).toDouble(),
      t: elapsed,
    );
  }

  /// One display frame, clamped to the safe prediction window. A 60 Hz panel
  /// gets at most 14 ms; a 120/144 Hz panel gets its actual frame interval.
  double _frameDurationMs() {
    try {
      final views = SchedulerBinding.instance.platformDispatcher.views;
      if (views.isNotEmpty) {
        final rate = views.first.display.refreshRate;
        if (rate.isFinite && rate > 1) {
          return (1000.0 / rate).clamp(6.0, 14.0).toDouble();
        }
      }
    } catch (_) {
      // Headless tests and some embedders have no display metadata.
    }
    return 8.0;
  }

  void _updatePrediction(ActiveInk active, InkPoint sample, int micros) {
    if (!_predictionEnabled) {
      ink.setPrediction(null);
      return;
    }
    _lastPredictionSampleAtMs = DateTime.now().millisecondsSinceEpoch;
    _predictor.add(sample, micros);
    final tail = _predictor.predict(
      scale: transformer.scale,
      horizonMs: _predictionHorizonMs * _tunedLeadScale,
      maxLeadPx:
          InkPredictor.defaultMaxLeadPx *
          _predictionGain *
          _predictionQuality *
          _tunedLeadScale,
    );
    if (tail == null) {
      ink.setPrediction(null);
      return;
    }
    ink.setPrediction(
      PredictedInk(
        points: tail,
        tool: active.tool,
        color: active.color,
        width: active.width,
        debug: _predictionDebug,
        confidence: _predictor.confidence,
      ),
    );
  }

  bool get needsPredictionFrames =>
      _predictionEnabled && _active != null && !_disposed;

  /// Called by the viewer's vsync ticker, at most once per display frame.
  void onPredictionFrame() {
    if (!needsPredictionFrames) return;
    final active = _active;
    if (active == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final ageMs = now - _lastPredictionSampleAtMs;
    if (ageMs > 48) {
      _predictor.clear();
      ink.clearPrediction();
      return;
    }
    if (_predictionQuality < 0.35) {
      ink.clearPrediction();
      return;
    }
    final tail = _predictor.predict(
      scale: transformer.scale,
      horizonMs: _predictionHorizonMs * _tunedLeadScale + ageMs.clamp(0, 28),
      maxLeadPx:
          InkPredictor.defaultMaxLeadPx *
          _predictionGain *
          _predictionQuality *
          _tunedLeadScale,
      learn: false,
    );
    if (tail == null) {
      ink.setPrediction(null);
      ink.touchActive();
      return;
    }
    ink.setPrediction(
      PredictedInk(
        points: tail,
        tool: active.tool,
        color: active.color,
        width: active.width,
        debug: _predictionDebug,
        confidence: _predictor.confidence,
      ),
    );
    ink.touchActive();
  }

  void _onFrameTimings(List<FrameTiming> timings) {
    if (_disposed || timings.isEmpty) return;
    var total = 0.0;
    for (final timing in timings) {
      final build = timing.buildDuration.inMicroseconds / 1000.0;
      final raster = timing.rasterDuration.inMicroseconds / 1000.0;
      total += build + (raster > 0.05 ? raster : 0);
    }
    final average = total / timings.length;
    _frameCostMs = _frameCostMs <= 0
        ? average
        : _frameCostMs * 0.8 + average * 0.2;
    final ratio = _frameCostMs / math.max(1.0, _frameBudgetMs);
    if (ratio >= 1.0) {
      _predictionQuality = 0.25;
    } else if (ratio > 0.8) {
      final t = (ratio - 0.8) / 0.2;
      _predictionQuality = (1.0 - 0.5 * t).clamp(0.5, 1.0);
    } else {
      _predictionQuality = 1.0;
    }
  }

  void _clearPrediction() {
    ink.clearPrediction();
  }

  void _sendLive(ActiveInk active) {
    final sync = _sync;
    if (sync == null || _liveSendScheduled) return;
    _liveSendScheduled = true;
    // Do not serialize/downsample live ink inside the pointer event. Paint the
    // local stroke first; the remote preview is allowed to trail by one frame.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _liveSendScheduled = false;
      if (_disposed) return;
      final current = _active;
      if (current == null) return;
      sync.sendLiveStroke(
        strokeIdHex: current.id,
        page: _pageIndex,
        tool: current.tool,
        width: current.width,
        color: current.color,
        points: current.points,
        isFinal: false,
      );
    });
  }

  /// Forward native-overlay live points to remote peers without touching the
  /// local ink model (the overlay already draws them).
  void updateNativeLiveStroke(String strokeId, List<InkPoint> points) {
    if (readOnly || points.isEmpty) return;
    final curved = <InkPoint>[
      for (final point in points)
        point.copyWith(pressure: _shapePressure(point.pressure)),
    ];
    final tool = switch (_tool) {
      ViewerTool.pen || ViewerTool.shape => Tool.pen,
      ViewerTool.highlighter => Tool.highlighter,
      ViewerTool.marker => Tool.marker,
      ViewerTool.eraser => Tool.pen,
      ViewerTool.lasso => Tool.pen,
      ViewerTool.laser => Tool.pen,
    };
    _sync?.sendLiveStroke(
      strokeIdHex: strokeId,
      page: _pageIndex,
      tool: tool,
      width: brushes.widthFor(_tool),
      color: brushes.colorFor(_tool),
      points: curved,
      isFinal: false,
    );
  }

  /// Commit a stroke drawn by the native overlay. Points are already canonical.
  void commitNativeStroke(List<InkPoint> points, [String? strokeId]) {
    if (readOnly || points.isEmpty) return;
    // A stale Flutter pointer stroke must not swallow the native commit (for
    // example if a synthesized mouse pointer also reached Flutter). The
    // native overlay owns pointer input inside the canvas, so discard it.
    if (_active != null) {
      _active = null;
      ink.setActive(null);
      _pressureShaper.beginStroke();
      _predictor.clear();
      _strokeTimedSamples.clear();
      _clearPrediction();
    }
    final tool = switch (_tool) {
      ViewerTool.pen || ViewerTool.shape => Tool.pen,
      ViewerTool.highlighter => Tool.highlighter,
      ViewerTool.marker => Tool.marker,
      ViewerTool.eraser => Tool.pen,
      ViewerTool.lasso => Tool.pen,
      ViewerTool.laser => Tool.pen,
    };
    final now = DateTime.now().millisecondsSinceEpoch;
    final active = ActiveInk(
      id: (strokeId != null && strokeId.isNotEmpty)
          ? strokeId
          : const Uuid().v7(),
      tool: tool,
      color: brushes.colorFor(_tool),
      width: brushes.widthFor(_tool),
      startedAt: now,
      smartShape: _tool == ViewerTool.shape,
    );
    for (final point in points) {
      active.addPoint(point.copyWith(pressure: _shapePressure(point.pressure)));
    }
    _pressureShaper.beginStroke();
    _predictor.clear();
    _strokeTimedSamples.clear();
    _clearPrediction();
    _active = active;
    ink.setActive(active);
    _commitActive();
  }

  void _commitActive() {
    final active = _active;
    final timed = List<TimedInkSample>.of(_strokeTimedSamples);
    _strokeTimedSamples.clear();
    final tuner = _predictionTuner;
    if (tuner != null && timed.length >= 6) {
      unawaited(
        tuner.observe(
          timed,
          scale: transformer.scale,
          frameBudgetMs: _frameBudgetMs,
        ),
      );
    }
    InkTelemetry.instance.endStroke();
    _clearPrediction();
    _predictor.clear();
    _active = null;
    ink.setActive(null);
    if (active == null || active.points.isEmpty) return;
    var points = active.points;
    if (active.smartShape && points.length >= 3) {
      // A shape drawn while zoomed in is physically small in canonical space;
      // lowering the minimum keeps it recognizable without weakening the
      // default threshold at normal zoom.
      final minDiagonal = (10.0 / transformer.scale)
          .clamp(1.0, 10.0)
          .toDouble();
      final recognized = recognizeShape(
        points,
        options: ShapeRecognitionOptions(minDiagonal: minDiagonal),
      );
      if (recognized != null) points = recognized.points;
    }
    final stroke = Stroke(
      id: active.id,
      page: _pageIndex,
      tool: active.tool,
      color: active.color,
      width: active.width,
      points: points,
      bbox: bboxOf(points, active.width),
      created: DateTime.now().millisecondsSinceEpoch,
      author: author,
    );
    final store = _store;
    if (store == null) return;
    try {
      final update = store.insertStroke(
        stroke: StrokeView(
          id: stroke.id,
          page: stroke.page,
          tool: stroke.tool.code,
          color: stroke.color,
          width: stroke.width,
          points: encodePoints(stroke.points),
          bbox: Float32List.fromList(stroke.bbox),
          created: stroke.created,
          author: stroke.author,
        ),
      );
      _sync?.sendLocalUpdate(update);
      ink.addStroke(stroke);
      _undoStack.add(UndoEntry(added: <String>[stroke.id]));
      _sync?.sendLiveStroke(
        strokeIdHex: active.id,
        page: _pageIndex,
        tool: active.tool,
        width: active.width,
        color: active.color,
        points: points,
        isFinal: true,
      );
      _schedulePersist();
    } catch (error) {
      _saveState = InkSaveState.error;
      _error = '保存笔迹失败：$error';
    }
    notifyListeners();
  }

  void _eraseAt(Pt screen) {
    final store = _store;
    if (store == null) return;
    final point = transformer.screenToCanonical(screen.x, screen.y);
    final radius = brushes.eraserRadius / transformer.scale;
    final removed = <String>[];
    final fragments = <Stroke>[];
    for (final stroke in ink.strokes) {
      if (point.x < stroke.bbox[0] - radius ||
          point.x > stroke.bbox[2] + radius ||
          point.y < stroke.bbox[1] - radius ||
          point.y > stroke.bbox[3] + radius) {
        continue;
      }
      final runs = survivingRuns(
        stroke.points,
        eraserX: point.x,
        eraserY: point.y,
        radius: radius,
        strokeWidth: stroke.width,
      );
      if (runs.length == 1 && runs.single.length == stroke.points.length) {
        continue;
      }
      removed.add(stroke.id);
      for (final run in runs) {
        fragments.add(
          Stroke(
            id: const Uuid().v7(),
            page: stroke.page,
            tool: stroke.tool,
            color: stroke.color,
            width: stroke.width,
            points: run,
            bbox: bboxOf(run, stroke.width),
            created: stroke.created,
            author: stroke.author,
          ),
        );
      }
    }
    for (final text in ink.texts) {
      final height =
          text.fontSize * 1.35 * math.max(1, text.text.split('\n').length);
      if (point.x >= text.x - radius &&
          point.x <= text.x + text.width + radius &&
          point.y >= text.y - height - radius &&
          point.y <= text.y + radius) {
        removed.add(text.id);
      }
    }
    if (removed.isEmpty) return;
    try {
      final update = store.deleteIds(ids: removed);
      _sync?.sendLocalUpdate(update);
      for (final fragment in fragments) {
        final insert = store.insertStroke(
          stroke: StrokeView(
            id: fragment.id,
            page: fragment.page,
            tool: fragment.tool.code,
            color: fragment.color,
            width: fragment.width,
            points: encodePoints(fragment.points),
            bbox: Float32List.fromList(fragment.bbox),
            created: fragment.created,
            author: fragment.author,
          ),
        );
        _sync?.sendLocalUpdate(insert);
      }
      _undoStack.add(
        UndoEntry(
          added: fragments.map((stroke) => stroke.id).toList(growable: false),
          deleted: removed,
        ),
      );
      ink.removeIds(removed.toSet());
      for (final fragment in fragments) {
        ink.addStroke(fragment);
      }
      _schedulePersist();
    } catch (error) {
      _error = '擦除失败：$error';
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Remote / persistence / manifest
  // ---------------------------------------------------------------------------

  Future<void> _refreshSnapshot() async {
    final store = _store;
    if (store == null || _disposed) return;
    final snapshot = store.snapshotPage(page: _pageIndex);
    ink.replaceSnapshot(
      snapshot.strokes.map(_strokeFromView).toList(growable: false),
      snapshot.texts.map(_textFromView).toList(growable: false),
    );
  }

  Stroke _strokeFromView(StrokeView view) => Stroke(
    id: view.id,
    page: view.page,
    tool: toolFromCode(view.tool),
    color: view.color,
    width: view.width,
    points: decodePoints(view.points),
    bbox: view.bbox.toList(growable: false),
    created: view.created.toInt(),
    author: view.author,
  );

  TextAnnotation _textFromView(TextView view) => TextAnnotation(
    id: view.id,
    page: view.page,
    x: view.x,
    y: view.y,
    width: view.width,
    fontSize: view.fontSize,
    color: view.color,
    text: view.text,
    created: view.created.toInt(),
    author: view.author,
    rotation: view.rotation,
  );

  TextView _textView(TextAnnotation text) => TextView(
    id: text.id,
    page: text.page,
    x: text.x,
    y: text.y,
    width: text.width,
    fontSize: text.fontSize,
    color: text.color,
    text: text.text,
    created: text.created,
    author: text.author,
    rotation: text.rotation,
  );

  void _onRemoteLive(InkLivePayload live) {
    if (live.page != _pageIndex) return;
    final wireId = _hex(live.strokeId);
    if (_selfLive.containsKey(wireId)) return;
    if (live.cancelled || live.isFinal) {
      _liveTimers.remove(wireId)?.cancel();
      final timer = Timer(Duration(milliseconds: live.isFinal ? 250 : 0), () {
        ink.removeRemoteLive(wireId);
        _liveTimers.remove(wireId);
      });
      _liveTimers[wireId] = timer;
      if (live.cancelled) {
        ink.removeRemoteLive(wireId);
        return;
      }
    }
    ink.putRemoteLive(
      Stroke(
        id: wireId,
        page: live.page,
        tool: toolFromCode(live.tool),
        color: live.color,
        width: live.width,
        points: live.points,
        bbox: bboxOf(live.points, live.width),
        created: DateTime.now().millisecondsSinceEpoch,
        author: 'peer',
      ),
    );
    if (!live.isFinal && !live.cancelled) {
      _liveExpiryTimer?.cancel();
      _liveExpiryTimer = Timer(const Duration(milliseconds: 2500), () {
        ink.removeRemoteLive(wireId);
      });
    }
  }

  void _onDocEvent(DocEventPayload event) {
    if (event.kind == DocEventKind.UPDATE_AVAILABLE) {
      onUpdateAvailable?.call();
      return;
    }
    if (event.kind == DocEventKind.BAKE_COMPLETED) {
      _saveState = InkSaveState.saved;
      notifyListeners();
      return;
    }
    if (event.kind == DocEventKind.GEOMETRY_CHANGED ||
        event.kind == DocEventKind.EXTERNAL_MODIFIED ||
        event.kind == DocEventKind.FILE_REACQUIRED) {
      unawaited(_refreshManifest());
    }
  }

  Future<void> _refreshManifest() async {
    try {
      final next = await api.manifest(docId);
      if (_disposed) return;
      final previousBox = _pageBoxFor(_manifest, _pageIndex);
      _manifest = next;
      _pageIndex = _pageIndex.clamp(1, math.max(1, next.pageCount));
      final nextBox = _pageBoxFor(next, _pageIndex);
      final geometryChanged = !_samePageBox(previousBox, nextBox);
      if (geometryChanged) {
        transformer = CoordTransformer(nextBox);
      }
      // Tile keys already include epoch/contentTag. Clearing here would blank
      // the page until every tile is refetched, which looks like a flash during
      // an external save; let the cache trim itself instead.
      await _refreshSnapshot();
      if (geometryChanged) fitPage();
      viewportRevision.value += 1;
      notifyListeners();
    } catch (error) {
      _error = '刷新 PDF 失败：$error';
      notifyListeners();
    }
  }

  static bool _samePageBox(PageBox a, PageBox b) {
    return a.index == b.index &&
        a.rotation == b.rotation &&
        listEquals(a.crop, b.crop);
  }

  void _markSaving() {
    if (_saveState == InkSaveState.saving) return;
    _saveState = InkSaveState.saving;
    notifyListeners();
  }

  void _schedulePersist() {
    _markSaving();
    final store = _store;
    if (store == null) return;
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 400), () {
      final bytes = store.fullState();
      unawaited(localState.save(docId, bytes));
    });
  }

  void clearError() {
    _error = null;
    notifyListeners();
  }

  void _cancelActive() {
    InkTelemetry.instance.endStroke();
    _strokeTimedSamples.clear();
    final active = _active;
    if (active != null) {
      _sync?.sendLiveStroke(
        strokeIdHex: active.id,
        page: _pageIndex,
        tool: active.tool,
        width: active.width,
        color: active.color,
        points: active.points,
        isFinal: true,
        cancelled: true,
      );
    }
    _active = null;
    _erasing = false;
    ink.setActive(null);
  }

  String _wireId(String uuid) => uuid.replaceAll('-', '').toLowerCase();

  String _hex(Uint8List bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  /// 1-based PDF page, clamped to the manifest. A control request is exact at
  /// page granularity; it never uses a scroll offset or an approximate page.
  static int _clampPage(DocManifest manifest, int page) {
    final count = manifest.pageCount;
    if (count < 1) return 1;
    return page.clamp(1, count);
  }

  static PageBox _pageBoxFor(DocManifest manifest, int pageIndex) {
    final pages = manifest.pages;
    if (pages.isEmpty) {
      return PageBox(
        index: pageIndex,
        crop: const <double>[0, 0, 1, 1],
        rotation: Rotation.r0,
      );
    }
    final page = pages.firstWhere(
      (candidate) => candidate.index == pageIndex,
      orElse: () => pages.first,
    );
    return PageBox(
      index: page.index,
      crop: page.cropbox,
      rotation: Rotation.fromDegrees(page.rotation),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _endEditSession();
    SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
    _predictor.clear();
    _persistTimer?.cancel();
    final store = _store;
    if (store != null) {
      unawaited(localState.save(docId, store.fullState()));
    }
    _liveExpiryTimer?.cancel();
    _laserTimer?.cancel();
    for (final timer in _liveTimers.values) {
      timer.cancel();
    }
    _tileSource?.revision.removeListener(_onTilesChanged);
    unawaited(_sync?.dispose());
    _tileSource?.dispose();
    viewportRevision.dispose();
    ink.dispose();
    super.dispose();
  }
}
