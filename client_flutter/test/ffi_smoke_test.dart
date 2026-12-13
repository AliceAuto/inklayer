import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';
import 'package:inklayer_flutter/src/rust/api/store.dart';
import 'package:inklayer_flutter/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
  });

  test('FFI store roundtrip', () {
    final store = createStore(docId: 'd' * 64);
    final update = store.insertStroke(
      stroke: StrokeView(
        id: 's1',
        page: 1,
        tool: Tool.pen.code,
        color: 0x111827ff,
        width: 2,
        points: encodePoints(<InkPoint>[
          const InkPoint(x: 10, y: 20, pressure: 0.5, t: 0),
        ]),
        bbox: Float32List.fromList(<double>[9, 19, 11, 21]),
        created: 1,
        author: 'test',
      ),
    );
    expect(update, isNotEmpty);
    expect(store.snapshotPage(page: 1).strokes, hasLength(1));
  });
}
