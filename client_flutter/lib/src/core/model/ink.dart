/// Shared stroke model. Wire/CRDT encoding mirrors `server/src/crdt/schema.rs`.
library;

// Protocol constants mirror the upstream TypeScript names.
// ignore_for_file: constant_identifier_names

import 'dart:typed_data';

/// Drawing tools understood by the wire protocol and the PDF baker.
enum Tool {
  pen(0, 1.0),
  highlighter(1, 0.32),
  marker(2, 0.85);

  const Tool(this.code, this.alpha);

  /// Stable wire/CRDT tool code.
  final int code;

  /// Default opacity multiplier for the tool.
  final double alpha;
}

/// Default stroke width in PDF points, per tool.
const Map<Tool, double> TOOL_WIDTH = <Tool, double>{
  Tool.pen: 2.2,
  Tool.highlighter: 14,
  Tool.marker: 4.5,
};

/// Default stroke color as `0xRRGGBBAA`, per tool.
const Map<Tool, int> TOOL_COLOR = <Tool, int>{
  Tool.pen: 0x111827ff,
  Tool.highlighter: 0xffd400ff,
  Tool.marker: 0x2563ebff,
};

/// Maps a wire/CRDT tool code to a [Tool], defaulting to pen.
Tool toolFromCode(int code) {
  if (code == Tool.highlighter.code) return Tool.highlighter;
  if (code == Tool.marker.code) return Tool.marker;
  return Tool.pen;
}

/// One sample of a stroke in canonical PDF user space.
class InkPoint {
  const InkPoint({
    required this.x,
    required this.y,
    required this.pressure,
    required this.t,
  });

  /// Canonical PDF user-space x (pt), origin CropBox lower-left.
  final double x;

  /// Canonical PDF user-space y (pt).
  final double y;

  /// Normalized pressure 0..1.
  final double pressure;

  /// Milliseconds since stroke start, 0..65535.
  final int t;

  InkPoint copyWith({double? x, double? y, double? pressure, int? t}) {
    return InkPoint(
      x: x ?? this.x,
      y: y ?? this.y,
      pressure: pressure ?? this.pressure,
      t: t ?? this.t,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is InkPoint &&
        other.x == x &&
        other.y == y &&
        other.pressure == pressure &&
        other.t == t;
  }

  @override
  int get hashCode => Object.hash(x, y, pressure, t);

  @override
  String toString() => 'InkPoint(x: $x, y: $y, pressure: $pressure, t: $t)';
}

/// Canonical bounding box `[minX, minY, maxX, maxY]` in PDF points.
typedef Bbox = List<double>;

/// A finished stroke in canonical PDF user space.
class Stroke {
  Stroke({
    required this.id,
    required this.page,
    required this.tool,
    required this.color,
    required this.width,
    required this.points,
    required this.bbox,
    required this.created,
    required this.author,
  });

  final String id;

  final int page;

  final Tool tool;

  final int color;

  final double width;

  final List<InkPoint> points;

  final Bbox bbox;

  final int created;

  final String author;
}

/// A text annotation; [x]/[y] are the canonical top-left corner.
class TextAnnotation {
  TextAnnotation({
    required this.id,
    required this.page,
    required this.x,
    required this.y,
    required this.width,
    required this.fontSize,
    required this.color,
    required this.text,
    required this.created,
    required this.author,
    this.rotation = 0,
  });

  final String id;

  final int page;

  final double x;

  final double y;

  final double width;

  final double fontSize;

  final int color;

  final String text;

  final int created;

  final String author;

  /// Object rotation in canonical radians, counter-clockwise around the text
  /// box centre. Older records decode to 0.
  final double rotation;

  TextAnnotation copyWith({
    double? x,
    double? y,
    double? width,
    double? fontSize,
    int? color,
    String? text,
    double? rotation,
  }) {
    return TextAnnotation(
      id: id,
      page: page,
      x: x ?? this.x,
      y: y ?? this.y,
      width: width ?? this.width,
      fontSize: fontSize ?? this.fontSize,
      color: color ?? this.color,
      text: text ?? this.text,
      created: created,
      author: author,
      rotation: rotation ?? this.rotation,
    );
  }
}

/// Shape stored in the Yjs `texts` map (plain JSON-compatible value).
class TextValue {
  const TextValue({
    required this.page,
    required this.x,
    required this.y,
    required this.width,
    required this.font,
    required this.color,
    required this.text,
    required this.created,
    required this.author,
    this.rot = 0,
  });

