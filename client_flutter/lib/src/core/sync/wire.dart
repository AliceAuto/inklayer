/// `inklayer.v1` binary frame codec (client side).
///
/// Mirrors `contracts/protocol.json` and `client/src/sync/frames.ts`; keep byte
/// layouts in sync. All multi-byte integers are big-endian.
library;

// Protocol constants mirror the upstream TypeScript/protocol names.
// ignore_for_file: constant_identifier_names

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../model/ink.dart';

/// Frame magic bytes (`IK`).
const List<int> FRAME_MAGIC = <int>[0x49, 0x4b];

/// Wire protocol version.
const int FRAME_VERSION = 1;

/// Fixed frame header size in bytes.
const int FRAME_HEADER_SIZE = 16;

/// Largest accepted payload, matching the server's 8 MiB cap.
const int MAX_PAYLOAD_BYTES = 8 * 1024 * 1024;

/// Frame type tags from `contracts/protocol.json`.
abstract final class FrameType {
  static const int HELLO = 0x01;
  static const int WELCOME = 0x02;
  static const int SYNC_STEP1 = 0x03;
  static const int SYNC_STEP2 = 0x04;
  static const int UPDATE = 0x05;
  static const int AWARENESS = 0x06;
  static const int INK_LIVE = 0x07;
  static const int ACK = 0x08;
  static const int DOC_EVENT = 0x09;
  static const int PING = 0x0a;
  static const int PONG = 0x0b;
  static const int ERROR = 0x0c;
  static const int FLUSH_HINT = 0x0d;
}

/// Header flag bits.
abstract final class FrameFlags {
  static const int ZSTD = 1 << 0;
  static const int ACK_REQUIRED = 1 << 1;
  static const int FULL_RESYNC = 1 << 2;
  static const int EPOCH_SENSITIVE = 1 << 3;
}

/// `DOC_EVENT` kinds.
abstract final class DocEventKind {
  static const int EXTERNAL_MODIFIED = 0;
  static const int ANNOTS_RESTORED = 1;
  static const int GEOMETRY_CHANGED = 2;
  static const int FILE_MISSING = 3;
  static const int FILE_REACQUIRED = 4;
  static const int BAKE_COMPLETED = 5;
  static const int ENCRYPTED_QUARANTINED = 6;
  static const int REPLICA_DETECTED = 7;
  static const int COMPACTED = 8;

  /// Present in `contracts/protocol.json` and in the server
  /// (`doc_event::UPDATE_AVAILABLE`), but missing from the TS `frames.ts`
  /// mirror. Kept here so the Dart client handles it.
  static const int UPDATE_AVAILABLE = 9;
}

/// `ERROR` payload codes.
abstract final class ErrorCode {
  static const int E_PROTO = 1000;
  static const int E_DOC_NOT_FOUND = 1001;
  static const int E_EPOCH_STALE = 1002;
  static const int E_PAYLOAD_TOO_LARGE = 1003;
  static const int E_DECODE = 1004;
  static const int E_DOC_LOCKED = 1005;
  static const int E_ENCRYPTED = 1006;
  static const int E_RATE_LIMITED = 1007;
  static const int E_QUARANTINED = 1008;
  static const int E_INTERNAL = 1999;
}

/// Device kinds advertised in `HELLO`.
abstract final class DeviceKind {
  static const int web = 0;
  static const int windows = 1;
  static const int macos = 2;
  static const int linux = 3;
  static const int ios = 4;
  static const int android = 5;
}

/// Capability bits advertised in `HELLO`/`WELCOME`.
abstract final class Caps {
  static const int zstd = 1 << 0;
  static const int liveInk = 1 << 1;
  static const int cropLink = 1 << 2;
  static const int experimental = 1 << 3;

  /// Default client capability mask (`zstd | liveInk | cropLink`).
  static const int defaultClient = zstd | liveInk | cropLink;
}

/// Thrown for malformed or oversized frames and payloads.
class FrameError implements Exception {
  FrameError(this.message);

  final String message;

