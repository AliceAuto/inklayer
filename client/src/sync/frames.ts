/**
 * `inklayer.v1` binary frame codec (client side).
 * Mirrors `contracts/protocol.json`; keep byte layouts in sync.
 */

export const FRAME_MAGIC = [0x49, 0x4b] as const;
export const FRAME_VERSION = 1;
export const FRAME_HEADER_SIZE = 16;
export const MAX_PAYLOAD_BYTES = 8 * 1024 * 1024;

export const FrameType = {
  HELLO: 0x01,
  WELCOME: 0x02,
  SYNC_STEP1: 0x03,
  SYNC_STEP2: 0x04,
  UPDATE: 0x05,
  AWARENESS: 0x06,
  INK_LIVE: 0x07,
  ACK: 0x08,
  DOC_EVENT: 0x09,
  PING: 0x0a,
  PONG: 0x0b,
  ERROR: 0x0c,
  FLUSH_HINT: 0x0d,
} as const;

export type FrameTypeValue = (typeof FrameType)[keyof typeof FrameType];

export const FrameFlags = {
  ZSTD: 1 << 0,
  ACK_REQUIRED: 1 << 1,
  FULL_RESYNC: 1 << 2,
  EPOCH_SENSITIVE: 1 << 3,
} as const;

export const DocEventKind = {
  EXTERNAL_MODIFIED: 0,
  ANNOTS_RESTORED: 1,
  GEOMETRY_CHANGED: 2,
  FILE_MISSING: 3,
  FILE_REACQUIRED: 4,
  BAKE_COMPLETED: 5,
  ENCRYPTED_QUARANTINED: 6,
  REPLICA_DETECTED: 7,
  COMPACTED: 8,
} as const;

export interface DecodedFrame {
  type: number;
  flags: number;
  seq: number;
  payload: Uint8Array;
}

export class FrameError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "FrameError";
  }
}

export function encodeFrame(
  type: number,
  payload: Uint8Array,
  seq = 0,
  flags = 0,
): Uint8Array {
  if (payload.byteLength > MAX_PAYLOAD_BYTES) {
    throw new FrameError(`payload too large: ${payload.byteLength}`);
  }
  const out = new Uint8Array(FRAME_HEADER_SIZE + payload.byteLength);
  const view = new DataView(out.buffer);
  out[0] = FRAME_MAGIC[0];
  out[1] = FRAME_MAGIC[1];
  out[2] = FRAME_VERSION;
  out[3] = type;
  view.setUint16(4, flags, false);
  view.setUint16(6, 0, false);
  view.setUint32(8, payload.byteLength, false);
  view.setUint32(12, seq >>> 0, false);
  out.set(payload, FRAME_HEADER_SIZE);
  return out;
}

export function decodeFrame(buffer: ArrayBuffer): DecodedFrame {
  if (buffer.byteLength < FRAME_HEADER_SIZE) {
    throw new FrameError("frame shorter than header");
  }
  const bytes = new Uint8Array(buffer);
  if (bytes[0] !== FRAME_MAGIC[0] || bytes[1] !== FRAME_MAGIC[1]) {
    throw new FrameError("bad magic");
  }
  if (bytes[2] !== FRAME_VERSION) {
    throw new FrameError(`unsupported version ${bytes[2] ?? -1}`);
  }
  const view = new DataView(buffer);
  const flags = view.getUint16(4, false);
  if (view.getUint16(6, false) !== 0) {
    throw new FrameError("reserved header bytes must be zero");
  }
  const length = view.getUint32(8, false);
  if (length > MAX_PAYLOAD_BYTES) {
    throw new FrameError(`payload too large: ${length}`);
  }
  if (buffer.byteLength < FRAME_HEADER_SIZE + length) {
    throw new FrameError("truncated payload");
  }
  const seq = view.getUint32(12, false);
  return {
    type: bytes[3] ?? 0,
    flags,
    seq,
    payload: bytes.subarray(FRAME_HEADER_SIZE, FRAME_HEADER_SIZE + length),
  };
}

