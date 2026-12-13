import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';
import 'package:inklayer_flutter/src/core/sync/wire.dart';

void main() {
  group('wire frames', () {
    test('round-trips a frame and lays out the header', () {
      final payload = Uint8List.fromList(<int>[1, 2, 3, 4]);
      final bytes = encodeFrame(FrameType.UPDATE, payload, seq: 7, flags: 2);
      expect(bytes.length, FRAME_HEADER_SIZE + 4);
      expect(bytes[0], FRAME_MAGIC[0]);
      expect(bytes[1], FRAME_MAGIC[1]);
      expect(bytes[2], FRAME_VERSION);
      expect(bytes[3], FrameType.UPDATE);
      final view = ByteData.sublistView(bytes);
      expect(view.getUint16(4, Endian.big), 2);
      expect(view.getUint16(6, Endian.big), 0);
      expect(view.getUint32(8, Endian.big), 4);
      expect(view.getUint32(12, Endian.big), 7);
      expect(bytes.sublist(16), <int>[1, 2, 3, 4]);

      final decoded = decodeFrame(bytes);
      expect(decoded.type, FrameType.UPDATE);
      expect(decoded.flags, 2);
      expect(decoded.seq, 7);
      expect(decoded.payload, <int>[1, 2, 3, 4]);
    });

    test('ignores trailing bytes after the declared payload', () {
      final bytes = encodeFrame(FrameType.ACK, Uint8List.fromList(<int>[9, 8]));
      final padded = Uint8List(bytes.length + 2)
        ..setRange(0, bytes.length, bytes)
        ..[bytes.length] = 0xaa;
      final decoded = decodeFrame(padded);
      expect(decoded.payload, <int>[9, 8]);
    });

    test('rejects malformed headers', () {
      expect(
        () => decodeFrame(Uint8List(FRAME_HEADER_SIZE - 1)),
        throwsA(isA<FrameError>()),
      );

      final good = encodeFrame(FrameType.PING, Uint8List(0));
      final badMagic = Uint8List.fromList(good)..[0] = 0;
      expect(() => decodeFrame(badMagic), throwsA(isA<FrameError>()));

      final badVersion = Uint8List.fromList(good)..[2] = 2;
      expect(() => decodeFrame(badVersion), throwsA(isA<FrameError>()));

      final badReserved = Uint8List.fromList(good);
      ByteData.sublistView(badReserved).setUint16(6, 1, Endian.big);
      expect(() => decodeFrame(badReserved), throwsA(isA<FrameError>()));

      final tooLarge = Uint8List.fromList(good);
      ByteData.sublistView(tooLarge)
          .setUint32(8, MAX_PAYLOAD_BYTES + 1, Endian.big);
      expect(() => decodeFrame(tooLarge), throwsA(isA<FrameError>()));

      final truncated = Uint8List(FRAME_HEADER_SIZE + 2);
      final view = ByteData.sublistView(truncated)
        ..setUint8(0, FRAME_MAGIC[0])
        ..setUint8(1, FRAME_MAGIC[1])
        ..setUint8(2, FRAME_VERSION)
        ..setUint8(3, FrameType.UPDATE)
        ..setUint32(8, 4, Endian.big);
      expect(view.getUint32(8, Endian.big), 4);
      expect(() => decodeFrame(truncated), throwsA(isA<FrameError>()));
    });

    test('rejects oversized payloads', () {
      expect(MAX_PAYLOAD_BYTES, 8 * 1024 * 1024);
      expect(
        () => encodeFrame(FrameType.UPDATE, Uint8List(MAX_PAYLOAD_BYTES + 1)),
        throwsA(isA<FrameError>()),
      );
    });
  });

  group('HELLO', () {
    test('encodes raw uuid/doc fields at the server offsets (68 bytes)', () {
      final docId = Uint8List(32)..fillRange(0, 32, 0xaa);
      final clientId = Uint8List.fromList(
        List<int>.generate(16, (index) => index),
      );
      final payload = encodeHello(
        HelloPayload(
          docId: docId,
          clientId: clientId,
          stateVector: Uint8List(0),
          name: 'iPad',
        ),
      );
      expect(payload.length, 68);
      final view = ByteData.sublistView(payload);
      expect(payload[0], 0);
      expect(payload[1], 1);
      expect(view.getUint16(2, Endian.big), 0x0100);
      expect(payload[4], 0);
      expect(payload[19], 15);
      expect(payload.sublist(20, 52), List<int>.filled(32, 0xaa));
      expect(view.getUint32(52, Endian.big), 0);
      expect(view.getUint32(56, Endian.big), 0);
      expect(payload[60], 0);
      expect(payload[61], 0x7);
      expect(view.getUint16(62, Endian.big), 4);
      expect(utf8String(payload.sublist(64)), 'iPad');
    });

    test('round-trips through decodeHello', () {
      final payload = encodeHello(
        HelloPayload(
          docId: Uint8List(32)..fillRange(0, 32, 0x22),
          clientId: Uint8List(16)..fillRange(0, 16, 0x33),
          stateVector: Uint8List.fromList(<int>[1, 2, 3]),
          name: 'android',
          lastAckServerSeq: 9,
          deviceKind: DeviceKind.android,
          caps: Caps.zstd | Caps.liveInk,
        ),
      );
      final hello = decodeHello(payload);
      expect(hello.docId, List<int>.filled(32, 0x22));
      expect(hello.clientId, List<int>.filled(16, 0x33));
      expect(hello.stateVector, <int>[1, 2, 3]);
      expect(hello.name, 'android');
      expect(hello.clientBuild, 0x0100);
      expect(hello.lastAckServerSeq, 9);
      expect(hello.deviceKind, DeviceKind.android);
      expect(hello.caps, Caps.zstd | Caps.liveInk);
    });
  });

  group('server payloads', () {
    test('WELCOME matches the server layout and trailer', () {
      final payload = encodeWelcome(
        WelcomePayload(
          epoch: 3,
          serverSeq: 42,
          serverTimeMs: 1700000000000,
          pageCount: 12,
          syncMode: 1,
          caps: 7,
          inkRev: 8,
          pdfSize: 123456,
          stateVector: Uint8List.fromList(<int>[4, 5]),
          serverVersion: '1.0.0',
        ),
      );
      expect(payload.length, 49);
      final view = ByteData.sublistView(payload);
      expect(view.getUint32(0, Endian.big), 3);
      expect(view.getUint32(4, Endian.big), 42);
      expect(view.getUint64(8, Endian.big), 1700000000000);
      expect(view.getUint16(16, Endian.big), 12);
      expect(payload[18], 1);
      expect(payload[19], 7);
      expect(view.getUint32(20, Endian.big), 8);
      expect(view.getUint64(24, Endian.big), 123456);
      expect(view.getUint32(32, Endian.big), 2);
      expect(view.getUint16(38, Endian.big), 5);
      expect(view.getUint32(45, Endian.big), 0);

      final welcome = decodeWelcome(payload);
      expect(welcome.epoch, 3);
      expect(welcome.serverSeq, 42);
      expect(welcome.serverTimeMs, 1700000000000);
      expect(welcome.pageCount, 12);
      expect(welcome.syncMode, 1);
      expect(welcome.caps, 7);
      expect(welcome.inkRev, 8);
      expect(welcome.pdfSize, 123456);
      expect(welcome.stateVector, <int>[4, 5]);
      expect(welcome.serverVersion, '1.0.0');
    });

    test('ACK round-trips', () {
      final payload = encodeAck(
        const AckPayload(
          ackedSeq: 11,
          serverSeq: 12,
          epoch: 2,
          status: 1,
          message: 'ok',
        ),
      );
      final ack = decodeAck(payload);
      expect(ack.ackedSeq, 11);
      expect(ack.serverSeq, 12);
      expect(ack.epoch, 2);
      expect(ack.status, 1);
      expect(ack.message, 'ok');
    });

    test('DOC_EVENT round-trips, including UPDATE_AVAILABLE = 9', () {
      expect(DocEventKind.UPDATE_AVAILABLE, 9);
      final payload = encodeDocEvent(
        const DocEventPayload(
          epoch: 5,
          kind: DocEventKind.UPDATE_AVAILABLE,
          pageCount: 3,
          pdfSize: 999,
          inkRev: 1234567890123,
          message: 'update',
        ),
      );
      final event = decodeDocEvent(payload);
      expect(event.epoch, 5);
      expect(event.kind, 9);
      expect(event.pageCount, 3);
      expect(event.pdfSize, 999);
      expect(event.inkRev, 1234567890123);
      expect(event.message, 'update');
    });

    test('ERROR round-trips with protocol error codes', () {
      final payload = encodeError(
        const ErrorPayload(
          code: ErrorCode.E_DOC_NOT_FOUND,
          refSeq: 7,
          message: 'nope',
        ),
      );
      final error = decodeError(payload);
      expect(error.code, 1001);
      expect(error.refSeq, 7);
      expect(error.message, 'nope');
      expect(ErrorCode.E_PROTO, 1000);
      expect(ErrorCode.E_INTERNAL, 1999);
    });
  });

  group('INK_LIVE', () {
    test('matches the exact server layout', () {
      const points = <InkPoint>[
        InkPoint(x: 1.5, y: 2.5, pressure: 0.5, t: 0),
        InkPoint(x: 3.5, y: 4.5, pressure: 1, t: 16),
      ];
      final payload = encodeInkLive(
        InkLivePayload(
          strokeId: Uint8List(16),
          page: 3,
          tool: Tool.highlighter.code,
          width: 12.5,
          color: 0xffd400ff,
          points: points,
          isFinal: true,
        ),
      );
      expect(payload.length, 28 + points.length * 12);
      final view = ByteData.sublistView(payload);
      expect(view.getUint16(16, Endian.big), 3);
      expect(view.getUint16(18, Endian.big), 2);
      expect(payload[20], 1);
      expect(payload[21], 1);
      expect(view.getUint16(22, Endian.big), 12500);
      expect(view.getUint32(24, Endian.big), 0xffd400ff);
      expect(view.getFloat32(28, Endian.little), 1.5);
      expect(view.getFloat32(32, Endian.little), 2.5);
      expect(view.getUint16(36, Endian.little), 32768);
      expect(view.getUint16(38, Endian.little), 0);
      expect(view.getFloat32(40, Endian.little), 3.5);
      expect(view.getFloat32(44, Endian.little), 4.5);
      expect(view.getUint16(48, Endian.little), 65535);
      expect(view.getUint16(50, Endian.little), 16);
    });

    test('round-trips through decodeInkLive', () {
      final strokeId = Uint8List(16)..fillRange(0, 16, 0x44);
      final payload = encodeInkLive(
        InkLivePayload(
          strokeId: strokeId,
          page: 1,
          tool: Tool.pen.code,
          width: 2.25,
          color: 0x111827ff,
          points: const <InkPoint>[
            InkPoint(x: 0, y: 0, pressure: 1, t: 0),
            InkPoint(x: 10, y: 20, pressure: 0.25, t: 33),
          ],
          isFinal: true,
          cancelled: true,
        ),
      );
      final live = decodeInkLive(payload);
      expect(live.strokeId, List<int>.filled(16, 0x44));
      expect(live.page, 1);
      expect(live.tool, Tool.pen.code);
      expect(live.width, 2.25);
      expect(live.color, 0x111827ff);
      expect(live.isFinal, isTrue);
      expect(live.cancelled, isTrue);
      expect(live.points.length, 2);
      expect(live.points[1].x, closeTo(10, 1e-6));
      expect(live.points[1].pressure, closeTo(0.25, 1e-4));
      expect(live.points[1].t, 33);
    });

    test('rounds and clamps the width field', () {
      Uint8List encode(double width) => encodeInkLive(
        InkLivePayload(
          strokeId: Uint8List(16),
          page: 0,
          tool: 0,
          width: width,
          color: 0,
          points: const <InkPoint>[],
        ),
      );
      expect(
        ByteData.sublistView(encode(1e300)).getUint16(22, Endian.big),
        65535,
      );
      expect(
        ByteData.sublistView(encode(double.nan)).getUint16(22, Endian.big),
        0,
      );
      expect(
        ByteData.sublistView(encode(0.12345)).getUint16(22, Endian.big),
        123,
      );
    });

    test('validates id length, point count and payload size', () {
      expect(
        () => encodeInkLive(
          InkLivePayload(
            strokeId: Uint8List(15),
            page: 0,
            tool: 0,
            width: 1,
            color: 0,
            points: const <InkPoint>[],
          ),
        ),
        throwsA(isA<FrameError>()),
      );
      expect(
        () => encodeInkLive(
          InkLivePayload(
            strokeId: Uint8List(16),
            page: 0,
            tool: 0,
            width: 1,
            color: 0,
            points: List<InkPoint>.filled(
              4097,
              const InkPoint(x: 0, y: 0, pressure: 1, t: 0),
            ),
          ),
        ),
        throwsA(isA<FrameError>()),
      );
      expect(() => decodeInkLive(Uint8List(27)), throwsA(isA<FrameError>()));
      final valid = encodeInkLive(
        InkLivePayload(
          strokeId: Uint8List(16),
          page: 0,
          tool: 0,
          width: 1,
          color: 0,
          points: const <InkPoint>[],
        ),
      );
      final truncated = Uint8List(valid.length - 1)
        ..setRange(0, valid.length - 1, valid);
      expect(() => decodeInkLive(truncated), throwsA(isA<FrameError>()));
    });
  });

  group('helpers', () {
    test('blob payload prefixes a u32 length', () {
      final payload = blobPayload(<int>[1, 2, 3]);
      expect(payload.length, 7);
      expect(ByteData.sublistView(payload).getUint32(0, Endian.big), 3);
      expect(parseBlobPayload(payload), <int>[1, 2, 3]);
      expect(parseBlobPayload(payload).length, 3);
    });

    test('string payload prefixes a u16 length and handles UTF-8', () {
      final payload = encodeString('墨迹');
      expect(payload.length, 2 + 6);
      expect(ByteData.sublistView(payload).getUint16(0, Endian.big), 6);
      expect(decodeString(payload), '墨迹');
    });

    test('keeps PING as eight bytes', () {
      final payload = encodePing(1234);
      expect(payload.length, 8);
      expect(ByteData.sublistView(payload).getUint64(0, Endian.big), 1234);
    });
  });
}

String utf8String(List<int> bytes) => utf8.decode(bytes);
