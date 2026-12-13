/**
 * Deterministic stroke outline shared with `server/src/pdf/ink_geom.rs`.
 *
 * perfect-freehand is excellent for long strokes but its degenerate output for
 * taps and very short dashes is a closed "lollipop" that fills as a half-disc.
 * The PDF baker already has a small, deterministic outline generator; using the
 * same algorithm in the client removes that edge case and makes the on-screen
 * ink match the baked annotation.
 */

import type { InkPoint } from "../../model";

export const INK_THINNING = 0.6;
export const MIN_RADIUS_PT = 0.15;
const CAP_SEGMENTS = 6;
const DEDUPE_EPSILON_SQ = 0.0025; // 0.05 pt

function radiusFor(baseRadius: number, pressure: number): number {
  const clamped = Math.max(0, Math.min(1, pressure));
  return Math.max(
    MIN_RADIUS_PT,
    baseRadius * (1 - INK_THINNING + INK_THINNING * clamped),
  );
}

function circle(x: number, y: number, radius: number): number[][] {
  const segments = 20;
  const out: number[][] = [];
  for (let index = 0; index < segments; index += 1) {
    const angle = (index / segments) * Math.PI * 2;
    out.push([x + Math.cos(angle) * radius, y + Math.sin(angle) * radius]);
  }
  return out;
}

function dedupe(points: readonly InkPoint[]): InkPoint[] {
  const out: InkPoint[] = [];
  for (const point of points) {
    if (!Number.isFinite(point.x) || !Number.isFinite(point.y)) continue;
    const last = out[out.length - 1];
    if (last) {
      const dx = point.x - last.x;
      const dy = point.y - last.y;
      if (dx * dx + dy * dy < DEDUPE_EPSILON_SQ) continue;
    }
    out.push(point);
  }
  return out;
}

function normalize(x: number, y: number): [number, number] {
  const length = Math.hypot(x, y) || 1;
  return [x / length, y / length];
}

/** Closed outline polygon in canonical PDF points. */
export function strokeOutline(points: readonly InkPoint[], width: number): number[][] {
  const pts = dedupe(points);
  if (pts.length === 0) return [];
  const baseRadius = Math.max(0.05, width) * 0.5;
  if (pts.length === 1) {
    return circle(pts[0]!.x, pts[0]!.y, radiusFor(baseRadius, pts[0]!.pressure));
  }

  const radii = pts.map((point) => radiusFor(baseRadius, point.pressure));
  const tangents: [number, number][] = pts.map((point, index) => {
    if (index === 0) {
      return normalize(pts[1]!.x - point.x, pts[1]!.y - point.y);
    }
    if (index === pts.length - 1) {
      const previous = pts[index - 1]!;
      return normalize(point.x - previous.x, point.y - previous.y);
    }
    const previous = pts[index - 1]!;
    const next = pts[index + 1]!;
    return normalize(next.x - previous.x, next.y - previous.y);
  });

  const left: number[][] = [];
  const right: number[][] = [];
  for (let index = 0; index < pts.length; index += 1) {
    const point = pts[index]!;
    const [tx, ty] = tangents[index]!;
    const nx = -ty;
    const ny = tx;
    const radius = radii[index]!;
    left.push([point.x + nx * radius, point.y + ny * radius]);
    right.push([point.x - nx * radius, point.y - ny * radius]);
  }

  const polygon: number[][] = [...left];
  const end = pts[pts.length - 1]!;
  const endRadius = radii[radii.length - 1]!;
  const endTangent = tangents[tangents.length - 1]!;
  const endLeftAngle = Math.atan2(endTangent[1], endTangent[0]) + Math.PI / 2;
  for (let index = 1; index <= CAP_SEGMENTS; index += 1) {
    const angle = endLeftAngle - (index * Math.PI) / CAP_SEGMENTS;
    polygon.push([end.x + endRadius * Math.cos(angle), end.y + endRadius * Math.sin(angle)]);
  }

  for (let index = right.length - 1; index >= 0; index -= 1) {
    polygon.push(right[index]!);
  }

  const start = pts[0]!;
  const startRadius = radii[0]!;
  const startTangent = tangents[0]!;
  const startRightAngle = Math.atan2(startTangent[1], startTangent[0]) - Math.PI / 2;
  for (let index = 1; index <= CAP_SEGMENTS; index += 1) {
    const angle = startRightAngle - (index * Math.PI) / CAP_SEGMENTS;
    polygon.push([
      start.x + startRadius * Math.cos(angle),
      start.y + startRadius * Math.sin(angle),
    ]);
  }

  const first = polygon[0];
  const last = polygon[polygon.length - 1];
  if (
    first &&
    last &&
    Math.hypot(first[0]! - last[0]!, first[1]! - last[1]!) < 0.02
  ) {
    polygon.pop();
  }
  return polygon;
}

