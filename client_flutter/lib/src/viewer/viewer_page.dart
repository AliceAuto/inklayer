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
import '../core/model/ink.dart';
import '../core/model/pressure_curve.dart';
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
        forceTouchPan: widget.forceTouchPan,
        initialPage: widget.initialPage ?? 1,
        controlRequestId: widget.openRequestId,
        readOnly: widget.readOnly,
      );
      controller.setPredictionGain(await PredictionSettings.loadGain());
      controller.setPressureCurve(await PredictionSettings.loadPressureCurve());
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
      );
      _lastNativeOverlayKey = null;
      setState(() {
        _manifest = manifest;
        _controller = controller;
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
    final key = '1|${matrix.join(',')}|${rect.join(',')}|$color|$width';
    if (key == _lastNativeOverlayKey) return;
    _lastNativeOverlayKey = key;
    unawaited(
      overlay.configure(
        enabled: true,
        matrix: matrix,
        rect: rect,
        color: color,
        width: width,
        pressureExponent: controller.brushes.pressureCurve.exponent,
        pressureGain: controller.brushes.pressureGain,
      ),
    );
  }

  void _syncPageInput() {
    final controller = _controller;
    if (controller == null || _pageFocus.hasFocus) return;
    final text = '${controller.pageIndex}';
    if (_pageInput.text != text) _pageInput.text = text;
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
                    _ToolDock(controller: controller, dockKey: _toolDockKey),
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final name = manifest == null ? '…' : _fileName(manifest!.path);
    final count = controller?.pageCount ?? manifest?.pageCount ?? 0;
    return Container(
      height: 44,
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
          final compact = constraints.maxWidth < 980;
          return Row(
            children: [
              if (onClose != null)
                IconButton(
                  tooltip: '关闭文档',
                  visualDensity: VisualDensity.compact,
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
              Flexible(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const Spacer(),
              if (controller != null) ...[
                IconButton(
                  tooltip: '上一页',
                  visualDensity: VisualDensity.compact,
                  onPressed: controller!.pageIndex > 1
                      ? () => controller!.goToPage(controller!.pageIndex - 1)
                      : null,
                  icon: const Icon(Icons.chevron_left_rounded, size: 20),
                ),
                SizedBox(
                  width: 38,
                  height: 28,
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
                  child: Text(
                    '/ $count',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '下一页',
                  visualDensity: VisualDensity.compact,
                  onPressed: controller!.pageIndex < count
                      ? () => controller!.goToPage(controller!.pageIndex + 1)
                      : null,
                  icon: const Icon(Icons.chevron_right_rounded, size: 20),
                ),
                if (!compact) ...[
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '缩小',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => controller!.zoomBy(1 / 1.25),
                    icon: const Icon(Icons.remove_rounded, size: 18),
                  ),
                  Text(
                    '${(controller!.zoom * 100).round()}%',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '放大',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => controller!.zoomBy(1.25),
                    icon: const Icon(Icons.add_rounded, size: 18),
                  ),
                  TextButton.icon(
                    onPressed: controller!.fitPage,
                    icon: const Icon(Icons.fit_screen_rounded, size: 16),
                    label: const Text('适应'),
                  ),
                  IconButton(
                    tooltip: '页面缩略图',
                    visualDensity: VisualDensity.compact,
                    onPressed: manifest == null
                        ? null
                        : () => _showPageOverview(
                            context,
                            controller!,
                            manifest!,
                          ),
                    icon: const Icon(Icons.grid_view_rounded, size: 18),
                  ),
                ],
                PopupMenuButton<String>(
                  enabled: !exporting && onExportPng != null,
                  tooltip: '导出当前页',
                  onSelected: (value) {
                    if (value == 'png') {
                      onExportPng?.call();
                    } else if (value == 'svg') {
                      onExportSvg?.call();
                    }
                  },
                  itemBuilder: (context) => const <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'png',
                      child: Text('导出 PNG（含笔迹）'),
                    ),
                    PopupMenuItem<String>(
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
                      : const Icon(Icons.download_rounded, size: 18),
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
  late final ScrollController _scrollController;

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final width = MediaQuery.sizeOf(context).width.clamp(280.0, 760.0);
      final available = width - 64;
      final columns = (available / 162.0).ceil().clamp(1, 20);
      final row = (widget.controller.pageIndex - 1) ~/ columns;
      final target = (row * 202.0).clamp(
        0.0,
        _scrollController.position.maxScrollExtent,
      );
      _scrollController.jumpTo(target);
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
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
    final width = MediaQuery.sizeOf(context).width;
    return AlertDialog(
      title: const Text('页面'),
      contentPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      content: SizedBox(
        width: width.clamp(280.0, 760.0) - 64,
        height: 540,
        child: GridView.builder(
          controller: _scrollController,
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
    if (compact) {
      return Tooltip(
        message: label,
        child: Container(
          width: 24,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            shape: BoxShape.circle,
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.8),
            ),
          ),
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
        ),
      );
    }
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 9),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.8)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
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
      child: Container(
        height: 24,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.8),
          ),
        ),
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
        child: Container(
          width: 24,
          height: 24,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            shape: BoxShape.circle,
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.8),
            ),
          ),
          child: Icon(icon, size: 13, color: color),
        ),
      );
    }
    return Tooltip(
      message: tooltip,
      child: Container(
        height: 24,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.8),
          ),
        ),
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
  const _ToolDock({required this.controller, this.dockKey});

  final ViewerController controller;
  final GlobalKey? dockKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: EdgeInsets.only(
          bottom: 16 + MediaQuery.paddingOf(context).bottom,
        ),
        child: Listener(
          behavior: HitTestBehavior.opaque,
          child: Container(
            key: dockKey,
            padding: const EdgeInsets.all(5),
            decoration: BoxDecoration(
              color: scheme.surface.withValues(alpha: 0.96),
              borderRadius: BorderRadius.circular(13),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.8),
              ),
              boxShadow: [
                BoxShadow(
                  color: scheme.shadow.withValues(alpha: 0.12),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 2,
              children: [
                _ToolButton(
                  controller: controller,
                  tool: ViewerTool.pen,
                  icon: Icons.edit_rounded,
                  label: '钢笔 (P)',
                ),
                _ToolButton(
                  controller: controller,
                  tool: ViewerTool.highlighter,
                  icon: Icons.border_color_rounded,
                  label: '荧光笔 (H)',
                ),
                _ToolButton(
                  controller: controller,
                  tool: ViewerTool.marker,
                  icon: Icons.brush_rounded,
                  label: '马克笔 (M)',
                ),
                _ToolButton(
                  controller: controller,
                  tool: ViewerTool.shape,
                  icon: Icons.category_rounded,
                  label: '形状 (S)',
                ),
                _ToolButton(
                  controller: controller,
                  tool: ViewerTool.laser,
                  icon: Icons.flare_rounded,
                  label: '激光 (G)',
                ),
                _ToolButton(
                  controller: controller,
                  tool: ViewerTool.eraser,
                  icon: Icons.cleaning_services_rounded,
                  label: '橡皮 (E)',
                ),
                _ToolButton(
                  controller: controller,
                  tool: ViewerTool.lasso,
                  icon: Icons.highlight_alt_rounded,
                  label: '套索 (L)',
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
                    visualDensity: VisualDensity.compact,
                  ),
                  icon: const Icon(Icons.text_fields_rounded, size: 20),
                ),
                Container(
                  width: 1,
                  height: 24,
                  margin: const EdgeInsets.symmetric(horizontal: 4),
                  color: scheme.outlineVariant,
                ),
                IconButton(
                  tooltip: '撤销 (Ctrl+Z)',
                  onPressed: controller.canUndo ? controller.undo : null,
                  icon: const Icon(Icons.undo_rounded, size: 20),
                ),
                if (controller.hasSelection)
                  IconButton(
                    tooltip: '复制选中 (Ctrl+D)',
                    onPressed: controller.duplicateSelection,
                    icon: const Icon(Icons.copy_all_rounded, size: 20),
                  ),
                if (controller.hasSelection)
                  IconButton(
                    tooltip: '缩小选中',
                    onPressed: () => controller.scaleSelection(0.9),
                    icon: const Icon(Icons.zoom_out_rounded, size: 20),
                  ),
                if (controller.hasSelection)
                  IconButton(
                    tooltip: '放大选中',
                    onPressed: () => controller.scaleSelection(1.1),
                    icon: const Icon(Icons.zoom_in_rounded, size: 20),
                  ),
                if (controller.hasSelection)
                  IconButton(
                    tooltip: '顺时针旋转 90°',
                    onPressed: () => controller.rotateSelection(-math.pi / 2),
                    icon: const Icon(Icons.rotate_right_rounded, size: 20),
                  ),
                if (controller.hasSelection)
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
                                    color: _rgba(color),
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
                if (controller.hasSelection)
                  IconButton(
                    tooltip: '删除选中 (Delete)',
                    onPressed: controller.deleteSelection,
                    icon: const Icon(Icons.delete_outline_rounded, size: 20),
                  ),
                if (controller.hasSelection)
                  IconButton(
                    tooltip: '取消选择 (Esc)',
                    onPressed: controller.clearSelection,
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                IconButton(
                  tooltip: controller.predictionEnabled ? '笔迹预测：开' : '笔迹预测：关',
                  onPressed: () => controller.setPredictionEnabled(
                    !controller.predictionEnabled,
                  ),
                  icon: const Icon(Icons.auto_fix_high_rounded, size: 19),
                  color: controller.predictionEnabled
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                ),
                IconButton(
                  tooltip: '画笔设置',
                  onPressed: () => _showBrushDialog(context, controller),
                  icon: const Icon(Icons.tune_rounded, size: 20),
                ),
              ],
            ),
          ),
        ),
      ),
    );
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
                      if (tool == ViewerTool.pen || tool == ViewerTool.shape)
                        _pressureCurveControls(context, controller, setState),
                      if (!kIsWeb &&
                          defaultTargetPlatform == TargetPlatform.android &&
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

  static Widget _pressureCurveControls(
    BuildContext context,
    ViewerController controller,
    StateSetter setState,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 24),
        Text(
          '压感曲线',
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        SegmentedButton<PressureCurve>(
          showSelectedIcon: false,
          segments: const <ButtonSegment<PressureCurve>>[
            ButtonSegment<PressureCurve>(
              value: PressureCurve.soft,
              label: Text('柔和'),
            ),
            ButtonSegment<PressureCurve>(
              value: PressureCurve.linear,
              label: Text('线性'),
            ),
            ButtonSegment<PressureCurve>(
              value: PressureCurve.firm,
              label: Text('硬朗'),
            ),
          ],
          selected: <PressureCurve>{controller.brushes.pressureCurve},
          onSelectionChanged: (selection) {
            final curve = selection.first;
            setState(() {});
            controller.setPressureCurve(curve);
            unawaited(PredictionSettings.savePressureCurve(curve));
          },
        ),
        const SizedBox(height: 8),
        Text('压感力度 ${controller.brushes.pressureGain.toStringAsFixed(2)}×'),
        Slider(
          value: controller.brushes.pressureGain,
          min: 0.5,
          max: 2.0,
          divisions: 30,
          onChanged: (value) {
            setState(() {});
            controller.setPressureGain(value);
          },
          onChangeEnd: (value) {
            unawaited(PredictionSettings.savePressureGain(value));
          },
        ),
        Text(
          '力度越大，轻压和重压的粗细差越明显；1.00× 为线性。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 4),
        Text(
          '柔和更容易出粗线；硬朗需要更大力气，适合精细书写。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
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

class _ToolButton extends StatelessWidget {
  const _ToolButton({
    required this.controller,
    required this.tool,
    required this.icon,
    required this.label,
  });

  final ViewerController controller;
  final ViewerTool tool;
  final IconData icon;
  final String label;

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
          visualDensity: VisualDensity.compact,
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