  final int page;

  final double x;

  final double y;

  final double width;

  /// Font size in PDF points; serialized as `font`.
  final double font;

  final int color;

  final String text;

  final int created;

  final String author;

  /// Object rotation in canonical radians; serialized as `rot`.
  final double rot;
}

/// Shape stored in the Yjs `strokes` map (plain JSON-compatible value).
class StrokeValue {
  const StrokeValue({
    required this.page,
    required this.tool,
    required this.color,
    required this.width,
    required this.points,
    required this.bbox,
    required this.created,
    required this.author,
  });

  final int page;

  final int tool;

  final int color;

  final double width;

  /// 12-byte little-endian samples; see [encodePoints].
  final Uint8List points;

  final List<double> bbox;

  final int created;

  final String author;
}

/// Bytes per encoded point sample: `x:f32le, y:f32le, pressure:u16le, t:u16le`.
const int POINT_BYTES = 12;

/// 65535, the full-scale value for normalized pressure.
const int _U16_MAX = 65535;

/// `Math.round` semantics: halves round toward +∞, then clamp to u16.
int _clampU16(num value) {
  if (!value.isFinite) return 0;
  final rounded = (value + 0.5).floorToDouble();
  if (rounded <= 0) return 0;
  if (rounded >= _U16_MAX) return _U16_MAX;
  return rounded.toInt();
}

/// Encodes points into the 12-byte little-endian CRDT layout.
Uint8List encodePoints(List<InkPoint> points) {
  final out = Uint8List(points.length * POINT_BYTES);
  final view = ByteData.sublistView(out);
  for (var index = 0; index < points.length; index += 1) {
    final point = points[index];
    final offset = index * POINT_BYTES;
    view.setFloat32(offset, point.x, Endian.little);
    view.setFloat32(offset + 4, point.y, Endian.little);
    view.setUint16(
      offset + 8,
      _clampU16(point.pressure * _U16_MAX),
      Endian.little,
    );
    view.setUint16(offset + 10, _clampU16(point.t), Endian.little);
  }
  return out;
}

/// Decodes the 12-byte little-endian CRDT point layout.
List<InkPoint> decodePoints(Uint8List bytes) {
  final view = ByteData.sublistView(bytes);
  final count = bytes.length ~/ POINT_BYTES;
  final points = <InkPoint>[];
  for (var index = 0; index < count; index += 1) {
    final offset = index * POINT_BYTES;
    points.add(
      InkPoint(
        x: view.getFloat32(offset, Endian.little),
        y: view.getFloat32(offset + 4, Endian.little),
        pressure: view.getUint16(offset + 8, Endian.little) / _U16_MAX,
        t: view.getUint16(offset + 10, Endian.little),
      ),
    );
  }
  return points;
}

/// Bounding box of [points] inflated by half the stroke width plus 1 pt.
///
/// Returns `[0, 0, 0, 0]` for an empty (or entirely non-finite) point set.
Bbox bboxOf(List<InkPoint> points, double widthPt) {
  var minX = double.infinity;
  var minY = double.infinity;
  var maxX = double.negativeInfinity;
  var maxY = double.negativeInfinity;
  for (final point in points) {
    minX = _min(minX, point.x);
    minY = _min(minY, point.y);
    maxX = _max(maxX, point.x);
    maxY = _max(maxY, point.y);
  }
  if (!minX.isFinite) return <double>[0, 0, 0, 0];
  final pad = widthPt / 2 + 1;
  return <double>[minX - pad, minY - pad, maxX + pad, maxY + pad];
}

double _min(double a, double b) {
  if (a.isNaN || b.isNaN) return double.nan;
  return a < b ? a : b;
}

double _max(double a, double b) {
  if (a.isNaN || b.isNaN) return double.nan;
  return a > b ? a : b;
}

/// Structural check for a CRDT `strokes` map value.
bool isStrokeValue(Object? value) => _strokeValueFrom(value) != null;

/// Structural check for a CRDT `texts` map value.
bool isTextValue(Object? value) => _textValueFrom(value) != null;

StrokeValue? _strokeValueFrom(Object? value) {
  if (value is StrokeValue) return value;
  if (value is! Map) return null;
  final page = value['page'];
  final tool = value['tool'];
  final color = value['color'];
  final width = value['width'];
  final points = value['points'];
  final bbox = value['bbox'];
  final created = value['created'];
  final author = value['author'];
  if (page is! num ||
      tool is! num ||
      color is! num ||
      width is! num ||
      points is! Uint8List ||
      bbox is! List ||
      created is! num ||
      author is! String) {
    return null;
  }
  final bboxValues = <double>[];
  for (final entry in bbox) {
    if (entry is! num) return null;
    bboxValues.add(entry.toDouble());
  }
  return StrokeValue(
    page: page.toInt(),
    tool: tool.toInt(),
    color: color.toInt(),
    width: width.toDouble(),
    points: points,
    bbox: bboxValues,
    created: created.toInt(),
    author: author,
  );
}

TextValue? _textValueFrom(Object? value) {
  if (value is TextValue) return value;
  if (value is! Map) return null;
  final text = value['text'];
  if (text is! String) return null;
  final page = _finiteNumber(value['page']);
  final x = _finiteNumber(value['x']);
  final y = _finiteNumber(value['y']);
  final width = _finiteNumber(value['width']);
  final font = _finiteNumber(value['font']);
  final color = _finiteNumber(value['color']);
  if (page == null ||
      x == null ||
      y == null ||
      width == null ||
      font == null ||
      color == null) {
    return null;
  }
  final created = _finiteNumber(value['created']) ?? 0;
  final author = value['author'] is String ? value['author'] as String : '';
  final rot = _finiteNumber(value['rot']) ?? 0;
  return TextValue(
    page: page.toInt(),
    x: x.toDouble(),
    y: y.toDouble(),
    width: width.toDouble(),
    font: font.toDouble(),
    color: color.toInt(),
    text: text,
    created: created.toInt(),
    author: author,
    rot: rot.toDouble(),
  );
}

double? _finiteNumber(Object? value) {
  return value is num && value.isFinite ? value.toDouble() : null;
}

/// Decodes a CRDT `strokes` map value into a [Stroke], or `null` when invalid.
Stroke? decodeStroke(String id, Object? value) {
  final strokeValue = _strokeValueFrom(value);
  if (strokeValue == null) return null;
  final bbox = strokeValue.bbox;
  if (bbox.length < 4) return null;
  return Stroke(
    id: id,
    page: strokeValue.page,
    tool: toolFromCode(strokeValue.tool),
    color: strokeValue.color,
    width: strokeValue.width,
    points: decodePoints(strokeValue.points),
    bbox: <double>[bbox[0], bbox[1], bbox[2], bbox[3]],
    created: strokeValue.created,
    author: strokeValue.author,
  );
}

/// Converts a [Stroke] into its CRDT map value.
StrokeValue toStrokeValue(Stroke stroke) {
  return StrokeValue(
    page: stroke.page,
    tool: stroke.tool.code,
    color: stroke.color,
    width: stroke.width,
    points: encodePoints(stroke.points),
    bbox: List<double>.from(stroke.bbox),
    created: stroke.created,
    author: stroke.author,
  );
}

/// Decodes a CRDT `texts` map value into a [TextAnnotation], or `null`.
///
/// `font` becomes [TextAnnotation.fontSize], while missing `created`/`author`
/// default.
TextAnnotation? decodeText(String id, Object? value) {
  final textValue = _textValueFrom(value);
  if (textValue == null) return null;
  return TextAnnotation(
    id: id,
    page: textValue.page,
    x: textValue.x,
    y: textValue.y,
    width: textValue.width,
    fontSize: textValue.font,
    color: textValue.color,
    text: textValue.text,
    created: textValue.created,
    author: textValue.author,
    rotation: textValue.rot,
  );
}

/// Converts a [TextAnnotation] into its CRDT map value.
TextValue toTextValue(TextAnnotation text) {
  return TextValue(
    page: text.page,
    x: text.x,
    y: text.y,
    width: text.width,
    font: text.fontSize,
    color: text.color,
    text: text.text,
    created: text.created,
    author: text.author,
    rot: text.rotation,
  );
}
