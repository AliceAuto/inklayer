import { describe, expect, it } from "vitest";
import { QuadTree } from "./QuadTree";

interface Item {
  id: string;
  bbox: [number, number, number, number];
}

function item(id: string, x: number, y: number, size = 5): Item {
  return { id, bbox: [x, y, x + size, y + size] };
}

describe("QuadTree", () => {
  it("finds overlapping items and ignores far ones", () => {
    const tree = new QuadTree<Item>({ minX: 0, minY: 0, maxX: 1000, maxY: 1000 });
    tree.insert(item("a", 10, 10));
    tree.insert(item("b", 500, 500));
    tree.insert(item("c", 900, 900));
    expect(tree.size).toBe(3);
    expect(tree.queryPoint(12, 12, 4).map((entry) => entry.id)).toEqual(["a"]);
    expect(tree.queryPoint(505, 505, 1).map((entry) => entry.id)).toEqual(["b"]);
    expect(tree.queryPoint(700, 200, 1)).toHaveLength(0);
  });

  it("handles items straddling cell boundaries without duplication", () => {
    const tree = new QuadTree<Item>({ minX: 0, minY: 0, maxX: 100, maxY: 100 });
    tree.insert({ id: "wide", bbox: [0, 45, 100, 55] });
    for (let index = 0; index < 40; index += 1) {
      tree.insert(item(`small-${index}`, index * 2, 10, 1));
    }
    const found = tree.query({ minX: 0, minY: 40, maxX: 100, maxY: 60 });
    expect(found.filter((entry) => entry.id === "wide")).toHaveLength(1);
  });

  it("clears all items", () => {
    const tree = new QuadTree<Item>({ minX: 0, minY: 0, maxX: 10, maxY: 10 });
    tree.insert(item("a", 1, 1));
    tree.clear();
    expect(tree.size).toBe(0);
    expect(tree.queryPoint(2, 2, 10)).toHaveLength(0);
  });
});