  @override
  String toString() => 'FrameError: $message';
}

/// A decoded frame header plus its payload view.
class DecodedFrame {
  const DecodedFrame({
    required this.type,
    required this.flags,
    required this.seq,
    required this.payload,
  });

  final int type;

  final int flags;

  final int seq;

  final Uint8List payload;

  @override
  String toString() =>
      'DecodedFrame(type: $type, flags: $flags, seq: $seq, '
      'payload: ${payload.length} bytes)';
}

/// Encodes a 16-byte big-endian frame header followed by [payload].
Uint8List encodeFrame(
  int type,
  List<int> payload, {
  int seq = 0,
  int flags = 0,
}) {
  if (payload.length > MAX_PAYLOAD_BYTES) {
    throw FrameError('payload too large: ${payload.length}');
  }
  final out = Uint8List(FRAME_HEADER_SIZE + payload.length);
  final view = ByteData.sublistView(out);
  out[0] = FRAME_MAGIC[0];
  out[1] = FRAME_MAGIC[1];
  out[2] = FRAME_VERSION;
  out[3] = type & 0xff;
  view.setUint16(4, flags & 0xffff, Endian.big);
  view.setUint16(6, 0, Endian.big);
  view.setUint32(8, payload.length, Endian.big);
  view.setUint32(12, seq & 0xffffffff, Endian.big);
  out.setRange(FRAME_HEADER_SIZE, out.length, payload);
  return out;
}

/// Decodes one frame.
///
/// Trailing bytes after the declared payload are ignored, matching the
/// TypeScript client and the streaming socket reader.
DecodedFrame decodeFrame(List<int> buffer) {
  final bytes = buffer is Uint8List ? buffer : Uint8List.fromList(buffer);
  if (bytes.length < FRAME_HEADER_SIZE) {
    throw FrameError('frame shorter than header');
  }
  if (bytes[0] != FRAME_MAGIC[0] || bytes[1] != FRAME_MAGIC[1]) {
    throw FrameError('bad magic');
  }
  if (bytes[2] != FRAME_VERSION) {
    throw FrameError('unsupported version ${bytes[2]}');
  }
  final view = ByteData.sublistView(bytes);
  final flags = view.getUint16(4, Endian.big);
  if (view.getUint16(6, Endian.big) != 0) {
    throw FrameError('reserved header bytes must be zero');
  }
  final length = view.getUint32(8, Endian.big);
  if (length > MAX_PAYLOAD_BYTES) {
    throw FrameError('payload too large: $length');
  }
  if (bytes.length < FRAME_HEADER_SIZE + length) {
    throw FrameError('truncated payload');
  }
  final seq = view.getUint32(12, Endian.big);
  return DecodedFrame(
    type: bytes[3],
    flags: flags,
    seq: seq,
    payload: Uint8List.sublistView(
      bytes,
      FRAME_HEADER_SIZE,
      FRAME_HEADER_SIZE + length,
    ),
  );
}

class _Writer {
  final BytesBuilder _builder = BytesBuilder();

  void u8(int value) => _builder.addByte(value & 0xff);

  void u16(int value) {
    final buffer = Uint8List(2);
    ByteData.sublistView(buffer).setUint16(0, value & 0xffff, Endian.big);
    _builder.add(buffer);
  }

  void u32(int value) {
    final buffer = Uint8List(4);
    ByteData.sublistView(buffer).setUint32(0, value & 0xffffffff, Endian.big);
    _builder.add(buffer);
  }

  void u64(int value) {
    final buffer = Uint8List(8);
    ByteData.sublistView(buffer)
        .setUint64(0, value < 0 ? 0 : value, Endian.big);
    _builder.add(buffer);
  }

  void raw(List<int> value) => _builder.add(value);

  void blob(List<int> value) {
    u32(value.length);
    _builder.add(value);
  }

  void string(String value) {
    final encoded = utf8.encode(value);
    final length = math.min(encoded.length, 0xffff);
    u16(length);
    _builder.add(
      length == encoded.length ? encoded : encoded.sublist(0, length),
    );
  }

