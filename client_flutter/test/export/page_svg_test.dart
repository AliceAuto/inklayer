import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';
import 'package:inklayer_flutter/src/export/page_svg.dart';

void main() {
  test('builds an SVG with background, vector stroke and escaped text', () {
    final box = PageBox(
      index: 1,
      crop: const <double>[0, 0, 100, 50],
      rotation: Rotation.r0,
    );
    final stroke = Stroke(
      id: 's1',
      page: 1,
      tool: Tool.pen,
      color: 0x112233ff,
      width: 2,
      points: const <InkPoint>[
        InkPoint(x: 10, y: 10, pressure: 1, t: 0),
        InkPoint(x: 40, y: 20, pressure: 1, t: 20),
      ],
      bbox: const <double>[9, 9, 41, 21],
      created: 1,
      author: 'tester',
    );
    final text = TextAnnotation(
      id: 't1',
      page: 1,
      x: 5,
      y: 30,
      width: 60,
      fontSize: 10,
      color: 0x000000ff,
      text: 'a & b < c',
      created: 1,
      author: 'tester',
    );

    final svg = buildPageSvg(
      transformer: CoordTransformer(box),
      strokes: <Stroke>[stroke],
      texts: <TextAnnotation>[text],
      backgroundPng: Uint8List.fromList(<int>[1, 2, 3]),
    );

    expect(svg, contains('viewBox="0 0 100 50"'));
    expect(svg, contains('data:image/png;base64,AQID'));
    expect(svg, contains('<path d="M'));
    expect(svg, contains('fill="#112233"'));
    expect(svg, contains('a &amp; b &lt; c'));
    expect(svg, endsWith('</svg>\n'));
  });

  test('omits the background image when none is supplied', () {
    final box = PageBox(
      index: 1,
      crop: const <double>[0, 0, 10, 10],
      rotation: Rotation.r0,
    );
    final svg = buildPageSvg(
      transformer: CoordTransformer(box),
      strokes: const <Stroke>[],
      texts: const <TextAnnotation>[],
    );
    expect(svg, isNot(contains('<image')));
    expect(svg, contains('fill="#ffffff"'));
  });
}