class Writer {
  private parts: Uint8Array[] = [];

  private length = 0;

  u8(value: number): this {
    this.push(new Uint8Array([value & 0xff]));
    return this;
  }

  u16(value: number): this {
    const buffer = new Uint8Array(2);
    new DataView(buffer.buffer).setUint16(0, value, false);
    this.push(buffer);
    return this;
  }

  u32(value: number): this {
    const buffer = new Uint8Array(4);
    new DataView(buffer.buffer).setUint32(0, value >>> 0, false);
    this.push(buffer);
    return this;
  }

  u64(value: number): this {
    const buffer = new Uint8Array(8);
    new DataView(buffer.buffer).setBigUint64(0, BigInt(Math.max(0, Math.floor(value))), false);
    this.push(buffer);
    return this;
  }

  raw(value: Uint8Array): this {
    this.push(value);
    return this;
  }

  blob(value: Uint8Array): this {
    this.u32(value.byteLength);
    this.push(value);
    return this;
  }

  string(value: string): this {
    const encoded = new TextEncoder().encode(value);
    const slice = encoded.subarray(0, Math.min(encoded.length, 0xffff));
    this.u16(slice.length);
    this.push(slice);
    return this;
  }

  finish(): Uint8Array {
    const out = new Uint8Array(this.length);
    let offset = 0;
    for (const part of this.parts) {
      out.set(part, offset);
      offset += part.length;
    }
    return out;
  }

  private push(part: Uint8Array): void {
    this.parts.push(part);
    this.length += part.length;
  }
}

class Reader {
  private offset = 0;

  constructor(private readonly data: Uint8Array) {}

  get position(): number {
    return this.offset;
  }

  get remaining(): number {
    return this.data.byteLength - this.offset;
  }

  u8(): number {
    const value = this.data[this.offset];
    if (value === undefined) throw new FrameError("payload too short");
    this.offset += 1;
    return value;
  }

  u16(): number {
    const bytes = this.take(2);
    return new DataView(bytes.buffer, bytes.byteOffset, 2).getUint16(0, false);
  }

  u32(): number {
    const bytes = this.take(4);
    return new DataView(bytes.buffer, bytes.byteOffset, 4).getUint32(0, false);
  }

  u64(): number {
    const bytes = this.take(8);
    const value = new DataView(bytes.buffer, bytes.byteOffset, 8).getBigUint64(0, false);
    return Number(value);
  }

  blob(): Uint8Array {
    const length = this.u32();
    if (length > MAX_PAYLOAD_BYTES) throw new FrameError("blob too large");
    return this.take(length);
  }

  string(): string {
    const length = this.u16();
    return new TextDecoder().decode(this.take(length));
  }

  private take(length: number): Uint8Array {
    if (this.remaining < length) throw new FrameError("payload truncated");
    const slice = this.data.subarray(this.offset, this.offset + length);
    this.offset += length;
    return slice;
  }
}

export interface HelloInput {
  docId: Uint8Array;
  clientId: Uint8Array;
  stateVector: Uint8Array;
  name: string;
  deviceKind?: number;
  caps?: number;
  lastAckServerSeq?: number;
}

export function encodeHello(input: HelloInput): Uint8Array {
  if (input.docId.byteLength !== 32) throw new FrameError("doc id must be 32 bytes");
  if (input.clientId.byteLength !== 16) throw new FrameError("client id must be 16 bytes");
  return new Writer()
    .u16(1)
    .u16(0x0100)
    .raw(input.clientId)
    .raw(input.docId)
    .u32(input.lastAckServerSeq ?? 0)
    .blob(input.stateVector)
    .u8(input.deviceKind ?? 0)
    .u8(input.caps ?? 0b0111)
    .string(input.name)
    .finish();
}