  Uint8List finish() => _builder.toBytes();
}

class _Reader {
  _Reader(this.data);

  final Uint8List data;

  int _offset = 0;

  int get position => _offset;

  int get remaining => data.length - _offset;

  int u8() {
    if (_offset >= data.length) throw FrameError('payload too short');
    final value = data[_offset];
    _offset += 1;
    return value;
  }

  int u16() {
    final bytes = take(2);
    return ByteData.sublistView(bytes).getUint16(0, Endian.big);
  }

  int u32() {
    final bytes = take(4);
    return ByteData.sublistView(bytes).getUint32(0, Endian.big);
  }

  int u64() {
    final bytes = take(8);
    return ByteData.sublistView(bytes).getUint64(0, Endian.big);
  }

  Uint8List blob() {
    final length = u32();
    if (length > MAX_PAYLOAD_BYTES) throw FrameError('blob too large');
    return take(length);
  }

  String string() {
    final length = u16();
    return utf8.decode(take(length), allowMalformed: true);
  }

  Uint8List take(int length) {
    if (remaining < length) throw FrameError('payload truncated');
    final slice = Uint8List.sublistView(data, _offset, _offset + length);
    _offset += length;
    return slice;
  }
}

/// `HELLO` payload (client → server).
class HelloPayload {
  const HelloPayload({
    required this.docId,
    required this.clientId,
    required this.stateVector,
    required this.name,
    this.clientBuild = 0x0100,
    this.lastAckServerSeq = 0,
    this.deviceKind = 0,
    this.caps = Caps.defaultClient,
  });

  /// 32-byte document id.
  final Uint8List docId;

  /// 16-byte client uuid.
  final Uint8List clientId;

  final Uint8List stateVector;

  final String name;

  final int clientBuild;

  final int lastAckServerSeq;

  final int deviceKind;

  final int caps;
}

/// Encodes a `HELLO` payload (protocol version 1).
Uint8List encodeHello(HelloPayload hello) {
  if (hello.docId.length != 32) throw FrameError('doc id must be 32 bytes');
  if (hello.clientId.length != 16) {
    throw FrameError('client id must be 16 bytes');
  }
  final writer = _Writer()
    ..u16(1)
    ..u16(hello.clientBuild)
    ..raw(hello.clientId)
    ..raw(hello.docId)
    ..u32(hello.lastAckServerSeq)
    ..blob(hello.stateVector)
    ..u8(hello.deviceKind)
    ..u8(hello.caps)
    ..string(hello.name);
  return writer.finish();
}

/// Decodes a `HELLO` payload, validating the protocol version.
HelloPayload decodeHello(Uint8List payload) {
  final reader = _Reader(payload);
  final version = reader.u16();
  if (version != 1) throw FrameError('unsupported hello version $version');
  final clientBuild = reader.u16();
  final clientId = reader.take(16);
  final docId = reader.take(32);
  final lastAckServerSeq = reader.u32();
  final stateVector = reader.blob();
  final deviceKind = reader.u8();
  final caps = reader.u8();
  final name = reader.string();
  return HelloPayload(
    docId: docId,
    clientId: clientId,
    stateVector: stateVector,
    name: name,
    clientBuild: clientBuild,
    lastAckServerSeq: lastAckServerSeq,
    deviceKind: deviceKind,
    caps: caps,
  );
}

/// `WELCOME` payload (server → client).
class WelcomePayload {
  const WelcomePayload({
    required this.epoch,
    required this.serverSeq,
    required this.serverTimeMs,
    required this.pageCount,
    required this.syncMode,
    required this.caps,
    required this.inkRev,
    required this.pdfSize,
    required this.stateVector,
    required this.serverVersion,
  });

  final int epoch;

  final int serverSeq;

  final int serverTimeMs;

  final int pageCount;

  final int syncMode;

  final int caps;

  final int inkRev;

  final int pdfSize;

  final Uint8List stateVector;

  final String serverVersion;
}

