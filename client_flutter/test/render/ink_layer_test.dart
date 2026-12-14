import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';
import 'package:inklayer_flutter/src/render/ink_page.dart';

void main() {
  test('active stroke does not dirty the committed PDF layer', () {
    final ink = InkPageModel();
    addTearDown(ink.dispose);
    final revision = ink.committedRevision.value;

    final active = ActiveInk(
      id: 'stroke',
      tool: Tool.pen,
      color: 0x111827ff,
      width: 2.2,
      startedAt: 0,
    );
    ink.setActive(active);
    active.addPoint(const InkPoint(x: 1, y: 1, pressure: 0.5, t: 0));
    ink.touchActive();
    ink.setPrediction(
      PredictedInk(
        points: const <InkPoint>[
          InkPoint(x: 1, y: 1, pressure: 0.5, t: 0),
          InkPoint(x: 2, y: 1, pressure: 0.5, t: 8),
        ],
        tool: Tool.pen,
        color: 0x111827ff,
        width: 2.2,
      ),
    );

    expect(ink.committedRevision.value, revision);

    ink.replaceSnapshot(const <Stroke>[], const <TextAnnotation>[]);
    expect(ink.committedRevision.value, revision + 1);
  });

  test('active outline path is reused until a new sample arrives', () {
    final active = ActiveInk(
      id: 'stroke',
      tool: Tool.pen,
      color: 0x111827ff,
      width: 2.2,
      startedAt: 0,
    );
    active.addPoint(const InkPoint(x: 1, y: 1, pressure: 0.5, t: 0));
    active.addPoint(const InkPoint(x: 4, y: 4, pressure: 0.5, t: 8));

    final first = active.buildPath();
    expect(identical(active.buildPath(), first), isTrue);

    active.addPoint(const InkPoint(x: 8, y: 6, pressure: 0.5, t: 16));
    expect(identical(active.buildPath(), first), isFalse);
  });
}