export interface WelcomePayload {
  epoch: number;
  serverSeq: number;
  serverTimeMs: number;
  pageCount: number;
  syncMode: number;
  caps: number;
  inkRev: number;
  pdfSize: number;
  stateVector: Uint8Array;
  serverVersion: string;
}

export function decodeWelcome(payload: Uint8Array): WelcomePayload {
  const reader = new Reader(payload);
  const epoch = reader.u32();
  const serverSeq = reader.u32();
  const serverTimeMs = reader.u64();
  const pageCount = reader.u16();
  const syncMode = reader.u8();
  const caps = reader.u8();
  const inkRev = reader.u32();
  const pdfSize = reader.u64();
  const stateVector = reader.blob();
  const serverVersion = reader.string();
  return {
    epoch,
    serverSeq,
    serverTimeMs,
    pageCount,
    syncMode,
    caps,
    inkRev,
    pdfSize,
    stateVector,
    serverVersion,
  };
}

export interface AckPayload {
  ackedSeq: number;
  serverSeq: number;
  epoch: number;
  status: number;
  message: string;
}

export function decodeAck(payload: Uint8Array): AckPayload {
  const reader = new Reader(payload);
  return {
    ackedSeq: reader.u32(),
    serverSeq: reader.u32(),
    epoch: reader.u32(),
    status: reader.u8(),
    message: reader.string(),
  };
}

export interface DocEventPayload {
  epoch: number;
  kind: number;
  pageCount: number;
  pdfSize: number;
  inkRev: number;
  message: string;
}

export function decodeDocEvent(payload: Uint8Array): DocEventPayload {
  const reader = new Reader(payload);
  const epoch = reader.u32();
  const kind = reader.u8();
  const pageCount = reader.u16();
  const pdfSize = reader.u64();
  const inkRev = reader.u64();
  const message = reader.string();
  return { epoch, kind, pageCount, pdfSize, inkRev, message };
}

export interface ErrorPayload {
  code: number;
  refSeq: number;
  message: string;
}

export function decodeError(payload: Uint8Array): ErrorPayload {
  const reader = new Reader(payload);
  return { code: reader.u16(), refSeq: reader.u32(), message: reader.string() };
}

export function blobPayload(bytes: Uint8Array): Uint8Array {
  return new Writer().blob(bytes).finish();
}

export function parseBlobPayload(payload: Uint8Array): Uint8Array {
  return new Reader(payload).blob();
}

export function encodePing(nowMs: number): Uint8Array {
  return new Writer().u64(nowMs).finish();
}

export function encodeInkLive(input: {
  strokeId: Uint8Array;
  page: number;
  tool: number;
  width: number;
  color: number;
  points: readonly { x: number; y: number; pressure: number; t: number }[];
  final: boolean;
  cancelled: boolean;
}): Uint8Array {
  const writer = new Writer();
  if (input.strokeId.byteLength !== 16) throw new FrameError("stroke id must be 16 bytes");
  if (input.points.length > 4096) throw new FrameError("too many live points");
  const flags = (input.final ? 1 : 0) | (input.cancelled ? 2 : 0);
  writer.raw(input.strokeId).u16(input.page).u16(input.points.length).u8(input.tool).u8(flags);
  writer.u16(Math.min(65535, Math.round(input.width * 1000)));
  writer.u32(input.color >>> 0);
  const points = new Uint8Array(input.points.length * 12);
  const view = new DataView(points.buffer);
  input.points.forEach((point, index) => {
    const offset = index * 12;
    view.setFloat32(offset, point.x, true);
    view.setFloat32(offset + 4, point.y, true);
    view.setUint16(offset + 8, Math.max(0, Math.min(65535, Math.round(point.pressure * 65535))), true);
    view.setUint16(offset + 10, Math.max(0, Math.min(65535, Math.round(point.t))), true);
  });
  writer.raw(points);
  return writer.finish();
}
