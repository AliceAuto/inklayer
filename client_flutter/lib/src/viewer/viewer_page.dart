/// Document viewer: PDF page, ink tools, page/zoom chrome and sync status.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../core/geometry/coord_transformer.dart';
import '../core/geometry/shape_assets.dart';
import '../core/model/ink.dart';
import '../models/doc.dart';
import '../platform/config_store.dart';
import '../platform/device_identity.dart';
import '../platform/ink_telemetry.dart';
import '../platform/native_ink_overlay.dart';
import '../platform/page_export.dart';
import '../platform/prediction_settings.dart';
import '../platform/updates.dart';
import '../sync/sync_controller.dart';
import 'canvas_view.dart';
import 'pressure_controls.dart';
import 'viewer_controller.dart';

class ViewerPage extends StatefulWidget {
  const ViewerPage({
    super.key,
    required this.api,
    required this.config,
    required this.docId,
    this.onClose,
    this.onUpdateAvailable,
    this.forceTouchPan = false,
    this.initialPage,
    this.openRequestId,
    this.readOnly = false,
  });

  final ApiClient api;
  final Config config;
  final String docId;
  final VoidCallback? onClose;
  final VoidCallback? onUpdateAvailable;
  final bool forceTouchPan;

  /// Optional 1-based page supplied by a control/deep-link request.
  final int? initialPage;

  /// Changes when a new control request targets the already-open document.
  final String? openRequestId;

  /// Opened via an `intent=view` link; no edit tools or session.
  final bool readOnly;

  @override
  State<ViewerPage> createState() => _ViewerPageState();
}

