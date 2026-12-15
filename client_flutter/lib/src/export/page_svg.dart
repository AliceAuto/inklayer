/// Builds a portable SVG for one page: optional raster page background plus
/// vector ink outlines. Coordinates are display-space (top-left origin).
library;

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../core/geometry/coord_transformer.dart';
import '../core/geometry/stroke_outline.dart';
import '../core/model/ink.dart';

String buildPageSvg({
  required CoordTransformer transformer,
  required List<Stroke> strokes,
  required List<TextAnnotation> texts,
  Uint8List? backgroundPng,
}) {
  final size = transformer.displaySize;
  final width = size.width;
  final height = size.height;
  final buffer = StringBuffer()
    ..writeln(
      '<svg xmlns="http://www.w3.org/2000/svg" '
      'xmlns:xlink="http://www.w3.org/1999/xlink" '
      'width="${_n(width)}" height="${_n(height)}" '
      'viewBox="0 0 ${_n(width)} ${_n(height)}">',
    )
    ..writeln('<rect width="100%" height="100%" fill="#ffffff"/>');
  if (backgroundPng != null && backgroundPng.isNotEmpty) {
    final encoded = base64Encode(backgroundPng);
    buffer.writeln(
      '<image x="0" y="0" width="${_n(width)}" height="${_n(height)}" '
      'preserveAspectRatio="none" '
      'xlink:href="data:image/png;base64,$encoded"/>',
    );
  }
  for (final stroke in strokes) {
    final polygon = strokeOutline(stroke.points, stroke.width);
    if (polygon.isEmpty) continue;
    final path = StringBuffer();
    for (var index = 0; index < polygon.length; index += 1) {
      final screen = transformer.canonicalToScreen(
        polygon[index].x,
        polygon[index].y,
      );
      path.write(index == 0 ? 'M' : 'L');
      path.write('${_n(screen.x)} ${_n(screen.y)}');
    }
    path.write('Z');
    final rgb = (stroke.color >> 8) & 0xffffff;
    final alpha = ((stroke.color & 0xff) / 255) * stroke.tool.alpha;
    buffer.writeln(
      '<path d="$path" fill="#${rgb.toRadixString(16).padLeft(6, '0')}" '
      'fill-opacity="${_n(alpha.clamp(0, 1))}"/>',
    );
  }
  final matrix = transformer.canonicalMatrix();
  final pageAngle = math.atan2(matrix.b, matrix.a);
  for (final text in texts) {
    final screen = transformer.canonicalToScreen(text.x, text.y);
    final rgb = (text.color >> 8) & 0xffffff;
    final alpha = (text.color & 0xff) / 255;
    final baseline = screen.y + text.fontSize * 0.92;
    final rotation = (pageAngle - text.rotation) * 180 / math.pi;
    final transform = rotation.abs() > 0.001
        ? ' transform="rotate(${_n(rotation)} ${_n(screen.x)} ${_n(screen.y)})"'
        : '';
    buffer.writeln(
      '<text x="${_n(screen.x)}" y="${_n(baseline)}" '
      'font-size="${_n(text.fontSize)}" '
      'font-family="sans-serif" '
      '$transform'
      'fill="#${rgb.toRadixString(16).padLeft(6, '0')}" '
      'fill-opacity="${_n(alpha.clamp(0, 1))}">'
      '${const HtmlEscape().convert(text.text)}</text>',
    );
  }
  buffer.writeln('</svg>');
  return buffer.toString();
}

String _n(num value) {
  if (!value.isFinite) return '0';
  final fixed = value.toStringAsFixed(3);
  if (!fixed.contains('.')) return fixed;
  final trimmed = fixed
      .replaceFirst(RegExp(r'0+$'), '')
      .replaceFirst(RegExp(r'\.$'), '');
  return trimmed == '-0' ? '0' : trimmed;
}
