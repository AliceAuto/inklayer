/// PDF tiles + CRDT ink + text + transient strokes for one page.
library;

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../core/geometry/coord_transformer.dart';
import '../core/model/ink.dart';
import '../core/model/laser.dart';
import 'ink_page.dart';
import 'tile_source.dart';

/// Predicted ink is a hint, never a claim: keep it visibly lighter than the
/// committed/active stroke so a correction does not look like a glitch.
const double _predictionAlpha = 0.62;

final Paint _pagePaint = Paint()..color = const ui.Color(0xffffffff);
final Paint _shadowPaint = Paint()..color = const ui.Color(0x26000000);
final Paint _pageBorder = Paint()
  ..style = ui.PaintingStyle.stroke
  ..strokeWidth = 1
  ..color = const ui.Color(0x33000000);
final Paint _tilePaint = Paint()
  ..filterQuality = ui.FilterQuality.high
  ..isAntiAlias = false;

ui.Rect _pageRect(CoordTransformer transformer) {
  final scale = transformer.scale;
  final pan = transformer.pan;
  final display = transformer.displaySize;
  return ui.Rect.fromLTWH(
    pan.x,
    pan.y,
    display.width * scale,
    display.height * scale,
  );
}

/// PDF page, tiles, committed ink and text. This layer is cached by a
/// RepaintBoundary and does not listen to active-stroke notifications.
class PdfBasePainter extends CustomPainter {
  PdfBasePainter({
    required this.transformer,
    required this.tilePage,
    required this.tileSource,
    required this.ink,
    required this.devicePixelRatio,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final CoordTransformer transformer;
  final TilePageInfo tilePage;
  final TileSource tileSource;
  final InkPageModel ink;
  final double devicePixelRatio;

  @override
  void paint(ui.Canvas canvas, Size size) {
    final pageRect = _pageRect(transformer);
    canvas.drawRect(pageRect.shift(const ui.Offset(0, 6)), _shadowPaint);
    canvas.drawRect(pageRect, _pagePaint);
    canvas.drawRect(pageRect.deflate(0.5), _pageBorder);

    canvas.save();
    canvas.clipRect(pageRect);
    for (final tile in tileSource.visibleTiles(
      transformer: transformer,
      page: tilePage,
      viewportWidth: size.width,
      viewportHeight: size.height,
      devicePixelRatio: devicePixelRatio,
    )) {
      final src = ui.Rect.fromLTWH(
        0,
        0,
        tile.image.width.toDouble(),
        tile.image.height.toDouble(),
      );
      final dst = ui.Rect.fromLTWH(tile.left, tile.top, tile.size, tile.size);
      canvas.drawImageRect(tile.image, src, dst, _tilePaint);
    }

    final matrix = transformer.canonicalMatrix();
    canvas.save();
    canvas.transform(_affineMatrix(matrix));
    ink.drawCommitted(canvas);
    canvas.restore();

    _drawTexts(canvas, transformer.scale);
    canvas.restore();
  }

  void _drawTexts(ui.Canvas canvas, double scale) {
    if (ink.texts.isEmpty) return;
    final matrix = transformer.canonicalMatrix();
    final angle = math.atan2(matrix.b, matrix.a);
    for (final text in ink.texts) {
      final topLeft = transformer.canonicalToScreen(text.x, text.y);
      final painter = TextPainter(
        text: TextSpan(
          text: text.text,
          style: TextStyle(
            color: colorFromRgba(text.color),
            fontSize: math.max(1.0, text.fontSize * scale),
            height: 1.25,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: math.max(1.0, text.width * scale));
      canvas.save();
      canvas.translate(topLeft.x, topLeft.y);
      if (angle.abs() > 0.0001) canvas.rotate(angle);
      painter.paint(canvas, ui.Offset.zero);
      canvas.restore();
      painter.dispose();
    }
  }

  @override
  bool shouldRepaint(covariant PdfBasePainter oldDelegate) => true;
}

/// Remote live strokes, predicted tail and the active local stroke. This is
/// the only layer that repaints while the pen is moving.
class InkOverlayPainter extends CustomPainter {
  InkOverlayPainter({
    required this.transformer,
    required this.ink,
    required Listenable repaint,
    this.eraserPosition,
    this.eraserRadiusPx = 0,
    this.lassoPoints = const <Pt>[],
    this.selectedIds = const <String>{},
    this.selectionOffset = const Pt(0, 0),
    this.movingSelection = false,
    this.laserTrails = const <LaserTrail>[],
  }) : super(repaint: repaint);

  final CoordTransformer transformer;
  final InkPageModel ink;
  final Pt? eraserPosition;
  final double eraserRadiusPx;
  final List<Pt> lassoPoints;
  final Set<String> selectedIds;

  /// Canonical translation applied to selected strokes while dragging.
  final Pt selectionOffset;
  final bool movingSelection;
  final List<LaserTrail> laserTrails;

  @override
  void paint(ui.Canvas canvas, Size size) {
    final pageRect = _pageRect(transformer);
    final matrix = transformer.canonicalMatrix();
    canvas.save();
    canvas.clipRect(pageRect);

    for (final stroke in ink.remoteLive.values) {
      canvas.save();
      canvas.transform(_affineMatrix(matrix));
      _drawStroke(canvas, stroke, 0.7);
      canvas.restore();
    }

    _drawLaser(canvas, matrix);

    final predicted = ink.prediction;
    if (predicted != null && predicted.points.length >= 2) {
      canvas.save();
      canvas.transform(_affineMatrix(matrix));
      canvas.drawPath(
        buildStrokePath(predicted.points, predicted.width),
        Paint()
          ..style = PaintingStyle.fill
          ..isAntiAlias = true
          ..color = predicted.debug
              ? const ui.Color(0xffff00ff)
              : colorFromRgba(
                  predicted.color,
                  predicted.tool.alpha *
                      _predictionAlpha *
                      (0.55 + 0.45 * predicted.confidence),
                ),
      );
      canvas.restore();
    }

    final active = ink.active;
    if (active != null && active.points.isNotEmpty) {
      canvas.save();
      canvas.transform(_affineMatrix(matrix));
      final color = colorFromRgba(active.color, active.tool.alpha);
      if (active.points.length == 1) {
        final point = active.points.first;
        canvas.drawCircle(
          ui.Offset(point.x, point.y),
          active.wetDotRadius(point.pressure),
          Paint()
            ..style = PaintingStyle.fill
            ..isAntiAlias = true
            ..color = color,
        );
      } else {
        for (var bucket = 0; bucket < active.wetBucketCount; bucket += 1) {
          canvas.drawPath(
            active.wetPath(bucket),
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = active.wetWidth(bucket)
              ..strokeCap = StrokeCap.round
              ..strokeJoin = StrokeJoin.round
              ..isAntiAlias = true
              ..color = color,
          );
        }
      }
      canvas.restore();
    }

    if (selectedIds.isNotEmpty) {
      canvas.save();
      canvas.transform(_affineMatrix(matrix));
      if (movingSelection) {
        canvas.translate(selectionOffset.x, selectionOffset.y);
        for (final stroke in ink.strokes) {
          if (selectedIds.contains(stroke.id)) {
            _drawStroke(canvas, stroke, 1);
          }
        }
      } else {
        final paint = Paint()
          ..style = PaintingStyle.fill
          ..isAntiAlias = true
          ..color = const ui.Color(0x332563eb);
        for (final stroke in ink.strokes) {
          if (selectedIds.contains(stroke.id)) {
            canvas.drawPath(ink.pathFor(stroke), paint);
          }
        }
      }
      canvas.restore();
    }

    if (lassoPoints.length > 1) {
      final path = ui.Path()
        ..addPolygon(<ui.Offset>[
          for (final point in lassoPoints) ui.Offset(point.x, point.y),
        ], true);
      canvas.drawPath(path, Paint()..color = const ui.Color(0x1a2563eb));
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = const ui.Color(0xcc2563eb),
      );
    }

    final eraser = eraserPosition;
    if (eraser != null && eraserRadiusPx > 0) {
      final center = ui.Offset(eraser.x, eraser.y);
      if (pageRect.contains(center)) {
        canvas.drawCircle(
          center,
          eraserRadiusPx,
          Paint()..color = const ui.Color(0x14dc2626),
        );
        canvas.drawCircle(
          center,
          eraserRadiusPx,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..color = const ui.Color(0xccdc2626),
        );
      }
    }
    canvas.restore();
  }

  void _drawLaser(ui.Canvas canvas, AffineMatrix matrix) {
    if (laserTrails.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final trail in laserTrails) {
      final alpha = trail.alphaAt(now);
      if (alpha <= 0 || trail.points.isEmpty) continue;
      canvas.save();
      canvas.transform(_affineMatrix(matrix));
      final path = ui.Path();
      final first = trail.points.first;
      path.moveTo(first.x, first.y);
      for (var index = 1; index < trail.points.length; index += 1) {
        path.lineTo(trail.points[index].x, trail.points[index].y);
      }
      if (trail.points.length == 1) {
        path.addOval(
          ui.Rect.fromCircle(center: ui.Offset(first.x, first.y), radius: 1.6),
        );
      }
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..isAntiAlias = true
          ..strokeWidth = math.max(6.0, trail.width * 3.4)
          ..color = colorFromRgba(trail.color, 0.16 * alpha)
          ..maskFilter = const ui.MaskFilter.blur(ui.BlurStyle.normal, 4),
      );
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..isAntiAlias = true
          ..strokeWidth = trail.width
          ..color = colorFromRgba(trail.color, alpha),
      );
      canvas.restore();
    }
  }

  void _drawStroke(ui.Canvas canvas, Stroke stroke, double opacity) {
    canvas.drawPath(
      ink.pathFor(stroke),
      Paint()
        ..style = PaintingStyle.fill
        ..isAntiAlias = true
        ..color = colorFromRgba(stroke.color, opacity),
    );
  }

  @override
  bool shouldRepaint(covariant InkOverlayPainter oldDelegate) => true;
}

/// Composite painter retained for tests and non-layered callers.
class PagePainter extends CustomPainter {
  PagePainter({
    required this.transformer,
    required this.tilePage,
    required this.tileSource,
    required this.ink,
    required this.devicePixelRatio,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final CoordTransformer transformer;
  final TilePageInfo tilePage;
  final TileSource tileSource;
  final InkPageModel ink;
  final double devicePixelRatio;

  @override
  void paint(ui.Canvas canvas, Size size) {
    PdfBasePainter(
      transformer: transformer,
      tilePage: tilePage,
      tileSource: tileSource,
      ink: ink,
      devicePixelRatio: devicePixelRatio,
      repaint: const _NeverListenable(),
    ).paint(canvas, size);
    InkOverlayPainter(
      transformer: transformer,
      ink: ink,
      repaint: const _NeverListenable(),
    ).paint(canvas, size);
  }

  @override
  bool shouldRepaint(covariant PagePainter oldDelegate) => true;
}

class _NeverListenable implements Listenable {
  const _NeverListenable();

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

/// Embeds a 2D affine transform in the column-major 4x4 matrix Flutter wants.
Float64List _affineMatrix(AffineMatrix matrix) {
  return Float64List.fromList(<double>[
    matrix.a,
    matrix.b,
    0,
    0,
    matrix.c,
    matrix.d,
    0,
    0,
    0,
    0,
    1,
    0,
    matrix.e,
    matrix.f,
    0,
    1,
  ]);
}