/// Encodes a `WELCOME` payload, including the server's reserved u32 trailer.
Uint8List encodeWelcome(WelcomePayload welcome) {
  final writer = _Writer()
    ..u32(welcome.epoch)
    ..u32(welcome.serverSeq)
    ..u64(welcome.serverTimeMs)
    ..u16(welcome.pageCount)
    ..u8(welcome.syncMode)
    ..u8(welcome.caps)
    ..u32(welcome.inkRev)
    ..u64(welcome.pdfSize)
    ..blob(welcome.stateVector)
    ..string(welcome.serverVersion)
    ..u32(0); // reserved trailer for forward compatibility
  return writer.finish();
}

/// Decodes a `WELCOME` payload; any reserved trailer is ignored.
WelcomePayload decodeWelcome(Uint8List payload) {
  final reader = _Reader(payload);
  final epoch = reader.u32();
  final serverSeq = reader.u32();
  final serverTimeMs = reader.u64();
  final pageCount = reader.u16();
  final syncMode = reader.u8();
  final caps = reader.u8();
  final inkRev = reader.u32();
  final pdfSize = reader.u64();
  final stateVector = reader.blob();
  final serverVersion = reader.string();
  return WelcomePayload(
    epoch: epoch,
    serverSeq: serverSeq,
    serverTimeMs: serverTimeMs,
    pageCount: pageCount,
    syncMode: syncMode,
    caps: caps,
    inkRev: inkRev,
    pdfSize: pdfSize,
    stateVector: stateVector,
    serverVersion: serverVersion,
  );
}

/// `ACK` payload (server → client).
class AckPayload {
  const AckPayload({
    required this.ackedSeq,
    required this.serverSeq,
    required this.epoch,
    required this.status,
    required this.message,
  });

  final int ackedSeq;

  final int serverSeq;

  final int epoch;

  final int status;

  final String message;
}

/// Encodes an `ACK` payload.
Uint8List encodeAck(AckPayload ack) {
  final writer = _Writer()
    ..u32(ack.ackedSeq)
    ..u32(ack.serverSeq)
    ..u32(ack.epoch)
    ..u8(ack.status)
    ..string(ack.message);
  return writer.finish();
}

/// Decodes an `ACK` payload.
AckPayload decodeAck(Uint8List payload) {
  final reader = _Reader(payload);
  return AckPayload(
    ackedSeq: reader.u32(),
    serverSeq: reader.u32(),
    epoch: reader.u32(),
    status: reader.u8(),
    message: reader.string(),
  );
}

/// `DOC_EVENT` payload (server → client).
class DocEventPayload {
  const DocEventPayload({
    required this.epoch,
    required this.kind,
    required this.pageCount,
    required this.pdfSize,
    required this.inkRev,
    required this.message,
  });

  final int epoch;

  final int kind;

  final int pageCount;

  final int pdfSize;

  final int inkRev;

  final String message;
}

/// Encodes a `DOC_EVENT` payload.
Uint8List encodeDocEvent(DocEventPayload event) {
  final writer = _Writer()
    ..u32(event.epoch)
    ..u8(event.kind)
    ..u16(event.pageCount)
    ..u64(event.pdfSize)
    ..u64(event.inkRev)
    ..string(event.message);
  return writer.finish();
}

/// Decodes a `DOC_EVENT` payload.
DocEventPayload decodeDocEvent(Uint8List payload) {
  final reader = _Reader(payload);
  final epoch = reader.u32();
  final kind = reader.u8();
  final pageCount = reader.u16();
  final pdfSize = reader.u64();
  final inkRev = reader.u64();
  final message = reader.string();
  return DocEventPayload(
    epoch: epoch,
    kind: kind,
    pageCount: pageCount,
    pdfSize: pdfSize,
    inkRev: inkRev,
    message: message,
  );
}

/// `ERROR` payload (server → client).
class ErrorPayload {
  const ErrorPayload({
    required this.code,
    required this.refSeq,
    required this.message,
  });

  final int code;

