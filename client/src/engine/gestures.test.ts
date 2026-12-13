import { describe, expect, it } from "vitest";
import { CoordTransformer } from "./coord/CoordTransformer";
import { pinchToViewport } from "./gestures";

describe("pinch gestures", () => {
  it("keeps the anchored canonical point under the moving midpoint", () => {
    const page = { index: 1, crop: [0, 0, 612, 792] as const, rotation: 0 as const };
    const startViewport = { scale: 1, panX: 0, panY: 0 };
    const startMid = { x: 300, y: 400 };
    const currentMid = { x: 350, y: 420 };
    const viewport = pinchToViewport(page, startViewport, startMid, currentMid, 2);
    expect(viewport.scale).toBe(2);
    const anchor = new CoordTransformer(page, startViewport).screenToCanonical(
      startMid.x,
      startMid.y,
    );
    const mapped = new CoordTransformer(page, viewport).screenToCanonical(
      currentMid.x,
      currentMid.y,
    );
    expect(mapped.x).toBeCloseTo(anchor.x, 2);
    expect(mapped.y).toBeCloseTo(anchor.y, 2);
  });

  it("works on rotated pages", () => {
    const page = { index: 1, crop: [10, 20, 410, 620] as const, rotation: 90 as const };
    const start = { scale: 0.8, panX: 40, panY: 25 };
    const mid = { x: 200, y: 300 };
    const moved = { x: 230, y: 260 };
    const viewport = pinchToViewport(page, start, mid, moved, 1.5);
    const before = new CoordTransformer(page, start).screenToCanonical(mid.x, mid.y);
    const after = new CoordTransformer(page, viewport).screenToCanonical(moved.x, moved.y);
    expect(after.x).toBeCloseTo(before.x, 2);
    expect(after.y).toBeCloseTo(before.y, 2);
    expect(viewport.scale).toBeCloseTo(1.2, 5);
  });
});