class _ViewerPageState extends State<ViewerPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  ViewerController? _controller;
  DocManifest? _manifest;
  String? _error;
  bool _loading = true;
  bool _exporting = false;
  int? _uiPage;
  int? _uiPageCount;
  int? _uiZoomPercent;
  ViewerTool? _uiTool;
  bool? _uiHasSelection;
  bool? _uiCanUndo;
  bool? _uiTextPlacement;
  bool? _uiPredictionEnabled;
  String? _uiError;
  InkSaveState? _uiSaveState;
  SyncStatus? _uiStatus;
  String _author = 'device';
  final TextEditingController _pageInput = TextEditingController();
  final FocusNode _pageFocus = FocusNode();
  final FocusNode _viewerFocus = FocusNode();
  final GlobalKey _toolDockKey = GlobalKey();
  final GlobalKey _syncBannerKey = GlobalKey();
  final GlobalKey _textHintKey = GlobalKey();
  final GlobalKey _canvasHostKey = GlobalKey();
  NativeInkOverlay? _nativeInkOverlay;
  String? _lastNativeOverlayKey;
  bool _nativeOverlaySyncScheduled = false;
  bool _fingerDraw = false;
  late final Ticker _frameTicker;

  @override
  void initState() {
    super.initState();
    _frameTicker = createTicker((_) => _controller?.onPredictionFrame());
    _load();
  }

  @override
  void didUpdateWidget(covariant ViewerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.openRequestId != oldWidget.openRequestId &&
        widget.openRequestId != null &&
        widget.initialPage != null) {
      _controller?.setControlRequestId(widget.openRequestId);
      _controller?.goToPage(widget.initialPage!);
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final manifest = await widget.api.manifest(widget.docId);
      _author = await ensureDeviceName();
      final fingerDraw = await PredictionSettings.loadFingerDraw();
      final controller = await ViewerController.open(
        api: widget.api,
        manifest: manifest,
        docId: widget.docId,
        author: _author,
        serverUrl: widget.config.serverUrl,
        token: widget.config.token,
        deviceKind: wireDeviceKind(),
        onUpdateAvailable: widget.onUpdateAvailable,
        onTextRequest: _requestTextPlacement,
        onTextEditRequest: _requestTextEdit,
        forceTouchPan: widget.forceTouchPan && !fingerDraw,
        initialPage: widget.initialPage ?? 1,
        controlRequestId: widget.openRequestId,
        readOnly: widget.readOnly,
      );
      controller.setPredictionGain(await PredictionSettings.loadGain());
      controller.setPressureCurve(await PredictionSettings.loadPressureCurve());
      controller.setPressureGain(await PredictionSettings.loadPressureGain());
      controller.setFingerDrawEnabled(fingerDraw);
      controller.setNativeInkEnabled(
        await PredictionSettings.loadNativeInkEnabled(),
      );
      controller.setPointerGuard(_isPointerOverChrome);
      unawaited(
        InkTelemetry.instance.configure(
          await PredictionSettings.loadTelemetryEnabled(),
        ),
      );
      if (!mounted) {
        controller.dispose();
        return;
      }
      controller.addListener(_onControllerChanged);
      _nativeInkOverlay?.dispose();
      _nativeInkOverlay = NativeInkOverlay(
        onCommit: controller.commitNativeStroke,
        onLive: controller.updateNativeLiveStroke,
      );
      _lastNativeOverlayKey = null;
      setState(() {
        _manifest = manifest;
        _controller = controller;
        _fingerDraw = fingerDraw;
        _loading = false;
      });
      _syncPredictionTicker();
      _scheduleNativeOverlaySync();
      final requestedPage = widget.initialPage;
      if (requestedPage != null) controller.goToPage(requestedPage);
      _syncPageInput();
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _viewerFocus.requestFocus(),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  void _onControllerChanged() {
    final controller = _controller;
    if (!mounted || controller == null) return;
    _syncPageInput();
    _syncPredictionTicker();
    _scheduleNativeOverlaySync();
    final zoomPercent = (controller.zoom * 100).round();
    final changed =
        controller.predictionDebug ||
        _uiPage != controller.pageIndex ||
        _uiPageCount != controller.pageCount ||
        _uiZoomPercent != zoomPercent ||
        _uiTool != controller.tool ||
        _uiHasSelection != controller.hasSelection ||
        _uiCanUndo != controller.canUndo ||
        _uiTextPlacement != controller.textPlacement ||
        _uiPredictionEnabled != controller.predictionEnabled ||
        _uiError != controller.error ||
        _uiSaveState != controller.saveState ||
        _uiStatus != controller.status;
    if (!changed) return;
    _uiPage = controller.pageIndex;
    _uiPageCount = controller.pageCount;
    _uiZoomPercent = zoomPercent;
    _uiTool = controller.tool;
    _uiHasSelection = controller.hasSelection;
    _uiCanUndo = controller.canUndo;
    _uiTextPlacement = controller.textPlacement;
    _uiPredictionEnabled = controller.predictionEnabled;
    _uiError = controller.error;
    _uiSaveState = controller.saveState;
    _uiStatus = controller.status;
    setState(() {});
  }

  void _syncPredictionTicker() {
    final active = _controller?.needsPredictionFrames == true;
    if (active) {
      if (!_frameTicker.isActive) _frameTicker.start();
    } else if (_frameTicker.isActive) {
      _frameTicker.stop();
    }
  }

  void _scheduleNativeOverlaySync() {
    if (_nativeOverlaySyncScheduled) return;
    _nativeOverlaySyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _nativeOverlaySyncScheduled = false;
      if (!mounted) return;
      _syncNativeInkOverlay();
    });
  }

  void _syncNativeInkOverlay() {
    final overlay = _nativeInkOverlay;
    final controller = _controller;
    if (overlay == null) return;
    final tool = controller?.tool;
    final allowed =
        controller != null &&
        controller.nativeInkEnabled &&
        !widget.readOnly &&
        !controller.textPlacement &&
        (tool == ViewerTool.pen ||
            tool == ViewerTool.highlighter ||
            tool == ViewerTool.marker ||
            tool == ViewerTool.shape);
    final box = _canvasHostKey.currentContext?.findRenderObject();
    if (!allowed || box is! RenderBox || !box.attached) {
      if (_lastNativeOverlayKey != 'disabled') {
        _lastNativeOverlayKey = 'disabled';
        unawaited(overlay.disable());
      }
      return;
    }
    final resolvedTool = tool!;
    final inkTool = switch (resolvedTool) {
      ViewerTool.highlighter => Tool.highlighter,
      ViewerTool.marker => Tool.marker,
      _ => Tool.pen,
    };
    final rgba = controller.brushes.colorFor(resolvedTool);
    final alpha = ((rgba & 0xff) * inkTool.alpha).round().clamp(0, 255);
    final color = (alpha << 24) | ((rgba >> 8) & 0xffffff);
    final width = controller.brushes.widthFor(resolvedTool);
    final pressureExponent = controller.brushes.pressureCurve.exponent;
    final pressureGain = controller.brushes.pressureGain;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final origin = box.localToGlobal(Offset.zero);
    final m = controller.transformer.canonicalMatrix();
    final matrix = <double>[
      m.a * dpr,
      m.b * dpr,
      m.c * dpr,
      m.d * dpr,
      (m.e + origin.dx) * dpr,
      (m.f + origin.dy) * dpr,
    ];
    final rect = <double>[
      origin.dx * dpr,
      origin.dy * dpr,
      box.size.width * dpr,
      box.size.height * dpr,
    ];
    final key =
        '1|${matrix.join(',')}|${rect.join(',')}|$color|$width'
        '|$pressureExponent|$pressureGain';
    if (key == _lastNativeOverlayKey) return;
    _lastNativeOverlayKey = key;
    unawaited(
      overlay.configure(
        enabled: true,
        matrix: matrix,
        rect: rect,
        color: color,
        width: width,
        pressureExponent: pressureExponent,
        pressureGain: pressureGain,
      ),
    );
  }

  void _syncPageInput() {
    final controller = _controller;
    if (controller == null || _pageFocus.hasFocus) return;
    final text = '${controller.pageIndex}';
    if (_pageInput.text != text) _pageInput.text = text;
  }

  void _setFingerDraw(bool value) {
    if (!widget.forceTouchPan) return;
    setState(() => _fingerDraw = value);
    _controller?.setFingerDrawEnabled(value);
    _controller?.setForceTouchPan(widget.forceTouchPan && !value);
    unawaited(PredictionSettings.saveFingerDraw(value));
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(value ? '已开启手指书写；单指不再平移' : '已关闭手指书写；单指用于平移')),
      );
  }

  Future<void> _copySelectionLink() async {
    final link = _controller?.selectionLinkMarkdown();
    if (link == null) return;
    await Clipboard.setData(ClipboardData(text: link));
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('已复制选区双链')));
  }

  @override
  void dispose() {
    final overlay = _nativeInkOverlay;
    _nativeInkOverlay = null;
    if (overlay != null) {
      unawaited(overlay.disable());
      overlay.dispose();
    }
    _frameTicker.dispose();
    _controller?.removeListener(_onControllerChanged);
    _controller?.dispose();
    _pageInput.dispose();
    _pageFocus.dispose();
    _viewerFocus.dispose();
    super.dispose();
  }

  Future<void> _exportPagePng() async {
    final controller = _controller;
    if (controller == null || _exporting) return;
    setState(() => _exporting = true);
    try {
      final bytes = await controller.exportCurrentPagePng();
      final file = await saveExportedPng(
        docName: _DocumentBar._fileName(_manifest?.path ?? 'page'),
        page: controller.pageIndex,
        bytes: bytes,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已导出到 ${file.path}')));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('导出失败：$error')));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _exportPageSvg() async {
    final controller = _controller;
    if (controller == null || _exporting) return;
    setState(() => _exporting = true);
    try {
      final svg = await controller.exportCurrentPageSvg();
      final file = await saveExportedSvg(
        docName: _DocumentBar._fileName(_manifest?.path ?? 'page'),
        page: controller.pageIndex,
        svg: svg,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已导出到 ${file.path}')));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('导出失败：$error')));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final stageColor = theme.brightness == Brightness.light
        ? const Color(0xFFE6E0D4)
        : scheme.surfaceContainerLowest;
    return Focus(
      focusNode: _viewerFocus,
      onKeyEvent: _onKey,
      child: Column(
        children: [
          _DocumentBar(
            manifest: _manifest,
            controller: controller,
            pageInput: _pageInput,
            pageFocus: _pageFocus,
            onPageSubmitted: _submitPage,
            onClose: widget.onClose,
            onExportPng: _exportPagePng,
            onExportSvg: _exportPageSvg,
            exporting: _exporting,
            fingerDrawAvailable: widget.forceTouchPan,
            fingerDraw: _fingerDraw,
            onToggleFingerDraw: _setFingerDraw,
          ),
          Expanded(
            child: DecoratedBox(
              decoration: BoxDecoration(color: stageColor),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (controller != null)
                    Listener(
                      onPointerDown: (_) => _viewerFocus.requestFocus(),
                      child: KeyedSubtree(
                        key: _canvasHostKey,
                        child: InkCanvasView(controller: controller),
                      ),
                    ),
                  if (_loading) const _LoadingOverlay(label: '正在打开 PDF…'),
                  if (_error != null)
                    _ErrorOverlay(message: _error!, onRetry: _load),
                  if (controller != null &&
                      !_loading &&
                      _error == null &&
                      !widget.readOnly)
                    _ToolDock(
                      controller: controller,
                      dockKey: _toolDockKey,
                      onCopySelectionLink: _copySelectionLink,
                    ),
                  if (controller != null && controller.predictionDebug)
                    Positioned(
                      left: 12,
                      top: 12,
                      child: _PredictionHud(controller: controller),
                    ),
                  if (controller != null &&
                      !widget.readOnly &&
                      controller.textPlacement)
                    Positioned(
                      top: 12,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: Material(
                          key: _textHintKey,
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 7,
                            ),
                            child: Text(
                              '点击文本编辑，空白处插入新文本',
                              style: TextStyle(
                                color: scheme.onPrimaryContainer,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (controller != null && controller.error != null)
                    _SyncErrorBanner(
                      bannerKey: _syncBannerKey,
                      message: controller.error!,
                      onDismiss: controller.clearError,
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Floating chrome is painted above the canvas but platform pointer events
  /// can occasionally be duplicated across views. Reject any event whose
  /// global position falls inside these rectangles before it can start ink.
  bool _isPointerOverChrome(Offset globalPosition) {
    return _keyContains(_toolDockKey, globalPosition) ||
        _keyContains(_syncBannerKey, globalPosition) ||
        _keyContains(_textHintKey, globalPosition);
  }

  static bool _keyContains(GlobalKey key, Offset globalPosition) {
    final box = key.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached) return false;
    final topLeft = box.localToGlobal(Offset.zero);
    return (topLeft & box.size).contains(globalPosition);
  }

  Future<void> _requestTextPlacement(Pt at) async {
    await _openTextDialog(at: at);
  }

  Future<void> _requestTextEdit(TextAnnotation text) async {
    await _openTextDialog(existing: text);
  }

  Future<void> _openTextDialog({Pt? at, TextAnnotation? existing}) async {
    final controller = _controller;
    if (controller == null) return;
    final textController = TextEditingController(text: existing?.text ?? '');
    var fontSize = existing?.fontSize ?? 14.0;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(existing == null ? '插入文本' : '编辑文本'),
          content: StatefulBuilder(
            builder: (context, setState) {
              return SizedBox(
                width: 320,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: textController,
                      autofocus: true,
                      minLines: 3,
                      maxLines: 8,
                      decoration: const InputDecoration(
                        hintText: '输入文本',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        const Text('字号'),
                        Expanded(
                          child: Slider(
                            value: fontSize,
                            min: 8,
                            max: 48,
                            divisions: 40,
                            label: '${fontSize.round()} pt',
                            onChanged: (value) =>
                                setState(() => fontSize = value),
                          ),
                        ),
                        Text('${fontSize.round()} pt'),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (textController.text.trim().isNotEmpty) {
                  Navigator.of(dialogContext).pop(true);
                }
              },
              child: Text(existing == null ? '插入' : '保存'),
            ),
          ],
        );
      },
    );
    if (accepted == true && mounted) {
      if (existing != null) {
        controller.updateText(
          existing,
          text: textController.text,
          fontSize: fontSize,
        );
      } else if (at != null) {
        controller.insertText(
          text: textController.text,
          x: at.x,
          y: at.y,
          fontSize: fontSize,
          color: controller.brushes.penColor,
        );
      }
    }
    textController.dispose();
  }

  void _submitPage() {
    final controller = _controller;
    if (controller == null) return;
    final parsed = int.tryParse(_pageInput.text.trim());
    if (parsed != null) controller.goToPage(parsed);
    _pageFocus.unfocus();
    _syncPageInput();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || _controller == null) {
      return KeyEventResult.ignored;
    }
    final controller = _controller!;
    final key = event.logicalKey;
    final ctrl =
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;
    if (ctrl && key == LogicalKeyboardKey.keyZ) {
      controller.undo();
      return KeyEventResult.handled;
    }
    if (ctrl &&
        HardwareKeyboard.instance.isShiftPressed &&
        key == LogicalKeyboardKey.keyP) {
      controller.togglePredictionDebug();
      return KeyEventResult.handled;
    }
    if (ctrl && key == LogicalKeyboardKey.keyD) {
      controller.duplicateSelection();
      return KeyEventResult.handled;
    }
    if (ctrl) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.keyP) {
      controller.setTool(ViewerTool.pen);
    } else if (key == LogicalKeyboardKey.keyH) {
      controller.setTool(ViewerTool.highlighter);
    } else if (key == LogicalKeyboardKey.keyM) {
      controller.setTool(ViewerTool.marker);
    } else if (key == LogicalKeyboardKey.keyS) {
      controller.setTool(ViewerTool.shape);
    } else if (key == LogicalKeyboardKey.keyG) {
      controller.setTool(ViewerTool.laser);
    } else if (key == LogicalKeyboardKey.keyE) {
      controller.setTool(ViewerTool.eraser);
    } else if (key == LogicalKeyboardKey.keyL) {
      controller.setTool(ViewerTool.lasso);
    } else if (key == LogicalKeyboardKey.escape) {
      controller.clearSelection();
    } else if (key == LogicalKeyboardKey.delete ||
        key == LogicalKeyboardKey.backspace) {
      if (controller.hasSelection) {
        controller.deleteSelection();
        return KeyEventResult.handled;
      }
    } else if (key == LogicalKeyboardKey.keyT) {
      controller.toggleTextPlacement();
    } else if (key == LogicalKeyboardKey.bracketLeft) {
      controller.zoomBy(1 / 1.25);
    } else if (key == LogicalKeyboardKey.bracketRight) {
      controller.zoomBy(1.25);
    } else if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.add) {
      controller.zoomBy(1.25);
    } else if (key == LogicalKeyboardKey.minus) {
      controller.zoomBy(1 / 1.25);
    } else if (key == LogicalKeyboardKey.digit0) {
      controller.fitPage();
    } else if (key == LogicalKeyboardKey.pageDown) {
      controller.goToPage(controller.pageIndex + 1);
    } else if (key == LogicalKeyboardKey.pageUp) {
      controller.goToPage(controller.pageIndex - 1);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }
}

class _DocumentBar extends StatelessWidget {
  const _DocumentBar({
    required this.manifest,
    required this.controller,
    required this.pageInput,
    required this.pageFocus,
    required this.onPageSubmitted,
    this.onClose,
    this.onExportPng,
    this.onExportSvg,
    this.exporting = false,
    this.fingerDrawAvailable = false,
    this.fingerDraw = false,
    this.onToggleFingerDraw,
  });

  final DocManifest? manifest;
  final ViewerController? controller;
  final TextEditingController pageInput;
  final FocusNode pageFocus;
  final VoidCallback onPageSubmitted;
  final VoidCallback? onClose;
  final VoidCallback? onExportPng;
  final VoidCallback? onExportSvg;
  final bool exporting;
  final bool fingerDrawAvailable;
  final bool fingerDraw;
  final ValueChanged<bool>? onToggleFingerDraw;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final name = manifest == null ? '…' : _fileName(manifest!.path);
    final count = controller?.pageCount ?? manifest?.pageCount ?? 0;
    final touch = MediaQuery.sizeOf(context).shortestSide >= 600;
    final hit = Size.square(touch ? 40 : 32);
    return Container(
      height: touch ? 52 : 44,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Tiered by available width instead of one breakpoint: every control
          // that no longer fits moves into the overflow menu, so nothing is
          // dropped and nothing overflows.
          final width = constraints.maxWidth;
          final showZoom = width >= 720;
          final showFit = width >= 1000;
          final showOverview = width >= 1180;
          final showPageTotal = width >= 380;
          final compact = !showZoom;
          final menuHasView = !showOverview || !showFit || !showZoom;
          final menuIsOverflow = menuHasView || fingerDrawAvailable;
          return Row(
            children: [
              if (onClose != null)
                IconButton(
                  tooltip: '关闭文档',
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(minimumSize: hit),
                  onPressed: onClose,
                  icon: const Icon(Icons.arrow_back_rounded, size: 18),
                ),
              const SizedBox(width: 2),
              Icon(
                Icons.picture_as_pdf_outlined,
                size: 16,
                color: scheme.primary,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Tooltip(
                  message: manifest?.path ?? name,
                  waitDuration: const Duration(milliseconds: 500),
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (controller != null) ...[
                IconButton(
                  tooltip: '上一页',
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(minimumSize: hit),
                  onPressed: controller!.pageIndex > 1
                      ? () => controller!.goToPage(controller!.pageIndex - 1)
                      : null,
                  icon: const Icon(Icons.chevron_left_rounded, size: 20),
                ),
                SizedBox(
                  width: 40,
                  height: touch ? 32 : 28,
                  child: TextField(
                    controller: pageInput,
                    focusNode: pageFocus,
                    textAlign: TextAlign.center,
                    keyboardType: TextInputType.number,
                    style: theme.textTheme.bodySmall,
                    decoration: const InputDecoration(
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(vertical: 5),
                      border: OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => onPageSubmitted(),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  child: showPageTotal
                      ? Text(
                          '/ $count',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        )
                      : Tooltip(
                          message: '共 $count 页',
                          child: Text(
                            '/$count',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                ),
                IconButton(
                  tooltip: '下一页',
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(minimumSize: hit),
                  onPressed: controller!.pageIndex < count
                      ? () => controller!.goToPage(controller!.pageIndex + 1)
                      : null,
                  icon: const Icon(Icons.chevron_right_rounded, size: 20),
                ),
                if (showZoom) ...[
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '缩小',
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(minimumSize: hit),
                    onPressed: () => controller!.zoomBy(1 / 1.25),
                    icon: const Icon(Icons.remove_rounded, size: 18),
                  ),
                  SizedBox(
                    width: 44,
                    child: Text(
                      '${(controller!.zoom * 100).round()}%',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '放大',
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(minimumSize: hit),
                    onPressed: () => controller!.zoomBy(1.25),
                    icon: const Icon(Icons.add_rounded, size: 18),
                  ),
                ],
                if (showFit)
                  TextButton.icon(
                    onPressed: controller!.fitPage,
                    icon: const Icon(Icons.fit_screen_rounded, size: 16),
                    label: const Text('适应'),
                  ),
                if (showOverview)
                  IconButton(
                    tooltip: '页面缩略图',
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(minimumSize: hit),
                    onPressed: manifest == null
                        ? null
                        : () => _showPageOverview(
                            context,
                            controller!,
                            manifest!,
                          ),
                    icon: const Icon(Icons.grid_view_rounded, size: 18),
                  ),
                if (!showFit || !showOverview || !showZoom)
                  const SizedBox(width: 4),
                PopupMenuButton<String>(
                  enabled: !exporting,
                  tooltip: menuIsOverflow ? '更多操作' : '导出当前页',
                  onSelected: (value) {
                    switch (value) {
                      case 'overview':
                        final current = controller;
                        final doc = manifest;
                        if (current != null && doc != null) {
                          _showPageOverview(context, current, doc);
                        }
                      case 'fit':
                        controller?.fitPage();
                      case 'zoom-in':
                        controller?.zoomBy(1.25);
                      case 'zoom-out':
                        controller?.zoomBy(1 / 1.25);
                      case 'actual':
                        controller?.resetZoom();
                      case 'finger-draw':
                        onToggleFingerDraw?.call(!fingerDraw);
                      case 'png':
                        onExportPng?.call();
                      case 'svg':
                        onExportSvg?.call();
                    }
                  },
                  itemBuilder: (context) => <PopupMenuEntry<String>>[
                    // Only what the bar had to drop for width.
                    if (!showOverview)
                      PopupMenuItem<String>(
                        value: 'overview',
                        enabled: manifest != null,
                        child: const Row(
                          children: [
                            Icon(Icons.grid_view_rounded, size: 18),
                            SizedBox(width: 10),
                            Text('页面总览'),
                          ],
                        ),
                      ),
                    if (!showFit)
                      const PopupMenuItem<String>(
                        value: 'fit',
                        child: Row(
                          children: [
                            Icon(Icons.fit_screen_rounded, size: 18),
                            SizedBox(width: 10),
                            Text('适应页面'),
                          ],
                        ),
                      ),
                    if (!showZoom) ...[
                      const PopupMenuItem<String>(
                        value: 'zoom-in',
                        child: Row(
                          children: [
                            Icon(Icons.zoom_in_rounded, size: 18),
                            SizedBox(width: 10),
                            Text('放大'),
                          ],
                        ),
                      ),
                      const PopupMenuItem<String>(
                        value: 'zoom-out',
                        child: Row(
                          children: [
                            Icon(Icons.zoom_out_rounded, size: 18),
                            SizedBox(width: 10),
                            Text('缩小'),
                          ],
                        ),
                      ),
                      const PopupMenuItem<String>(
                        value: 'actual',
                        child: Row(
                          children: [
                            Icon(Icons.center_focus_strong_rounded, size: 18),
                            SizedBox(width: 10),
                            Text('实际大小 100%'),
                          ],
                        ),
                      ),
                    ],
                    if (menuHasView &&
                        (fingerDrawAvailable ||
                            onExportPng != null ||
                            onExportSvg != null))
                      const PopupMenuDivider(),
                    if (fingerDrawAvailable)
                      CheckedPopupMenuItem<String>(
                        value: 'finger-draw',
                        checked: fingerDraw,
                        child: const Text('手指书写（平板）'),
                      ),
                    if (fingerDrawAvailable &&
                        (onExportPng != null || onExportSvg != null))
                      const PopupMenuDivider(),
                    if (onExportPng != null)
                      const PopupMenuItem<String>(
                        value: 'png',
                        child: Text('导出 PNG（含笔迹）'),
                      ),
                    if (onExportSvg != null)
                      const PopupMenuItem<String>(
                        value: 'svg',
                        child: Text('导出 SVG（矢量笔迹）'),
                      ),
                  ],
                  icon: exporting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          menuIsOverflow
                              ? Icons.more_vert_rounded
                              : Icons.download_rounded,
                          size: 18,
                        ),
                ),
                const SizedBox(width: 8),
                if (controller!.readOnly)
                  const _ReadOnlyPill()
                else
                  _SavePill(
                    state: controller!.saveState,
                    offline: controller!.status == SyncStatus.offline,
                    compact: compact,
                  ),
                const SizedBox(width: 6),
                _SyncPill(status: controller!.status, compact: compact),
              ],
            ],
          );
        },
      ),
    );
  }

  static Future<void> _showPageOverview(
    BuildContext context,
    ViewerController controller,
    DocManifest manifest,
  ) {
    return showDialog<void>(
      context: context,
      builder: (context) =>
          _PageOverviewDialog(controller: controller, manifest: manifest),
    );
  }

  static String _fileName(String path) {
    final parts = path
        .replaceAll('\\', '/')
        .split('/')
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
    return parts.isEmpty ? path : parts.last;
  }
}

class _PageOverviewDialog extends StatefulWidget {
  const _PageOverviewDialog({required this.controller, required this.manifest});

  final ViewerController controller;
  final DocManifest manifest;

  @override
  State<_PageOverviewDialog> createState() => _PageOverviewDialogState();
}

class _PageOverviewDialogState extends State<_PageOverviewDialog> {
  /// Attached to the current page's tile so the grid can scroll to the real
  /// layout position instead of a guessed row offset.
  final GlobalKey _currentKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = _currentKey.currentContext;
      if (target == null) return;
      Scrollable.ensureVisible(
        target,
        alignment: 0.5,
        duration: Duration.zero,
      );
    });
  }

  String _thumbnailUrl(ManifestPage page) {
    final crop = page.cropbox;
    final rect = <double>[
      crop[0],
      crop[1],
      crop[2] - crop[0],
      crop[3] - crop[1],
    ].map((value) => value.toStringAsFixed(2)).join(',');
    final base = widget.controller.serverUrl.replaceAll(RegExp(r'/+$'), '');
    final token = kIsWeb
        ? '&token=${Uri.encodeQueryComponent(widget.controller.token)}'
        : '';
    return '$base/api/v1/docs/${widget.controller.docId}/crop'
        '?page=${page.index}&rect=$rect&scale=0.22&format=png&ink=0&bg=white$token';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final media = MediaQuery.sizeOf(context);
    final contentHeight = (media.height * 0.68).clamp(240.0, 560.0);
    return AlertDialog(
      title: Text('页面 · ${widget.controller.pageIndex} / ${widget.manifest.pageCount}'),
      contentPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      content: SizedBox(
        width: media.width.clamp(280.0, 760.0) - 64,
        height: contentHeight,
        child: GridView.builder(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 150,
            mainAxisExtent: 190,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
          ),
          itemCount: widget.manifest.pages.length,
          itemBuilder: (context, index) {
            final page = widget.manifest.pages[index];
            final selected = page.index == widget.controller.pageIndex;
            return InkWell(
              key: selected ? _currentKey : null,
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                Navigator.of(context).pop();
                widget.controller.goToPage(page.index);
              },
              child: Column(
                children: [
                  Expanded(
                    child: Container(
                      width: double.infinity,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: selected
                              ? scheme.primary
                              : scheme.outlineVariant,
                          width: selected ? 2 : 1,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Image.network(
                        _thumbnailUrl(page),
                        headers: kIsWeb
                            ? null
                            : <String, String>{
                                'Authorization':
                                    'Bearer ${widget.controller.token}',
                              },
                        fit: BoxFit.contain,
                        filterQuality: FilterQuality.medium,
                        errorBuilder: (context, error, stack) => Icon(
                          Icons.picture_as_pdf_outlined,
                          color: scheme.outline,
                        ),
                        loadingBuilder: (context, child, progress) =>
                            progress == null
                            ? child
                            : const Center(
                                child: SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    '${page.index}',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: selected
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

/// One chrome for every status pill in the document bar: 24 px tall, pill
/// radius, same fill and hairline. Compact mode collapses to a 24 px circle
/// carrying only the indicator.
class _PillShell extends StatelessWidget {
  const _PillShell({required this.child, this.compact = false});

  final Widget child;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: compact ? 24 : null,
      height: 24,
      alignment: Alignment.center,
      padding: compact
          ? EdgeInsets.zero
          : const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        shape: compact ? BoxShape.circle : BoxShape.rectangle,
        borderRadius: compact ? null : BorderRadius.circular(999),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.8)),
      ),
      child: child,
    );
  }
}

class _SyncPill extends StatelessWidget {
  const _SyncPill({required this.status, this.compact = false});

  final SyncStatus status;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (label, color) = switch (status) {
      SyncStatus.live => ('已同步', scheme.tertiary),
      SyncStatus.syncing => ('同步中', scheme.primary),
      SyncStatus.connecting => ('连接中', scheme.primary),
      SyncStatus.offline => ('离线', scheme.error),
    };
    final dot = Container(
      width: compact ? 7 : 6,
      height: compact ? 7 : 6,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
    if (compact) {
      return Tooltip(message: label, child: _PillShell(compact: true, child: dot));
    }
    return _PillShell(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          dot,
          const SizedBox(width: 6),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _ReadOnlyPill extends StatelessWidget {
  const _ReadOnlyPill();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: '通过只读链接打开，未建立编辑会话',
      child: _PillShell(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.visibility_outlined, size: 13, color: scheme.primary),
            const SizedBox(width: 4),
            Text(
              '只读',
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _SavePill extends StatelessWidget {
  const _SavePill({
    required this.state,
    required this.offline,
    this.compact = false,
  });

  final InkSaveState state;
  final bool offline;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (label, icon, color) = switch (state) {
      InkSaveState.saved => ('已保存', Icons.cloud_done_outlined, scheme.tertiary),
      InkSaveState.saving => (
        offline ? '待同步' : '保存中',
        Icons.cloud_upload_outlined,
        scheme.primary,
      ),
      InkSaveState.error => ('保存失败', Icons.cloud_off_outlined, scheme.error),
    };
    final tooltip = state == InkSaveState.saved
        ? '笔迹已烘焙到 PDF'
        : '笔迹正在同步/等待服务端烘焙';
    if (compact) {
      return Tooltip(
        message: '$label · $tooltip',
        child: _PillShell(
          compact: true,
          child: Icon(icon, size: 13, color: color),
        ),
      );
    }
    return Tooltip(
      message: tooltip,
      child: _PillShell(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
            Text(
              label,
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _PredictionHud extends StatelessWidget {
  const _PredictionHud({required this.controller});

  final ViewerController controller;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final trail = controller.predictionVisible ? '有' : '无';
    return Material(
      color: scheme.surface.withValues(alpha: 0.9),
      elevation: 3,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Text(
          'v$appVersion  预测:${controller.predictionEnabled ? '开' : '关'}  '
          '尾迹:$trail  采样:${controller.activeSampleCount}  '
          '前导:${controller.predictionLeadPx.toStringAsFixed(1)}px',
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: scheme.onSurface,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}

class _ToolDock extends StatelessWidget {
  const _ToolDock({
    required this.controller,
    this.dockKey,
    this.onCopySelectionLink,
  });

  final ViewerController controller;
  final GlobalKey? dockKey;
  final VoidCallback? onCopySelectionLink;

  /// Tablet-class screens (shortest side ≥ 600) get finger-sized targets.
  static bool _touch(BuildContext context) =>
      MediaQuery.sizeOf(context).shortestSide >= 600;

  @override
  Widget build(BuildContext context) {
    final touch = _touch(context);
    final side = MediaQuery.paddingOf(context);
    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: EdgeInsets.only(
          left: 12 + side.left,
          right: 12 + side.right,
          bottom: 14 + side.bottom,
        ),
        // Both bars share one hit region: pointer events anywhere inside the
        // stack are rejected before they can start a stroke.
        child: Listener(
          behavior: HitTestBehavior.opaque,
          child: Column(
            key: dockKey,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (controller.tool == ViewerTool.shape)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _DockSurface(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.auto_fix_high_rounded,
                            size: 16,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '形状笔已启用：抬笔后自动吸附（钢笔不会吸附）',
                            style: Theme.of(context).textTheme.labelMedium,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (controller.hasSelection)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: _SelectionBar(
                    controller: controller,
                    touch: touch,
                    onCopySelectionLink: onCopySelectionLink,
                  ),
                ),
              _PrimaryDock(controller: controller, touch: touch),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shared floating-bar chrome so every dock reads as one surface.
class _DockSurface extends StatelessWidget {
  const _DockSurface({required this.child, this.scrollable = false});

  final Widget child;
  final bool scrollable;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final content = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 760),
      child: child,
    );
    return Container(
      padding: const EdgeInsets.all(5),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.8)),
        boxShadow: [
          BoxShadow(
            color: scheme.shadow.withValues(alpha: 0.12),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      // Narrow windows scroll sideways instead of wrapping into rows that
      // would cover the page.
      child: scrollable
          ? SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const ClampingScrollPhysics(),
              child: content,
            )
          : content,
    );
  }
}

/// Drawing tools plus undo/prediction/brush settings. One row on desktop and
/// tablet widths; two centered rows on phones so nothing scrolls out of reach.
class _PrimaryDock extends StatelessWidget {
  const _PrimaryDock({required this.controller, required this.touch});

  final ViewerController controller;
  final bool touch;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = Size.square(touch ? 44 : 36);
    final tools = <Widget>[
      _ToolButton(
        controller: controller,
        tool: ViewerTool.pen,
        icon: Icons.edit_rounded,
        label: '钢笔 (P)',
        touch: touch,
      ),
      _ToolButton(
        controller: controller,
        tool: ViewerTool.highlighter,
        icon: Icons.border_color_rounded,
        label: '荧光笔 (H)',
        touch: touch,
      ),
      _ToolButton(
        controller: controller,
        tool: ViewerTool.marker,
        icon: Icons.brush_rounded,
        label: '马克笔 (M)',
        touch: touch,
      ),
      _ToolButton(
        controller: controller,
        tool: ViewerTool.shape,
        icon: Icons.category_rounded,
        label: '形状 (S)',
        touch: touch,
      ),
      _ToolButton(
        controller: controller,
        tool: ViewerTool.laser,
        icon: Icons.flare_rounded,
        label: '激光 (G)',
        touch: touch,
      ),
      _ToolButton(
        controller: controller,
        tool: ViewerTool.eraser,
        icon: Icons.cleaning_services_rounded,
        label: '橡皮 (E)',
        touch: touch,
      ),
      _ToolButton(
        controller: controller,
        tool: ViewerTool.lasso,
        icon: Icons.highlight_alt_rounded,
        label: '套索 (L)',
        touch: touch,
      ),
      IconButton(
        tooltip: '插入文本 (T)',
        onPressed: controller.toggleTextPlacement,
        style: IconButton.styleFrom(
          backgroundColor: controller.textPlacement
              ? scheme.primaryContainer
              : null,
          foregroundColor: controller.textPlacement
              ? scheme.onPrimaryContainer
              : scheme.onSurfaceVariant,
          minimumSize: size,
        ),
        icon: const Icon(Icons.text_fields_rounded, size: 20),
      ),
    ];
    final actions = <Widget>[
      IconButton(
        tooltip: '图形资产',
        onPressed: () => _ToolDockDialogs.showShapeAssets(context, controller),
        style: IconButton.styleFrom(
          minimumSize: size,
          foregroundColor: scheme.onSurfaceVariant,
        ),
        icon: const Icon(Icons.interests_rounded, size: 20),
      ),
      IconButton(
        tooltip: '撤销 (Ctrl+Z)',
        onPressed: controller.canUndo ? controller.undo : null,
        style: IconButton.styleFrom(minimumSize: size),
        icon: const Icon(Icons.undo_rounded, size: 20),
      ),
      IconButton(
        tooltip: controller.predictionEnabled ? '笔迹预测：开' : '笔迹预测：关',
        onPressed: () => controller.setPredictionEnabled(
          !controller.predictionEnabled,
        ),
        style: IconButton.styleFrom(minimumSize: size),
        icon: const Icon(Icons.auto_fix_high_rounded, size: 19),
        color: controller.predictionEnabled
            ? scheme.primary
            : scheme.onSurfaceVariant,
      ),
      IconButton(
        tooltip: '画笔设置',
        onPressed: () => _ToolDockDialogs._showBrushDialog(context, controller),
        style: IconButton.styleFrom(minimumSize: size),
        icon: const Icon(Icons.tune_rounded, size: 20),
      ),
    ];

    if (MediaQuery.sizeOf(context).width >= 620) {
      return _DockSurface(
        scrollable: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ...tools,
            Container(
              width: 1,
              height: 24,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              color: scheme.outlineVariant,
            ),
            ...actions,
          ],
        ),
      );
    }
    return _DockSurface(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(mainAxisSize: MainAxisSize.min, children: tools),
          Container(
            width: 56,
            height: 1,
            margin: const EdgeInsets.symmetric(vertical: 4),
            color: scheme.outlineVariant.withValues(alpha: 0.7),
          ),
          Row(mainAxisSize: MainAxisSize.min, children: actions),
        ],
      ),
    );
  }
}

/// Contextual actions for the current lasso selection. Sits above the primary
/// dock so a selection never grows the tool row.
class _SelectionBar extends StatelessWidget {
  const _SelectionBar({
    required this.controller,
    required this.touch,
    this.onCopySelectionLink,
  });

  final ViewerController controller;
  final bool touch;
  final VoidCallback? onCopySelectionLink;

  @override
  Widget build(BuildContext context) {
    final size = Size.square(touch ? 44 : 36);
    return _DockSurface(
      scrollable: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              '已选 ${controller.selectionCount} 项',
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ),
          IconButton(
            tooltip: '复制选区双链',
            onPressed: onCopySelectionLink,
            style: IconButton.styleFrom(minimumSize: size),
            icon: const Icon(Icons.link_rounded, size: 20),
          ),
          IconButton(
            tooltip: '复制选中 (Ctrl+D)',
            onPressed: controller.duplicateSelection,
            style: IconButton.styleFrom(minimumSize: size),
            icon: const Icon(Icons.copy_all_rounded, size: 20),
          ),
          IconButton(
            tooltip: '缩小选中',
            onPressed: () => controller.scaleSelection(0.9),
            style: IconButton.styleFrom(minimumSize: size),
            icon: const Icon(Icons.zoom_out_rounded, size: 20),
          ),
          IconButton(
            tooltip: '放大选中',
            onPressed: () => controller.scaleSelection(1.1),
            style: IconButton.styleFrom(minimumSize: size),
            icon: const Icon(Icons.zoom_in_rounded, size: 20),
          ),
          IconButton(
            tooltip: '顺时针旋转 90°',
            onPressed: () => controller.rotateSelection(-math.pi / 2),
            style: IconButton.styleFrom(minimumSize: size),
            icon: const Icon(Icons.rotate_right_rounded, size: 20),
          ),
          PopupMenuButton<int>(
            tooltip: '修改选中颜色',
            onSelected: controller.recolorSelection,
            icon: const Icon(Icons.palette_outlined, size: 20),
            itemBuilder: (context) {
              const colors = <(int, String)>[
                (0x111827ff, '墨黑'),
                (0x2563ebff, '蓝色'),
                (0xdc2626ff, '红色'),
                (0x16a34aff, '绿色'),
                (0x9333eaff, '紫色'),
                (0xf59e0bff, '橙色'),
                (0xffd400ff, '黄色'),
                (0x64748bff, '灰色'),
              ];
              return <PopupMenuEntry<int>>[
                for (final (color, label) in colors)
                  PopupMenuItem<int>(
                    value: color,
                    child: Row(
                      children: [
                        Container(
                          width: 18,
                          height: 18,
                          decoration: BoxDecoration(
                            color: _ToolDockDialogs._rgba(color),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(label),
                      ],
                    ),
                  ),
              ];
            },
          ),
          IconButton(
            tooltip: '删除选中 (Delete)',
            onPressed: controller.deleteSelection,
            style: IconButton.styleFrom(
              minimumSize: size,
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            icon: const Icon(Icons.delete_outline_rounded, size: 20),
          ),
          IconButton(
            tooltip: '取消选择 (Esc)',
            onPressed: controller.clearSelection,
            style: IconButton.styleFrom(minimumSize: size),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        ],
      ),
    );
  }
}

class _ToolDockDialogs {
  const _ToolDockDialogs._();

  /// Picker for preset vector shapes. Picking one inserts it at the centre of
  /// the visible page area and switches to the selection tool.
  static Future<void> showShapeAssets(
    BuildContext context,
    ViewerController controller,
  ) async {
    final kind = await showDialog<ShapeAssetKind>(
      context: context,
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        return AlertDialog(
          title: const Text('图形资产'),
          content: SizedBox(
            width: 360,
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final kind in ShapeAssetKind.values)
                  _ShapeAssetTile(
                    kind: kind,
                    color: scheme.onSurface,
                    border: scheme.outlineVariant,
                    onTap: () => Navigator.of(context).pop(kind),
                  ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
          ],
        );
      },
    );
    if (kind == null || !context.mounted) return;
    controller.insertShapeAsset(kind);
  }

  static Future<void> _showBrushDialog(
    BuildContext context,
    ViewerController controller,
  ) async {
    final tool = controller.tool;
    if (tool == ViewerTool.eraser) {
      await showDialog<void>(
        context: context,
        builder: (context) {
          var radius = controller.brushes.eraserRadius;
          return AlertDialog(
            title: const Text('橡皮大小'),
            content: StatefulBuilder(
              builder: (context, setState) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Slider(
                      value: radius,
                      min: 2,
                      max: 40,
                      divisions: 38,
                      label: '${radius.round()} pt',
                      onChanged: (value) => setState(() => radius = value),
                    ),
                    Text('${radius.round()} pt'),
                    _predictionControls(context, controller, setState),
                  ],
                );
              },
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  controller.brushes.eraserRadius = radius;
                  Navigator.of(context).pop();
                },
                child: const Text('完成'),
              ),
            ],
          );
        },
      );
      return;
    }

    final maxWidth = tool == ViewerTool.highlighter ? 48.0 : 24.0;
    final minWidth = tool == ViewerTool.highlighter ? 4.0 : 0.5;
    final palette = <int>[
      0x111827ff,
      0x2563ebff,
      0xdc2626ff,
      0x16a34aff,
      0x9333eaff,
      0xf59e0bff,
      0xffd400ff,
      0x64748bff,
    ];
    await showDialog<void>(
      context: context,
      builder: (context) {
        var width = controller.brushes.widthFor(tool);
        var color = controller.brushes.colorFor(tool);
        return AlertDialog(
          title: Text(switch (tool) {
            ViewerTool.pen => '钢笔设置',
            ViewerTool.highlighter => '荧光笔设置',
            ViewerTool.marker => '马克笔设置',
            ViewerTool.shape => '形状笔设置',
            ViewerTool.laser => '激光笔设置',
            ViewerTool.eraser => '橡皮设置',
            ViewerTool.lasso => '套索',
          }),
          content: StatefulBuilder(
            builder: (context, setState) {
              return SingleChildScrollView(
                child: SizedBox(
                  width: 300,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('线宽 ${width.toStringAsFixed(1)} pt'),
                      Slider(
                        value: width,
                        min: minWidth,
                        max: maxWidth,
                        onChanged: (value) => setState(() => width = value),
                      ),
                      const SizedBox(height: 8),
                      const Text('颜色'),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final entry in palette)
                            InkWell(
                              borderRadius: BorderRadius.circular(999),
                              onTap: () => setState(() => color = entry),
                              child: Container(
                                width: 28,
                                height: 28,
                                decoration: BoxDecoration(
                                  color: _rgba(entry),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: color == entry
                                        ? Theme.of(context).colorScheme.primary
                                        : Theme.of(context)
                                              .colorScheme
                                              .outlineVariant,
                                    width: color == entry ? 3 : 1,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (tool == ViewerTool.shape)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            '抬笔后自动吸附为直线、箭头、矩形、椭圆、三角形或多边形；'
                            '识别失败保留原笔迹。',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      if (tool == ViewerTool.pen || tool == ViewerTool.shape)
                        PressureControls(
                          curve: controller.brushes.pressureCurve,
                          gain: controller.brushes.pressureGain,
                          onCurveChanged: (curve) {
                            setState(() {});
                            controller.setPressureCurve(curve);
                            unawaited(
                              PredictionSettings.savePressureCurve(curve),
                            );
                          },
                          onGainChanged: (value) {
                            setState(() {});
                            controller.setPressureGain(value);
                          },
                          onGainChangeEnd: (value) {
                            unawaited(
                              PredictionSettings.savePressureGain(value),
                            );
                          },
                        ),
                      if (!kIsWeb &&
                          (defaultTargetPlatform == TargetPlatform.android ||
                              defaultTargetPlatform ==
                                  TargetPlatform.windows) &&
                          (tool == ViewerTool.pen ||
                              tool == ViewerTool.shape ||
                              tool == ViewerTool.highlighter ||
                              tool == ViewerTool.marker))
                        _nativeInkControls(context, controller, setState),
                      _predictionControls(context, controller, setState),
                    ],
                  ),
                ),
              );
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                switch (tool) {
                  case ViewerTool.pen:
                    controller.brushes.penWidth = width;
                    controller.brushes.penColor = color;
                  case ViewerTool.shape:
                    controller.brushes.penWidth = width;
                    controller.brushes.penColor = color;
                  case ViewerTool.laser:
                    controller.brushes.laserWidth = width;
                    controller.brushes.laserColor = color;
                  case ViewerTool.highlighter:
                    controller.brushes.highlighterWidth = width;
                    controller.brushes.highlighterColor = color;
                  case ViewerTool.marker:
                    controller.brushes.markerWidth = width;
                    controller.brushes.markerColor = color;
                  case ViewerTool.lasso:
                    break;
                  case ViewerTool.eraser:
                    break;
                }
                controller.refreshBrushSettings();
                Navigator.of(context).pop();
              },
              child: const Text('完成'),
            ),
          ],
        );
      },
    );
  }

  static Widget _nativeInkControls(
    BuildContext context,
    ViewerController controller,
    StateSetter setState,
  ) {
    if (defaultTargetPlatform != TargetPlatform.android) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 24),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('原生湿墨（实验）'),
          subtitle: const Text('Android 用平台 Canvas 直接绘制活动笔迹；抬笔后回填 CRDT。'),
          value: controller.nativeInkEnabled,
          onChanged: (value) {
            setState(() {});
            controller.setNativeInkEnabled(value);
            unawaited(PredictionSettings.saveNativeInkEnabled(value));
          },
        ),
      ],
    );
  }

  static Widget _predictionControls(
    BuildContext context,
    ViewerController controller,
    StateSetter setState,
  ) {
    final gain = controller.predictionGain;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 24),
        Row(
          children: [
            Text(
              '预测强度',
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            Text(
              '${(gain * 100).round()}%',
              style: Theme.of(context).textTheme.labelMedium,
            ),
          ],
        ),
        Slider(
          value: gain,
          min: 0.5,
          max: 2.0,
          divisions: 15,
          label: '${(gain * 100).round()}%',
          onChanged: (value) {
            setState(() {});
            controller.setPredictionGain(value);
          },
          onChangeEnd: (value) {
            unawaited(PredictionSettings.saveGain(value));
          },
        ),
        Text(
          '越高前导越长，快速直线更跟手；转角过大时仍会自动缩短。'
          '开启原生层后预测由原生层镜像绘制。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('预测尾迹'),
          value: controller.predictionEnabled,
          onChanged: (value) {
            controller.setPredictionEnabled(value);
            setState(() {});
          },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('端侧自校准'),
          subtitle: Text(
            '预测幅度 ×${controller.predictionTuningLead.toStringAsFixed(2)}'
            ' · 已学习 ${controller.predictionTuningUpdates} 次\n'
            '只在本机根据最近笔迹自动微调，不上传任何数据。',
          ),
          trailing: TextButton(
            onPressed: () async {
              await controller.resetPredictionTuning();
              if (context.mounted) setState(() {});
            },
            child: const Text('重置'),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('调试高亮（洋红）'),
          value: controller.predictionDebug,
          onChanged: (value) {
            controller.togglePredictionDebug();
            setState(() {});
          },
        ),
      ],
    );
  }

  static Color _rgba(int rgba) {
    final alpha = rgba & 0xff;
    return Color((alpha << 24) | ((rgba >> 8) & 0xffffff));
  }
}

/// One pickable shape preset in the asset dialog.
class _ShapeAssetTile extends StatelessWidget {
  const _ShapeAssetTile({
    required this.kind,
    required this.color,
    required this.border,
    required this.onTap,
  });

  final ShapeAssetKind kind;
  final Color color;
  final Color border;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        width: 98,
        height: 80,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: border),
        ),
        child: Column(
          children: <Widget>[
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                child: SizedBox.expand(
                  child: CustomPaint(
                    painter: _ShapeAssetPreviewPainter(
                      kind: kind,
                      color: color,
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                kind.label,
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ShapeAssetPreviewPainter extends CustomPainter {
  const _ShapeAssetPreviewPainter({required this.kind, required this.color});

  final ShapeAssetKind kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final width = math.max(8.0, size.width * 0.82);
    final height = math.max(8.0, size.height * 0.82);
    final aspect = kind == ShapeAssetKind.rectangle ||
            kind == ShapeAssetKind.ellipse
        ? 0.72
        : 1.0;
    final points = shapeAssetPoints(
      kind,
      centerX: 0,
      centerY: 0,
      width: width,
      height: height * aspect,
    );
    if (points.length < 2) return;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(1, -1); // canonical y-up -> screen y-down
    final path = Path()..moveTo(points.first.x, points.first.y);
    for (var index = 1; index < points.length; index += 1) {
      path.lineTo(points[index].x, points[index].y);
    }
    if (kind.closed) path.close();
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true
        ..color = color,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ShapeAssetPreviewPainter oldDelegate) =>
      oldDelegate.kind != kind || oldDelegate.color != color;
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({
    required this.controller,
    required this.tool,
    required this.icon,
    required this.label,
    this.touch = false,
  });

  final ViewerController controller;
  final ViewerTool tool;
  final IconData icon;
  final String label;
  final bool touch;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selected = controller.tool == tool;
    return Tooltip(
      message: label,
      child: IconButton(
        onPressed: () => controller.setTool(tool),
        style: IconButton.styleFrom(
          backgroundColor: selected ? scheme.primaryContainer : null,
          foregroundColor: selected
              ? scheme.onPrimaryContainer
              : scheme.onSurfaceVariant,
          minimumSize: Size.square(touch ? 44 : 36),
        ),
        icon: Icon(icon, size: 20),
      ),
    );
  }
}

class _SyncErrorBanner extends StatelessWidget {
  const _SyncErrorBanner({
    this.bannerKey,
    required this.message,
    required this.onDismiss,
  });

  final GlobalKey? bannerKey;
  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Positioned(
      left: 16,
      right: 16,
      top: 12,
      child: Material(
        key: bannerKey,
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(9),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Row(
            children: [
              Icon(
                Icons.sync_problem_rounded,
                size: 17,
                color: scheme.onErrorContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onErrorContainer,
                    fontSize: 12,
                  ),
                ),
              ),
              IconButton(
                onPressed: onDismiss,
                iconSize: 16,
                color: scheme.onErrorContainer,
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LoadingOverlay extends StatelessWidget {
  const _LoadingOverlay({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.88),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(strokeWidth: 2.4),
            ),
            const SizedBox(height: 12),
            Text(label, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

class _ErrorOverlay extends StatelessWidget {
  const _ErrorOverlay({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Card(
          margin: const EdgeInsets.all(24),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.cloud_off_rounded, size: 32, color: scheme.error),
                const SizedBox(height: 12),
                Text('无法打开文档', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('重试'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
