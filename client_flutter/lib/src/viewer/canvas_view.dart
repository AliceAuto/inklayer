/// Flutter surface for the PDF page and ink input.
library;

import 'package:flutter/widgets.dart';

import '../core/geometry/coord_transformer.dart';
import '../render/page_painter.dart';
import 'viewer_controller.dart';

class InkCanvasView extends StatefulWidget {
  const InkCanvasView({super.key, required this.controller});

  final ViewerController controller;

  @override
  State<InkCanvasView> createState() => _InkCanvasViewState();
}

class _InkCanvasViewState extends State<InkCanvasView> {
  final GlobalKey _canvasKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          controller.attachViewport(size, dpr);
        });
        final tileSource = controller.tileSource;
        final basePainter = tileSource == null
            ? null
            : PdfBasePainter(
                transformer: controller.transformer,
                tilePage: controller.tilePage,
                tileSource: tileSource,
                ink: controller.ink,
                devicePixelRatio: dpr,
                repaint: Listenable.merge(<Listenable>[
                  controller.viewportRevision,
                  controller.ink.committedRevision,
                  tileSource.revision,
                ]),
              );
        final overlayPainter = tileSource == null
            ? null
            : InkOverlayPainter(
                transformer: controller.transformer,
                ink: controller.ink,
                repaint: Listenable.merge(<Listenable>[
                  controller,
                  controller.ink,
                ]),
                eraserPosition: controller.eraserHover,
                eraserRadiusPx: controller.eraserRadiusPx,
                lassoPoints: controller.lassoPoints,
                selectedIds: controller.selectedIds,
                selectedTextIds: controller.selectedTextIds,
                selectionOffset: controller.selectionOffset,
                movingSelection: controller.movingSelection,
                selectionPreview: controller.selectionPreview,
                transformingSelection: controller.transformingSelection,
                selectionBox: controller.selectionBox,
                laserTrails: controller.laserTrails,
              );
        return Listener(
          key: _canvasKey,
          behavior: HitTestBehavior.opaque,
          onPointerDown: controller.onPointerDown,
          onPointerMove: controller.onPointerMove,
          onPointerUp: controller.onPointerUp,
          onPointerCancel: controller.onPointerCancel,
          onPointerSignal: controller.onPointerSignal,
          child: MouseRegion(
            cursor: _cursorFor(controller.tool),
            onHover: (event) => controller.updateEraserHover(
              Pt(event.localPosition.dx, event.localPosition.dy),
            ),
            onExit: (_) => controller.clearEraserHover(),
            child: ClipRect(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (basePainter != null)
                    RepaintBoundary(child: CustomPaint(painter: basePainter)),
                  if (overlayPainter != null)
                    RepaintBoundary(
                      child: CustomPaint(painter: overlayPainter),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  MouseCursor _cursorFor(ViewerTool tool) {
    return switch (tool) {
      ViewerTool.eraser => SystemMouseCursors.precise,
      ViewerTool.pen ||
      ViewerTool.highlighter ||
      ViewerTool.marker ||
      ViewerTool.shape ||
      ViewerTool.laser ||
      ViewerTool.lasso => SystemMouseCursors.precise,
    };
  }
}