/** Minimal path sink, so this module stays free of canvas-context imports. */
export interface PathSink {
  beginPath(): void;
  moveTo(x: number, y: number): void;
  lineTo(x: number, y: number): void;
  closePath(): void;
}

const NO_POINT: number[] = [];

/**
 * Incremental form of `strokeOutline`, built for the one stroke that is still
 * growing: the one under the pen.
 *
 * `strokeOutline` rebuilds everything from scratch, so repainting a live stroke
 * costs O(n) of dedupe, tangent and polygon allocation *per display frame*.
 * Here a point only perturbs the two most recent tangents — the previous tail
 * stops being an end cap and becomes an interior vertex — so appending is O(1)
 * and painting walks the cached sides directly, without materialising a
 * polygon. `polygon()` exists so callers (and the tests) can prove the result
 * is identical to the batch algorithm the PDF baker uses.
 */
export class LiveOutline {
  private baseRadius: number;

  private readonly pts: InkPoint[] = [];

  private readonly radii: number[] = [];

  private readonly tx: number[] = [];

  private readonly ty: number[] = [];

  private readonly left: number[][] = [];

  private readonly right: number[][] = [];

  /** Raw points offered so far, including the ones dedupe rejected. */
  private fed = 0;

  constructor(width: number) {
    this.baseRadius = Math.max(0.05, width) * 0.5;
  }

  /** Points accepted after dedupe. */
  get size(): number {
    return this.pts.length;
  }

  /** Raw points consumed; lets a caller resume feeding from a growing list. */
  get consumed(): number {
    return this.fed;
  }

  reset(width: number): void {
    this.baseRadius = Math.max(0.05, width) * 0.5;
    this.pts.length = 0;
    this.radii.length = 0;
    this.tx.length = 0;
    this.ty.length = 0;
    this.left.length = 0;
    this.right.length = 0;
    this.fed = 0;
  }

  /** Append one sample. Returns `false` when dedupe rejected it. */
  push(point: InkPoint): boolean {
    this.fed += 1;
    if (!Number.isFinite(point.x) || !Number.isFinite(point.y)) return false;
    const last = this.pts[this.pts.length - 1];
    if (last) {
      const dx = point.x - last.x;
      const dy = point.y - last.y;
      if (dx * dx + dy * dy < DEDUPE_EPSILON_SQ) return false;
    }
    const index = this.pts.length;
    this.pts.push(point);
    this.radii.push(radiusFor(this.baseRadius, point.pressure));
    this.tx.push(0);
    this.ty.push(0);
    this.left.push(NO_POINT);
    this.right.push(NO_POINT);
    this.retangent(index);
    // The former tail is now an interior vertex: its tangent must widen from
    // the one-sided end form to the centred form.
    if (index >= 1) this.retangent(index - 1);
    return true;
  }

  /** Append every not-yet-consumed point of a growing list. */
  feed(points: readonly InkPoint[]): void {
    for (let index = this.fed; index < points.length; index += 1) {
      const point = points[index];
      if (point) this.push(point);
    }
    // A caller may restart from a shorter list; stay consistent with it.
    if (this.fed > points.length) this.fed = points.length;
  }

  private retangent(index: number): void {
    const pts = this.pts;
    const count = pts.length;
    const point = pts[index]!;
    let dx = 1;
    let dy = 0;
    if (count > 1) {
      if (index === 0) {
        const next = pts[1]!;
        dx = next.x - point.x;
        dy = next.y - point.y;
      } else if (index === count - 1) {
        const previous = pts[count - 2]!;
        dx = point.x - previous.x;
        dy = point.y - previous.y;
      } else {
        const previous = pts[index - 1]!;
        const next = pts[index + 1]!;
        dx = next.x - previous.x;
        dy = next.y - previous.y;
      }
    }
    const length = Math.hypot(dx, dy) || 1;
    const tx = dx / length;
    const ty = dy / length;
    this.tx[index] = tx;
    this.ty[index] = ty;
    const radius = this.radii[index]!;
    // Normal is (-ty, tx), matching `strokeOutline`.
    this.left[index] = [point.x - ty * radius, point.y + tx * radius];
    this.right[index] = [point.x + ty * radius, point.y - tx * radius];
  }

