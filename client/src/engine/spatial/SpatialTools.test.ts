import { describe, expect, it } from "vitest";
import { bboxOf, type Stroke } from "../../model";
import {
  buildObsidianLink,
  eraseAt,
  pointInPolygon,
  strokeHit,
  strokesInLasso,
  translateStrokes,
  unionBbox,
} from "./SpatialTools";
import { buildTree } from "./SpatialTools";

function line(id: string, y = 100): Stroke {
  const points = Array.from({ length: 11 }, (_, index) => ({
    x: 100 + index * 10,
    y,
    pressure: 0.8,
    t: index * 8,
  }));
  return {
    id,
    page: 1,
    tool: "pen",
    color: 0x111111ff,
    width: 2,
    points,
    bbox: bboxOf(points, 2),
    created: 1_796_947_200_000,
    author: "test",
  };
}

describe("SpatialTools", () => {
  it("tests point-in-polygon", () => {
    const square = [
      { x: 0, y: 0 },
      { x: 10, y: 0 },
      { x: 10, y: 10 },
      { x: 0, y: 10 },
    ];
    expect(pointInPolygon({ x: 5, y: 5 }, square)).toBe(true);
    expect(pointInPolygon({ x: 15, y: 5 }, square)).toBe(false);
  });

  it("erases only strokes under the cursor", () => {
    const strokes = [line("a", 100), line("b", 200)];
    const tree = buildTree(strokes);
    expect(eraseAt(tree, { x: 150, y: 100 }, 2)).toEqual(["a"]);
    expect(eraseAt(tree, { x: 150, y: 150 }, 2)).toEqual([]);
    expect(strokeHit(strokes[1]!, { x: 150, y: 200 }, 1)).toBe(true);
  });

  it("selects strokes intersecting a lasso", () => {
    const strokes = [line("a", 100), line("b", 300)];
    const lasso = [
      { x: 120, y: 80 },
      { x: 260, y: 80 },
      { x: 260, y: 120 },
      { x: 120, y: 120 },
    ];
    expect(strokesInLasso(strokes, lasso).map((stroke) => stroke.id)).toEqual(["a"]);
  });

  it("moves strokes copy-on-write", () => {
    const original = line("a", 100);
    const result = translateStrokes([original], 5, -3, "mover");
    expect(result.deleted).toEqual(["a"]);
    expect(result.created).toHaveLength(1);
    expect(result.created[0]?.id).not.toBe("a");
    expect(result.created[0]?.points[0]?.x).toBeCloseTo(105);
    expect(result.created[0]?.points[0]?.y).toBeCloseTo(97);
    expect(unionBbox(result.created)[0]).toBeGreaterThan(100);
  });

  it("builds the Obsidian image + deep link template", () => {
    const link = buildObsidianLink({
      serverUrl: "https://ink.example.com/",
      docId: "a".repeat(64),
      page: 3,
      rect: [10.123, 20.456, 30, 40],
      strokes: ["0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b7c"],
    });
    expect(link).toContain("https://ink.example.com/api/v1/docs/");
    expect(link).toContain("rect=10.12,20.46,30.00,40.00");
    expect(link).toContain("vesselpdf://open?doc=");
    expect(link.startsWith("[![手写批注 P.3](")).toBe(true);
  });
});
