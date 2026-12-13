import { describe, expect, it } from "vitest";
import {
  FrameType,
  decodeFrame,
  encodeFrame,
  encodeHello,
  encodeInkLive,
  encodePing,
  MAX_PAYLOAD_BYTES,
} from "./frames";

describe("wire frames", () => {
  it("round-trips a frame", () => {
    const payload = new Uint8Array([1, 2, 3, 4]);
    const bytes = encodeFrame(FrameType.UPDATE, payload, 7);
    const decoded = decodeFrame(bytes.buffer as ArrayBuffer);
    expect(decoded.type).toBe(FrameType.UPDATE);
    expect(decoded.seq).toBe(7);
    expect(Array.from(decoded.payload)).toEqual([1, 2, 3, 4]);
  });

  it("encodes HELLO with raw uuid/doc fields (68 bytes)", () => {
    const docId = new Uint8Array(32).fill(0xaa);
    const clientId = new Uint8Array(16);
    for (let index = 0; index < 16; index += 1) clientId[index] = index;
    const payload = encodeHello({ docId, clientId, stateVector: new Uint8Array(), name: "iPad" });
    expect(payload.byteLength).toBe(68);
    expect(payload[0]).toBe(0);
    expect(payload[1]).toBe(1);
    expect(payload[4]).toBe(0);
    expect(payload[19]).toBe(15);
    expect(Array.from(payload.subarray(20, 52))).toEqual(Array(32).fill(0xaa));
    // sv_len at 56 must be zero; device/caps at 60/61; name length at 62.
    expect(new DataView(payload.buffer).getUint32(56, false)).toBe(0);
    expect(payload[60]).toBe(0);
    expect(payload[61]).toBe(0b0111);
    expect(new DataView(payload.buffer).getUint16(62, false)).toBe(4);
    expect(new TextDecoder().decode(payload.subarray(64))).toBe("iPad");
  });

  it("encodes INK_LIVE with the exact server layout", () => {
    const points = [
      { x: 1.5, y: 2.5, pressure: 0.5, t: 0 },
      { x: 3.5, y: 4.5, pressure: 1, t: 16 },
    ];
    const payload = encodeInkLive({
      strokeId: new Uint8Array(16),
      page: 3,
      tool: 1,
      width: 12.5,
      color: 0xffd400ff,
      points,
      final: true,
      cancelled: false,
    });
    expect(payload.byteLength).toBe(28 + points.length * 12);
    const view = new DataView(payload.buffer);
    expect(view.getUint16(16, false)).toBe(3);
    expect(view.getUint16(18, false)).toBe(2);
    expect(payload[20]).toBe(1);
    expect(payload[21]).toBe(1);
    expect(view.getUint16(22, false)).toBe(12500);
    expect(view.getUint32(24, false)).toBe(0xffd400ff);
    expect(view.getFloat32(28, true)).toBeCloseTo(1.5);
  });

  it("rejects oversized frames", () => {
    expect(() =>
      encodeFrame(FrameType.UPDATE, new Uint8Array(MAX_PAYLOAD_BYTES + 1)),
    ).toThrow();
  });

  it("keeps PING as eight bytes", () => {
    expect(encodePing(1234).byteLength).toBe(8);
  });
});
