/// Pure geometry and transforms for text annotations.
///
/// Canonical space is y-up and the text anchor is the top-left corner, so a
/// text box occupies `[x, x + width] x [y - height, y]` before rotation.
library;

import 'dart:math' as math;

import '../model/ink.dart';
import 'coord_transformer.dart';

/// Line box multiplier used by [TextPainter] in the render layer.
const double kTextLineHeight = 1.25;

double textBoxHeight(TextAnnotation text) {
  final lines = text.text.split('\n').length;
  return text.fontSize * kTextLineHeight * math.max(1, lines);
}

double textCenterX(TextAnnotation text) => text.x + text.width / 2;

double textCenterY(TextAnnotation text) => text.y - textBoxHeight(text) / 2;

/// Corners in canonical space, ordered top-left, top-right, bottom-right,
/// bottom-left, followed by the centre. The centre is included so a lasso
/// fully inside a large text box still selects it.
List<Pt> textCorners(TextAnnotation text) {
  final height = textBoxHeight(text);
  final cx = textCenterX(text);
  final cy = textCenterY(text);
  final cos = math.cos(text.rotation);
  final sin = math.sin(text.rotation);
  Pt rotate(double px, double py) {
    final dx = px - cx;
    final dy = py - cy;
    return Pt(cx + dx * cos - dy * sin, cy + dx * sin + dy * cos);
  }

  return <Pt>[
    rotate(text.x, text.y),
    rotate(text.x + text.width, text.y),
    rotate(text.x + text.width, text.y - height),
    rotate(text.x, text.y - height),
    Pt(cx, cy),
  ];
}

/// Axis-aligned canonical bounds of the rotated text box.
List<double> textBBox(TextAnnotation text) {
  var minX = double.infinity;
  var minY = double.infinity;
  var maxX = double.negativeInfinity;
  var maxY = double.negativeInfinity;
  for (final corner in textCorners(text).take(4)) {
    minX = math.min(minX, corner.x);
    minY = math.min(minY, corner.y);
    maxX = math.max(maxX, corner.x);
    maxY = math.max(maxY, corner.y);
  }
  return <double>[minX, minY, maxX, maxY];
}

/// Hit test in canonical space, accounting for rotation.
bool textContains(TextAnnotation text, Pt point, {double padding = 0}) {
  final cx = textCenterX(text);
  final cy = textCenterY(text);
  final cos = math.cos(text.rotation);
  final sin = math.sin(text.rotation);
  final dx = point.x - cx;
  final dy = point.y - cy;
  final localX = cx + dx * cos + dy * sin;
  final localY = cy - dx * sin + dy * cos;
  final height = textBoxHeight(text);
  return localX >= text.x - padding &&
      localX <= text.x + text.width + padding &&
      localY >= text.y - height - padding &&
      localY <= text.y + padding;
}

TextAnnotation translateText(TextAnnotation text, {double dx = 0, double dy = 0}) {
  return text.copyWith(x: text.x + dx, y: text.y + dy);
}

/// Scales the text box and its font around a canonical anchor.
TextAnnotation scaleText(
  TextAnnotation text, {
  required double factor,
  required double centerX,
  required double centerY,
}) {
  final safeFactor = factor.clamp(0.1, 10.0).toDouble();
  return text.copyWith(
    x: centerX + (text.x - centerX) * safeFactor,
    y: centerY + (text.y - centerY) * safeFactor,
    width: (text.width * safeFactor).clamp(8.0, 4000.0),
    fontSize: (text.fontSize * safeFactor).clamp(4.0, 200.0),
  );
}

/// Rotates the text box around a canonical anchor. Positive radians are
/// counter-clockwise in canonical space, matching stroke transforms.
TextAnnotation rotateText(
  TextAnnotation text, {
  required double radians,
  required double centerX,
  required double centerY,
}) {
  final cos = math.cos(radians);
  final sin = math.sin(radians);
  final dx = text.x - centerX;
  final dy = text.y - centerY;
  return text.copyWith(
    x: centerX + dx * cos - dy * sin,
    y: centerY + dx * sin + dy * cos,
    rotation: normalizeRadians(text.rotation + radians),
  );
}

/// Wraps an angle into `(-pi, pi]`.
double normalizeRadians(double radians) {
  if (!radians.isFinite) return 0;
  var value = radians % (2 * math.pi);
  if (value <= -math.pi) value += 2 * math.pi;
  if (value > math.pi) value -= 2 * math.pi;
  return value;
}