  /** Batch-equivalent polygon; must equal `strokeOutline` for the same input. */
  polygon(): number[][] {
    const count = this.pts.length;
    if (count === 0) return [];
    if (count === 1) {
      const only = this.pts[0]!;
      return circle(only.x, only.y, this.radii[0]!);
    }
    const polygon: number[][] = this.left.map((point) => [point[0]!, point[1]!]);
    const end = this.pts[count - 1]!;
    const endRadius = this.radii[count - 1]!;
    const endLeftAngle = Math.atan2(this.ty[count - 1]!, this.tx[count - 1]!) + Math.PI / 2;
    for (let index = 1; index <= CAP_SEGMENTS; index += 1) {
      const angle = endLeftAngle - (index * Math.PI) / CAP_SEGMENTS;
      polygon.push([end.x + endRadius * Math.cos(angle), end.y + endRadius * Math.sin(angle)]);
    }
    for (let index = this.right.length - 1; index >= 0; index -= 1) {
      const point = this.right[index]!;
      polygon.push([point[0]!, point[1]!]);
    }
    const start = this.pts[0]!;
    const startRadius = this.radii[0]!;
    const startRightAngle = Math.atan2(this.ty[0]!, this.tx[0]!) - Math.PI / 2;
    for (let index = 1; index <= CAP_SEGMENTS; index += 1) {
      const angle = startRightAngle - (index * Math.PI) / CAP_SEGMENTS;
      polygon.push([
        start.x + startRadius * Math.cos(angle),
        start.y + startRadius * Math.sin(angle),
      ]);
    }
    const first = polygon[0];
    const last = polygon[polygon.length - 1];
    if (
      first &&
      last &&
      Math.hypot(first[0]! - last[0]!, first[1]! - last[1]!) < 0.02
    ) {
      polygon.pop();
    }
    return polygon;
  }

  /** Trace the current outline without allocating a polygon. */
  trace(ctx: PathSink): void {
    const count = this.pts.length;
    if (count === 0) return;
    ctx.beginPath();
    if (count === 1) {
      const only = this.pts[0]!;
      const radius = this.radii[0]!;
      const segments = 20;
      for (let index = 0; index < segments; index += 1) {
        const angle = (index / segments) * Math.PI * 2;
        const x = only.x + Math.cos(angle) * radius;
        const y = only.y + Math.sin(angle) * radius;
        if (index === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.closePath();
      return;
    }
    const first = this.left[0]!;
    ctx.moveTo(first[0]!, first[1]!);
    for (let index = 1; index < count; index += 1) {
      const point = this.left[index]!;
      ctx.lineTo(point[0]!, point[1]!);
    }
    const end = this.pts[count - 1]!;
    const endRadius = this.radii[count - 1]!;
    const endLeftAngle = Math.atan2(this.ty[count - 1]!, this.tx[count - 1]!) + Math.PI / 2;
    for (let index = 1; index <= CAP_SEGMENTS; index += 1) {
      const angle = endLeftAngle - (index * Math.PI) / CAP_SEGMENTS;
      ctx.lineTo(end.x + endRadius * Math.cos(angle), end.y + endRadius * Math.sin(angle));
    }
    for (let index = count - 1; index >= 0; index -= 1) {
      const point = this.right[index]!;
      ctx.lineTo(point[0]!, point[1]!);
    }
    const start = this.pts[0]!;
    const startRadius = this.radii[0]!;
    const startRightAngle = Math.atan2(this.ty[0]!, this.tx[0]!) - Math.PI / 2;
    for (let index = 1; index <= CAP_SEGMENTS; index += 1) {
      const angle = startRightAngle - (index * Math.PI) / CAP_SEGMENTS;
      ctx.lineTo(start.x + startRadius * Math.cos(angle), start.y + startRadius * Math.sin(angle));
    }
    ctx.closePath();
  }
}