  final int refSeq;

  final String message;
}

/// Encodes an `ERROR` payload.
Uint8List encodeError(ErrorPayload error) {
  final writer = _Writer()
    ..u16(error.code)
    ..u32(error.refSeq)
    ..string(error.message);
  return writer.finish();
}

/// Decodes an `ERROR` payload.
ErrorPayload decodeError(Uint8List payload) {
  final reader = _Reader(payload);
  return ErrorPayload(
    code: reader.u16(),
    refSeq: reader.u32(),
    message: reader.string(),
  );
}

/// `INK_LIVE` payload (client → server, potentially throttled).
class InkLivePayload {
  const InkLivePayload({
    required this.strokeId,
    required this.page,
    required this.tool,
    required this.width,
    required this.color,
    required this.points,
    this.isFinal = false,
    this.cancelled = false,
  });

  /// 16-byte stroke id.
  final Uint8List strokeId;

  final int page;

  final int tool;

  /// Width in PDF points; serialized as `round(width * 1000)` in a u16.
  final double width;

  final int color;

  final List<InkPoint> points;

  final bool isFinal;

  final bool cancelled;
}

/// Encodes an `INK_LIVE` payload with the exact server layout.
Uint8List encodeInkLive(InkLivePayload live) {
  if (live.strokeId.length != 16) {
    throw FrameError('stroke id must be 16 bytes');
  }
  if (live.points.length > 4096) {
    throw FrameError('too many live points');
  }
  final flags = (live.isFinal ? 1 : 0) | (live.cancelled ? 2 : 0);
  final writer = _Writer()
    ..raw(live.strokeId)
    ..u16(live.page)
    ..u16(live.points.length)
    ..u8(live.tool)
    ..u8(flags)
    ..u16(_widthUnits(live.width))
    ..u32(live.color)
    ..raw(encodePoints(live.points));
  return writer.finish();
}

/// Decodes an `INK_LIVE` payload, validating the exact point count.
InkLivePayload decodeInkLive(Uint8List payload) {
  if (payload.length < 28) throw FrameError('payload too short');
  final reader = _Reader(payload);
  final strokeId = reader.take(16);
  final page = reader.u16();
  final count = reader.u16();
  if (count > 4096) throw FrameError('too many live points');
  final tool = reader.u8();
  final flags = reader.u8();
  final width = reader.u16() / 1000;
  final color = reader.u32();
  if (payload.length != 28 + count * POINT_BYTES) {
    throw FrameError('point count mismatch');
  }
  final points = decodePoints(reader.take(count * POINT_BYTES));
  return InkLivePayload(
    strokeId: strokeId,
    page: page,
    tool: tool,
    width: width,
    color: color,
    points: points,
    isFinal: (flags & 1) != 0,
    cancelled: (flags & 2) != 0,
  );
}

/// Wraps [bytes] in a u32-length-prefixed blob payload.
Uint8List blobPayload(List<int> bytes) {
  final writer = _Writer()..blob(bytes);
  return writer.finish();
}

/// Unwraps a u32-length-prefixed blob payload (trailing bytes are ignored).
Uint8List parseBlobPayload(Uint8List payload) {
  return _Reader(payload).blob();
}

/// Encodes a u16-length-prefixed UTF-8 string payload.
Uint8List encodeString(String value) {
  final writer = _Writer()..string(value);
  return writer.finish();
}

/// Decodes a u16-length-prefixed UTF-8 string payload.
String decodeString(Uint8List payload) {
  return _Reader(payload).string();
}

/// Encodes a `PING` payload (milliseconds since epoch, u64).
Uint8List encodePing(int nowMs) {
  final writer = _Writer()..u64(nowMs);
  return writer.finish();
}

int _widthUnits(double width) {
  if (!width.isFinite) return 0;
  final rounded = (width * 1000 + 0.5).floorToDouble();
  if (rounded >= 65535) return 65535;
  // Negative values wrap inside `u16`, matching `DataView.setUint16`.
  return rounded.toInt();
}
