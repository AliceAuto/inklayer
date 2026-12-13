import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

Stroke stroke(String id, {int page = 1}) {
  final points = <InkPoint>[
    const InkPoint(x: 0, y: 0, pressure: 0.5, t: 0),
    const InkPoint(x: 10, y: 10, pressure: 1, t: 12),
  ];
  return Stroke(
    id: id,
    page: page,
    tool: Tool.pen,
    color: 0x112233ff,
    width: 2,
    points: points,
    bbox: bboxOf(points, 2),
    created: 1,
    author: 'test',
  );
}

void main() {
  group('stroke model', () {
    test('exposes tool codes, alpha and default width/color', () {
      expect(Tool.pen.code, 0);
      expect(Tool.highlighter.code, 1);
      expect(Tool.marker.code, 2);
      expect(Tool.pen.alpha, 1);
      expect(Tool.highlighter.alpha, closeTo(0.32, 1e-9));
      expect(Tool.marker.alpha, closeTo(0.85, 1e-9));
      expect(TOOL_WIDTH[Tool.pen], 2.2);
      expect(TOOL_WIDTH[Tool.highlighter], 14);
      expect(TOOL_WIDTH[Tool.marker], 4.5);
      expect(TOOL_COLOR[Tool.pen], 0x111827ff);
      expect(TOOL_COLOR[Tool.highlighter], 0xffd400ff);
      expect(TOOL_COLOR[Tool.marker], 0x2563ebff);
      expect(toolFromCode(1), Tool.highlighter);
      expect(toolFromCode(2), Tool.marker);
      expect(toolFromCode(99), Tool.pen);
    });

    test('round-trips 12-byte little-endian points', () {
      final encoded = encodePoints(stroke('a').points);
      expect(encoded.length, 24);
      final decoded = decodePoints(encoded);
      expect(decoded.length, 2);
      expect(decoded[0].x, closeTo(0, 1e-6));
      expect(decoded[0].y, closeTo(0, 1e-6));
      expect(decoded[0].pressure, closeTo(0.5, 1e-4));
      expect(decoded[0].t, 0);
      expect(decoded[1].x, closeTo(10, 1e-6));
      expect(decoded[1].y, closeTo(10, 1e-6));
      expect(decoded[1].pressure, closeTo(1, 1e-4));
      expect(decoded[1].t, 12);
    });

    test('encodes pressure and time with the u16 range', () {
      final encoded = encodePoints(const <InkPoint>[
        InkPoint(x: 1, y: 2, pressure: 1.5, t: -4),
        InkPoint(x: 3, y: 4, pressure: -0.5, t: 70000),
      ]);
      final view = ByteData.sublistView(encoded);
      expect(view.getUint16(8, Endian.little), 65535);
      expect(view.getUint16(10, Endian.little), 0);
      expect(view.getUint16(20, Endian.little), 0);
      expect(view.getUint16(22, Endian.little), 65535);
      final decoded = decodePoints(encoded);
      expect(decoded[0].pressure, 1);
      expect(decoded[0].t, 0);
      expect(decoded[1].pressure, 0);
      expect(decoded[1].t, 65535);
    });

    test('clamps extreme and non-finite pressure without throwing', () {
      final encoded = encodePoints(<InkPoint>[
        const InkPoint(x: 0, y: 0, pressure: 1e300, t: 0),
        const InkPoint(x: 1, y: 1, pressure: double.nan, t: 1),
      ]);
      final view = ByteData.sublistView(encoded);
      expect(view.getUint16(8, Endian.little), 65535);
      expect(view.getUint16(20, Endian.little), 0);
    });

    test('decodes trailing partial bytes as a shorter point list', () {
      final encoded = Uint8List(13);
      final view = ByteData.sublistView(encoded);
      view.setFloat32(0, 6, Endian.little);
      view.setFloat32(4, 7, Endian.little);
      expect(encodePoints(const <InkPoint>[]), isEmpty);
      final decoded = decodePoints(encoded);
      expect(decoded.length, 1);
      expect(decoded[0].x, 6);
      expect(decoded[0].y, 7);
      expect(decoded[0].pressure, 0);
    });

    test('inflates the bbox by stroke width', () {
      final bbox = bboxOf(stroke('a').points, 4);
      expect(bbox.length, 4);
      expect(bbox[0], closeTo(-3, 1e-9));
      expect(bbox[1], closeTo(-3, 1e-9));
      expect(bbox[2], closeTo(13, 1e-9));
      expect(bbox[3], closeTo(13, 1e-9));
      expect(bboxOf(const <InkPoint>[], 4), <double>[0, 0, 0, 0]);
      expect(
        bboxOf(const <InkPoint>[
          InkPoint(x: double.nan, y: 0, pressure: 1, t: 0),
        ], 4),
        <double>[0, 0, 0, 0],
      );
    });

    test('converts strokes to and from CRDT values', () {
      final original = stroke('a', page: 3);
      final value = toStrokeValue(original);
      expect(value.tool, Tool.pen.code);
      expect(value.page, 3);
      expect(value.points.length, 24);
      expect(isStrokeValue(value), isTrue);

      final decoded = decodeStroke('a', value);
      expect(decoded, isNotNull);
      expect(decoded!.id, 'a');
      expect(decoded.page, 3);
      expect(decoded.tool, Tool.pen);
      expect(decoded.color, original.color);
      expect(decoded.width, original.width);
      expect(decoded.created, original.created);
      expect(decoded.author, original.author);
      expect(decoded.bbox, original.bbox);
      expect(decoded.points.length, 2);
      expect(decoded.points[1].x, closeTo(10, 1e-6));
    });

    test('decodes strokes from plain maps', () {
      final original = stroke('map');
      final value = <Object?, Object?>{
        'page': original.page,
        'tool': Tool.marker.code,
        'color': original.color,
        'width': original.width,
        'points': encodePoints(original.points),
        'bbox': <Object?>[original.bbox[0], original.bbox[1], 2, 3],
        'created': original.created,
        'author': original.author,
      };
      expect(isStrokeValue(value), isTrue);
      final decoded = decodeStroke('map', value);
      expect(decoded, isNotNull);
      expect(decoded!.tool, Tool.marker);
      expect(decoded.bbox, <double>[original.bbox[0], original.bbox[1], 2, 3]);

      expect(decodeStroke('x', <Object?, Object?>{'page': 1}), isNull);
      expect(decodeStroke('x', 'not a map'), isNull);
      expect(
        decodeStroke('x', <Object?, Object?>{
          'page': 1,
          'tool': 0,
          'color': 0,
          'width': 1,
          'points': Uint8List(0),
          'bbox': <Object?>[0, 0, 1],
          'created': 0,
          'author': 'a',
        }),
        isNull,
      );
    });

    test('converts text annotations to and from CRDT values', () {
      final text = TextAnnotation(
        id: 't',
        page: 2,
        x: 10,
        y: 20,
        width: 100,
        fontSize: 14,
        color: 0x111827ff,
        text: 'hello',
        created: 5,
        author: 'me',
      );
      final value = toTextValue(text);
      expect(value.font, 14);
      expect(isTextValue(value), isTrue);
      final decoded = decodeText('t', value);
      expect(decoded, isNotNull);
      expect(decoded!.id, 't');
      expect(decoded.page, 2);
      expect(decoded.fontSize, 14);
      expect(decoded.text, 'hello');
      expect(decoded.created, 5);
      expect(decoded.author, 'me');

      final fromMap = decodeText('m', <Object?, Object?>{
        'page': 1,
        'x': 1,
        'y': 2,
        'width': 3,
        'font': 12,
        'color': 0xff,
        'text': 'map',
      });
      expect(fromMap, isNotNull);
      expect(fromMap!.created, 0);
      expect(fromMap.author, '');
      expect(decodeText('bad', <Object?, Object?>{'text': 1}), isNull);
      expect(decodeText('bad', null), isNull);
    });
  });
}
