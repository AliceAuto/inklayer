import { describe, expect, it } from "vitest";
import { bboxOf, decodePoints, encodePoints, uuidv7, type Stroke } from "./model";

function stroke(id: string, page = 1): Stroke {
  const points = [
    { x: 0, y: 0, pressure: 0.5, t: 0 },
    { x: 10, y: 10, pressure: 1, t: 12 },
  ];
  return {
    id,
    page,
    tool: "pen",
    color: 0x112233ff,
    width: 2,
    points,
    bbox: bboxOf(points, 2),
    created: 1,
    author: "test",
  };
}

describe("stroke model", () => {
  it("round-trips 12-byte points", () => {
    const encoded = encodePoints(stroke("a").points);
    expect(encoded.byteLength).toBe(24);
    const decoded = decodePoints(encoded);
    expect(decoded[0]?.x).toBeCloseTo(0);
    expect(decoded[1]?.pressure).toBeCloseTo(1, 4);
    expect(decoded[1]?.t).toBe(12);
  });

  it("inflates the bbox by stroke width", () => {
    const bbox = bboxOf(stroke("a").points, 4);
    expect(bbox[0]).toBeCloseTo(-3);
    expect(bbox[2]).toBeCloseTo(13);
  });

  it("produces RFC 9562 UUIDv7 strings", () => {
    const value = uuidv7();
    expect(value).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    expect(uuidv7()).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  });
});
