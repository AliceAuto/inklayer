import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/geometry/text_transform.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';

TextAnnotation _text({double rotation = 0}) => TextAnnotation(
  id: 't',
  page: 1,
  x: 100,
  y: 200,
  width: 80,
  fontSize: 20,
  color: 0x111827ff,
  text: 'hello',
  created: 0,
  author: 'a',
  rotation: rotation,
);

void main() {
  test('box height follows line count and line height', () {
    final single = _text();
    expect(textBoxHeight(single), closeTo(25, 1e-9));
    final multi = single.copyWith(text: 'a\nb\nc');
    expect(textBoxHeight(multi), closeTo(75, 1e-9));
    expect(textCenterY(multi), closeTo(200 - 37.5, 1e-9));
  });

  test('hit test accepts unrotated box and rejects outside points', () {
    final text = _text();
    expect(textContains(text, const Pt(140, 187.5)), isTrue);
    expect(textContains(text, const Pt(101, 199)), isTrue);
    expect(textContains(text, const Pt(99, 199)), isFalse);
    expect(textContains(text, const Pt(140, 203)), isFalse);
    expect(textContains(text, const Pt(140, 174)), isFalse);
  });

  test('hit test follows rotation around the box centre', () {
    final text = _text(rotation: math.pi / 2);
    expect(textContains(text, const Pt(140, 187.5)), isTrue);
    // Original top-left is outside the rotated box.
    expect(textContains(text, const Pt(100, 200)), isFalse);
    // The rotated top-left corner is now at (127.5, 147.5).
    expect(textContains(text, const Pt(127.5, 147.5), padding: 0.1), isTrue);
  });

  test('rotated bbox wraps the text box', () {
    final text = _text(rotation: math.pi / 2);
    final box = textBBox(text);
    expect(box[0], closeTo(127.5, 1e-6));
    expect(box[1], closeTo(147.5, 1e-6));
    expect(box[2], closeTo(152.5, 1e-6));
    expect(box[3], closeTo(227.5, 1e-6));
  });

  test('corners include the centre for lasso containment', () {
    final corners = textCorners(_text());
    expect(corners, hasLength(5));
    expect(corners.last, const Pt(140, 187.5));
  });

  test('rotation moves the anchor around the centre and accumulates angle', () {
    final text = rotateText(
      _text(),
      radians: math.pi / 2,
      centerX: 140,
      centerY: 187.5,
    );
    expect(text.x, closeTo(127.5, 1e-9));
    expect(text.y, closeTo(147.5, 1e-9));
    expect(text.rotation, closeTo(math.pi / 2, 1e-9));
    // Rotating back restores the original anchor and angle.
    final back = rotateText(
      text,
      radians: -math.pi / 2,
      centerX: 140,
      centerY: 187.5,
    );
    expect(back.x, closeTo(100, 1e-9));
    expect(back.y, closeTo(200, 1e-9));
    expect(back.rotation.abs(), lessThan(1e-9));
  });

  test('scale scales font, width and anchor around the centre', () {
    final text = scaleText(
      _text(),
      factor: 2,
      centerX: 140,
      centerY: 187.5,
    );
    expect(text.x, closeTo(60, 1e-9));
    expect(text.y, closeTo(212.5, 1e-9));
    expect(text.width, closeTo(160, 1e-9));
    expect(text.fontSize, closeTo(40, 1e-9));
    // The box centre stays fixed.
    expect(textCenterX(text), closeTo(140, 1e-9));
    expect(textCenterY(text), closeTo(187.5, 1e-9));
  });

  test('decodeText reads rot and defaults missing rot to zero', () {
    final withRotation = decodeText('t', <Object?, Object?>{
      'page': 1,
      'x': 1,
      'y': 2,
      'width': 3,
      'font': 12,
      'color': 0xff,
      'text': 'map',
      'rot': 0.75,
    });
    expect(withRotation, isNotNull);
    expect(withRotation!.rotation, closeTo(0.75, 1e-9));
    expect(toTextValue(withRotation).rot, closeTo(0.75, 1e-9));

    final legacy = decodeText('t', <Object?, Object?>{
      'page': 1,
      'x': 1,
      'y': 2,
      'width': 3,
      'font': 12,
      'color': 0xff,
      'text': 'map',
    });
    expect(legacy, isNotNull);
    expect(legacy!.rotation, 0);
  });
}
