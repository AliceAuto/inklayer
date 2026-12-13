import 'dart:io';
import 'dart:ui';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/api/api_client.dart';
import 'package:inklayer_flutter/src/rust/frb_generated.dart';
import 'package:inklayer_flutter/src/sync/sync_controller.dart';
import 'package:inklayer_flutter/src/viewer/viewer_controller.dart';

const bool _enabled = bool.fromEnvironment('INKLAYER_INTEGRATION');
const String _server = String.fromEnvironment(
  'INKLAYER_DEV_SERVER',
  defaultValue: 'http://127.0.0.1:7801',
);
const String _token = String.fromEnvironment(
  'INKLAYER_DEV_TOKEN',
  defaultValue: 'dev',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    HttpOverrides.global = null;
    await RustLib.init();
  });

  test(
    'viewer draws, syncs, erases and undoes against the real server',
    skip: !_enabled,
    () async {
      final api = ApiClient(baseUrl: _server, token: _token);
      final docs = await api.listDocs();
      final doc = docs.firstWhere(
        (candidate) => candidate.fileName == 'clean-contact.pdf',
        orElse: () => docs.first,
      );
      final manifest = await api.manifest(doc.docId);
      final controller = await ViewerController.open(
        api: api,
        manifest: manifest,
        docId: doc.docId,
        author: 'flutter-integration',
        serverUrl: _server,
        token: _token,
        deviceKind: 1,
        forceTouchPan: true,
      );
      final peer = await ViewerController.open(
        api: api,
        manifest: manifest,
        docId: doc.docId,
        author: 'flutter-integration-peer',
        serverUrl: _server,
        token: _token,
        deviceKind: 1,
      );
      addTearDown(peer.dispose);
      addTearDown(controller.dispose);
      controller.attachViewport(const Size(1000, 700), 1);
      controller.setPredictionEnabled(true);

      // Floating chrome must win over the canvas even if a platform delivers
      // a duplicate stylus event: the guard rejects it before ink starts.
      controller.setPointerGuard((position) => position.dy < 100);
      controller.onPointerDown(
        const PointerDownEvent(
          position: Offset(50, 50),
          kind: PointerDeviceKind.stylus,
          pointer: 90,
        ),
      );
      expect(controller.ink.active, isNull);
      controller.onPointerUp(
        const PointerUpEvent(
          position: Offset(50, 50),
          kind: PointerDeviceKind.stylus,
          pointer: 90,
        ),
      );
      controller.setPointerGuard(null);
      for (var attempt = 0; attempt < 50; attempt += 1) {
        if (controller.status == SyncStatus.live) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(controller.status, SyncStatus.live);
      for (var attempt = 0; attempt < 50; attempt += 1) {
        if (peer.status == SyncStatus.live) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(peer.status, SyncStatus.live);

      // Two-finger pinch changes the viewport scale.
      final pinchScale = controller.transformer.scale;
      controller.onPointerDown(
        PointerDownEvent(
          position: const Offset(420, 360),
          kind: PointerDeviceKind.touch,
          pointer: 11,
        ),
      );
      controller.onPointerDown(
        PointerDownEvent(
          position: const Offset(620, 360),
          kind: PointerDeviceKind.touch,
          pointer: 12,
        ),
      );
      controller.onPointerMove(
        PointerMoveEvent(
          position: const Offset(370, 360),
          delta: const Offset(-50, 0),
          kind: PointerDeviceKind.touch,
          pointer: 11,
        ),
      );
      controller.onPointerMove(
        PointerMoveEvent(
          position: const Offset(670, 360),
          delta: const Offset(50, 0),
          kind: PointerDeviceKind.touch,
          pointer: 12,
        ),
      );
      expect(controller.transformer.scale, greaterThan(pinchScale));
      controller.onPointerUp(
        PointerUpEvent(
          position: const Offset(370, 360),
          kind: PointerDeviceKind.touch,
          pointer: 11,
        ),
      );
      controller.onPointerUp(
        PointerUpEvent(
          position: const Offset(670, 360),
          kind: PointerDeviceKind.touch,
          pointer: 12,
        ),
      );
      controller.fitPage();

      // Tablet policy: one finger pans, never draws.
      final touchPanBefore = controller.transformer.pan;
      final strokeCountBefore = controller.ink.strokes.length;
      controller.onPointerDown(
        PointerDownEvent(
          position: const Offset(520, 360),
          kind: PointerDeviceKind.touch,
          pointer: 31,
        ),
      );
      controller.onPointerMove(
        PointerMoveEvent(
          position: const Offset(620, 420),
          delta: const Offset(100, 60),
          kind: PointerDeviceKind.touch,
          pointer: 31,
        ),
      );
      controller.onPointerUp(
        PointerUpEvent(
          position: const Offset(620, 420),
          kind: PointerDeviceKind.touch,
          pointer: 31,
        ),
      );
      expect(controller.transformer.pan.x, isNot(touchPanBefore.x));
      expect(controller.ink.strokes.length, strokeCountBefore);
      controller.fitPage();

      // Right-button drag pans without drawing.
      final panBefore = controller.transformer.pan;
      controller.onPointerDown(
        PointerDownEvent(
          position: const Offset(520, 360),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
          pointer: 21,
        ),
      );
      controller.onPointerMove(
        PointerMoveEvent(
          position: const Offset(580, 400),
          delta: const Offset(60, 40),
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
          pointer: 21,
        ),
      );
      controller.onPointerUp(
        PointerUpEvent(
          position: const Offset(580, 400),
          kind: PointerDeviceKind.mouse,
          pointer: 21,
        ),
      );
      expect(controller.transformer.pan.x, isNot(panBefore.x));
      controller.fitPage();

      final start = const Offset(520, 360);
      final down = PointerDownEvent(
        position: start,
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
        pointer: 1,
        timeStamp: Duration.zero,
      );
      controller.onPointerDown(down);
      for (var index = 1; index <= 12; index += 1) {
        final position = start + Offset(index * 8.0, index * 2.0);
        controller.onPointerMove(
          PointerMoveEvent(
            position: position,
            delta: const Offset(8, 2),
            kind: PointerDeviceKind.mouse,
            buttons: kPrimaryMouseButton,
            pointer: 1,
            timeStamp: Duration(milliseconds: index * 8),
          ),
        );
        if (index == 4) {
          expect(
            controller.ink.prediction,
            isNotNull,
            reason: 'fast pen movement should expose a render-only tail',
          );
        }
      }
      controller.onPointerUp(
        PointerUpEvent(
          position: start + const Offset(96, 24),
          kind: PointerDeviceKind.mouse,
          pointer: 1,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(controller.ink.prediction, isNull);
      expect(controller.ink.strokes, isNotEmpty);
      final stroke = controller.ink.strokes.last;
      expect(stroke.author, 'flutter-integration');
      // One down sample plus twelve real moves. The two render-only
      // predicted points must never be committed to the CRDT.
      expect(stroke.points, hasLength(13));

      // The second replica receives the committed stroke over the server.
      for (var attempt = 0; attempt < 30; attempt += 1) {
        if (peer.ink.strokes.any((candidate) => candidate.id == stroke.id)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        peer.ink.strokes.any((candidate) => candidate.id == stroke.id),
        isTrue,
      );

      // Erase the stroke using its on-screen position.
      final screen = controller.transformer.canonicalToScreen(
        stroke.points[stroke.points.length ~/ 2].x,
        stroke.points[stroke.points.length ~/ 2].y,
      );
      controller.setTool(ViewerTool.eraser);
      controller.onPointerDown(
        PointerDownEvent(
          position: Offset(screen.x, screen.y),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
          pointer: 2,
        ),
      );
      controller.onPointerUp(
        PointerUpEvent(
          position: Offset(screen.x, screen.y),
          kind: PointerDeviceKind.mouse,
          pointer: 2,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        controller.ink.strokes.any((candidate) => candidate.id == stroke.id),
        isFalse,
      );

      // Undo restores the tombstoned stroke.
      controller.undo();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        controller.ink.strokes.any((candidate) => candidate.id == stroke.id),
        isTrue,
      );

      // Leave the document clean: erase it again without restoring.
      controller.setTool(ViewerTool.eraser);
      controller.onPointerDown(
        PointerDownEvent(
          position: Offset(screen.x, screen.y),
          kind: PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
          pointer: 3,
        ),
      );
      controller.onPointerUp(
        PointerUpEvent(
          position: Offset(screen.x, screen.y),
          kind: PointerDeviceKind.mouse,
          pointer: 3,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));

      // Text annotations use the same CRDT update path and must reach peers.
      controller.insertText(
        text: 'integration note',
        x: 100,
        y: 240,
        fontSize: 14,
      );
      for (var attempt = 0; attempt < 30; attempt += 1) {
        if (controller.ink.texts.any(
          (text) => text.text == 'integration note',
        )) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        controller.ink.texts.any((text) => text.text == 'integration note'),
        isTrue,
      );
      final inserted = controller.ink.texts.firstWhere(
        (text) => text.text == 'integration note',
      );
      controller.updateText(inserted, text: 'edited note', fontSize: 20);
      for (var attempt = 0; attempt < 30; attempt += 1) {
        if (controller.ink.texts.any((text) => text.text == 'edited note')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        controller.ink.texts.any((text) => text.text == 'edited note'),
        isTrue,
      );
      for (var attempt = 0; attempt < 30; attempt += 1) {
        if (peer.ink.texts.any((text) => text.text == 'edited note')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(peer.ink.texts.any((text) => text.text == 'edited note'), isTrue);
      controller.undo();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        controller.ink.texts.any((text) => text.text == 'integration note'),
        isTrue,
      );
      expect(
        controller.ink.texts.any((text) => text.text == 'edited note'),
        isFalse,
      );
      controller.undo();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        controller.ink.texts.any((text) => text.text == 'integration note'),
        isFalse,
      );

      controller.zoomBy(1.25);
      expect(controller.zoom, greaterThan(0));
      expect(controller.transformer.page.crop, hasLength(4));
      controller.fitPage();
      expect(controller.transformer.scale, greaterThan(0));
    },
  );
  test('control request opens an exact PDF page', skip: !_enabled, () async {
    final api = ApiClient(baseUrl: _server, token: _token);
    final docs = await api.listDocs();
    final multiPage = docs.where((doc) => doc.pageCount > 1).firstOrNull;
    if (multiPage == null) return;
    final manifest = await api.manifest(multiPage.docId);
    final controller = await ViewerController.open(
      api: api,
      manifest: manifest,
      docId: multiPage.docId,
      author: 'flutter-page-test',
      serverUrl: _server,
      token: _token,
      deviceKind: 1,
      initialPage: 3,
    );
    addTearDown(controller.dispose);
    controller.attachViewport(const Size(1000, 700), 1);
    expect(controller.pageIndex, 3);
    expect(controller.transformer.page.index, 3);
    controller.goToPage(5);
    expect(controller.pageIndex, 5);
    expect(controller.transformer.page.index, 5);
    controller.goToPage(99);
    expect(controller.pageIndex, multiPage.pageCount);
    expect(controller.transformer.page.index, multiPage.pageCount);
  });
}
