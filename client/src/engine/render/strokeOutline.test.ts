import { describe, expect, it } from "vitest";
import type { InkPoint } from "../../model";
import { LiveOutline, strokeOutline } from "./strokeOutline";

function point(x: number, y: number, pressure = 1): InkPoint {
  return { x, y, pressure, t: 0 };
}

/** Deterministic pseudo-random stroke; no Math.random in tests. */
function scribble(length: number, seed: number): InkPoint[] {
  const points: InkPoint[] = [];
  let state = seed;
  const next = (): number => {
    state = (state * 1103515245 + 12345) % 2147483648;
    return state / 2147483648;
  };
  for (let index = 0; index < length; index += 1) {
    points.push({
      x: index * 1.7 + next() * 3,
      y: Math.sin(index / 4) * 18 + next() * 3,
      pressure: next(),
      t: index,
    });
  }
  return points;
}

function expectSameOutline(actual: number[][], expected: number[][]): void {
  expect(actual).toHaveLength(expected.length);
  for (let index = 0; index < expected.length; index += 1) {
    expect(actual[index]?.[0]).toBeCloseTo(expected[index]?.[0] ?? 0, 9);
    expect(actual[index]?.[1]).toBeCloseTo(expected[index]?.[1] ?? 0, 9);
  }
}

describe("strokeOutline", () => {
  it("renders a tap as a full circle", () => {
    const outline = strokeOutline([point(10, 20)], 4);
    expect(outline).toHaveLength(20);
    for (const [x, y] of outline) {
      expect(Math.hypot((x ?? 0) - 10, (y ?? 0) - 20)).toBeCloseTo(2, 5);
    }
  });

  it("renders a two-point dash as a closed capsule", () => {
    const outline = strokeOutline([point(0, 0), point(6, 0)], 4);
    expect(outline.length).toBeGreaterThan(10);
    const xs = outline.map(([x]) => x ?? 0);
    const ys = outline.map(([, y]) => y ?? 0);
    expect(Math.min(...xs)).toBeLessThan(0);
    expect(Math.max(...xs)).toBeGreaterThan(6);
    expect(Math.min(...ys)).toBeLessThan(-1.9);
    expect(Math.max(...ys)).toBeGreaterThan(1.9);
    expect(outline.every(([x, y]) => Number.isFinite(x) && Number.isFinite(y))).toBe(true);
  });

  it("produces a closed outline for a longer stroke", () => {
    const points = Array.from({ length: 20 }, (_, index) =>
      point(index * 4, Math.sin(index / 3) * 10),
    );
    const outline = strokeOutline(points, 3);
    expect(outline.length).toBeGreaterThan(20);
    expect(outline.every(([x, y]) => Number.isFinite(x) && Number.isFinite(y))).toBe(true);
  });
});

describe("LiveOutline", () => {
  // The whole point of the incremental path is that it is invisible: the pen
  // must not show a shape that differs from what the PDF baker writes.
  it("matches the batch algorithm at every prefix of a stroke", () => {
    const points = scribble(60, 7);
    const live = new LiveOutline(3.5);
    for (let length = 1; length <= points.length; length += 1) {
      live.push(points[length - 1]!);
      expectSameOutline(live.polygon(), strokeOutline(points.slice(0, length), 3.5));
    }
  });

  it("matches the batch algorithm for a single tap", () => {
    const live = new LiveOutline(4);
    live.push(point(10, 20));
    expectSameOutline(live.polygon(), strokeOutline([point(10, 20)], 4));
  });

  it("dedupes exactly like the batch algorithm", () => {
    const points = [point(0, 0), point(0.01, 0), point(0.02, 0), point(5, 0)];
    const live = new LiveOutline(2);
    for (const point of points) live.push(point);
    expect(live.size).toBe(2);
    expectSameOutline(live.polygon(), strokeOutline(points, 2));
  });

  it("ignores non-finite samples without poisoning the outline", () => {
    const live = new LiveOutline(2);
    live.push(point(0, 0));
    expect(live.push({ x: Number.NaN, y: 0, pressure: 1, t: 0 })).toBe(false);
    live.push(point(6, 0));
    expectSameOutline(live.polygon(), strokeOutline([point(0, 0), point(6, 0)], 2));
  });

  it("traces the same path as its polygon", () => {
    const points = scribble(25, 3);
    const live = new LiveOutline(3);
    for (const point of points) live.push(point);
    const commands: number[][] = [];
    live.trace({
      beginPath: () => commands.push([-1]),
      moveTo: (x, y) => commands.push([0, x, y]),
      lineTo: (x, y) => commands.push([1, x, y]),
      closePath: () => commands.push([2]),
    });
    const polygon = live.polygon();
    const drawn = commands.filter((entry) => entry[0] === 0 || entry[0] === 1);
    // `polygon()` drops a final point that lands back on the start; `trace()`
    // keeps it as a zero-length closing segment. Same geometry, one extra point.
    expect(drawn.length === polygon.length || drawn.length === polygon.length + 1).toBe(true);
    for (let index = 0; index < polygon.length; index += 1) {
      expect(drawn[index]?.[1]).toBeCloseTo(polygon[index]?.[0] ?? 0, 9);
      expect(drawn[index]?.[2]).toBeCloseTo(polygon[index]?.[1] ?? 0, 9);
    }
    if (drawn.length === polygon.length + 1) {
      expect(drawn[polygon.length]?.[1]).toBeCloseTo(polygon[0]?.[0] ?? 0, 2);
      expect(drawn[polygon.length]?.[2]).toBeCloseTo(polygon[0]?.[1] ?? 0, 2);
    }
  });

  it("resumes from a growing list without re-feeding old points", () => {
    const points = scribble(40, 11);
    const live = new LiveOutline(2.5);
    live.feed(points.slice(0, 10));
    live.feed(points.slice(0, 25));
    expect(live.consumed).toBe(25);
    expectSameOutline(live.polygon(), strokeOutline(points.slice(0, 25), 2.5));
  });
});
