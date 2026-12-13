import { describe, expect, it } from "vitest";
import {
  CoordTransformer,
  normalizeRotation,
  type PageBox,
} from "./CoordTransformer";

function page(rotation: 0 | 90 | 180 | 270): PageBox {
  return { index: 1, crop: [10, 20, 410, 620], rotation };
}

describe("CoordTransformer", () => {
  it("round-trips canonical -> screen -> canonical for every rotation", () => {
    for (const rotation of [0, 90, 180, 270] as const) {
      const transformer = new CoordTransformer(page(rotation), {
        scale: 1.7,
        panX: 33,
        panY: -12,
      });
      const samples = [
        [0, 0],
        [10.5, 20.25],
        [400, 600],
      ] as const;
      for (const [u, v] of samples) {
        const screen = transformer.canonicalToScreen(u, v);
        const back = transformer.screenToCanonical(screen.x, screen.y);
        expect(Math.abs(back.x - u)).toBeLessThan(0.01);
        expect(Math.abs(back.y - v)).toBeLessThan(0.01);
      }
    }
  });

  it("maps the canonical bottom-left to the display top-left at rotate 90", () => {
    const transformer = new CoordTransformer(page(90));
    expect(transformer.toDisplay(0, 0)).toEqual({ x: 0, y: 400 });
    expect(transformer.toDisplay(400, 600)).toEqual({ x: 600, y: 0 });
  });

  it("normalizes arbitrary rotation values", () => {
    expect(normalizeRotation(-90)).toBe(270);
    expect(normalizeRotation(450)).toBe(90);
    expect(normalizeRotation(540)).toBe(180);
  });

  it("produces an affine matrix consistent with canonicalToScreen", () => {
    const transformer = new CoordTransformer(page(270), { scale: 2, panX: 10, panY: 5 });
    const [a, b, c, d, e, f] = transformer.canonicalMatrix();
    const screen = transformer.canonicalToScreen(40, 50);
    expect(a * 40 + c * 50 + e).toBeCloseTo(screen.x, 6);
    expect(b * 40 + d * 50 + f).toBeCloseTo(screen.y, 6);
  });

  it("converts screen rects to canonical rects", () => {
    const transformer = new CoordTransformer(page(0), { scale: 1, panX: 0, panY: 0 });
    const rect = transformer.screenRectToCanonical({ x: 10, y: 20, width: 100, height: 50 });
    expect(rect[0]).toBeCloseTo(10, 3);
    expect(rect[1]).toBeCloseTo(600 - 70, 3);
    expect(rect[2]).toBeCloseTo(100, 3);
    expect(rect[3]).toBeCloseTo(50, 3);
  });
});
