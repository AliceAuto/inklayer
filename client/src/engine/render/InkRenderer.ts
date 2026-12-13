import { colorToCss, TOOL_ALPHA, type Stroke } from "../../model";
import { strokeOutline, type LiveOutline } from "./strokeOutline";

export type Ctx2D = CanvasRenderingContext2D | OffscreenCanvasRenderingContext2D;

/** `INK_GEOM_V1` parameters; must match `contracts/protocol.json`. */
export const INK_GEOM = {
  thinning: 0.6,
  smoothing: 0.5,
  streamline: 0.5,
  simulatePressure: false,
} as const;

export function outlineFor(stroke: Stroke): number[][] {
  return strokeOutline(stroke.points, stroke.width);
}

/**
 * Committed strokes are immutable, so their outline can be reused across every
 * viewport repaint. Bound by total outline points as well as entry count: a
 * handful of very long strokes should not be able to pin hundreds of megabytes.
 */
const OUTLINE_CACHE_LIMIT = 4096;
const OUTLINE_POINTS_LIMIT = 400_000;
const outlineCache = new Map<string, number[][]>();
let cachedOutlinePoints = 0;

function cachedOutline(stroke: Stroke): number[][] {
  const key = `${stroke.id}:${stroke.points.length}:${stroke.width}`;
  const cached = outlineCache.get(key);
  if (cached) return cached;
  const outline = outlineFor(stroke);
  outlineCache.set(key, outline);
  cachedOutlinePoints += outline.length;
  while (
    outlineCache.size > OUTLINE_CACHE_LIMIT ||
    cachedOutlinePoints > OUTLINE_POINTS_LIMIT
  ) {
    const first = outlineCache.keys().next();
    if (first.done) break;
    const evicted = outlineCache.get(first.value);
    outlineCache.delete(first.value);
    cachedOutlinePoints -= evicted?.length ?? 0;
  }
  return outline;
}

export function clearOutlineCache(): void {
  outlineCache.clear();
  cachedOutlinePoints = 0;
}

function tracePath(ctx: Ctx2D, outline: readonly number[][]): void {
  if (outline.length < 2) return;
  const first = outline[0];
  if (!first) return;
  ctx.beginPath();
  ctx.moveTo(first[0] ?? 0, first[1] ?? 0);
  for (let index = 1; index < outline.length; index += 1) {
    const point = outline[index];
    if (point) ctx.lineTo(point[0] ?? 0, point[1] ?? 0);
  }
  ctx.closePath();
}

/**
 * Draw one stroke. `matrix` maps canonical PDF points to CSS pixels; the
 * canvas context is assumed to already be scaled by `dpr`.
 */
export function drawStroke(
  ctx: Ctx2D,
  stroke: Stroke,
  matrix: readonly [number, number, number, number, number, number],
  dpr: number,
  alphaOverride?: number,
): void {
  paintOutline(ctx, stroke, outlineFor(stroke), matrix, dpr, alphaOverride);
}

function paintOutline(
  ctx: Ctx2D,
  stroke: Stroke,
  outline: readonly number[][],
  matrix: readonly [number, number, number, number, number, number],
  dpr: number,
  alphaOverride?: number,
): void {
  if (outline.length < 3) return;
  ctx.save();
  const [a, b, c, d, e, f] = matrix;
  ctx.setTransform(dpr * a, dpr * b, dpr * c, dpr * d, dpr * e, dpr * f);
  const alpha = alphaOverride ?? TOOL_ALPHA[stroke.tool];
  ctx.fillStyle = colorToCss(stroke.color, alpha);
  tracePath(ctx, outline);
  ctx.fill();
  ctx.restore();
}

/** Redraw every stroke into a cleared `ink` layer. */
export function drawStrokes(
  ctx: Ctx2D,
  strokes: readonly Stroke[],
  matrix: readonly [number, number, number, number, number, number],
  dpr: number,
): void {
  for (const stroke of strokes) {
    paintOutline(ctx, stroke, cachedOutline(stroke), matrix, dpr);
  }
}

/** Draw an in-progress stroke without committing it. */
export function drawLiveStroke(
  ctx: Ctx2D,
  stroke: Stroke,
  matrix: readonly [number, number, number, number, number, number],
  dpr: number,
  alpha = 0.9,
): void {
  drawStroke(ctx, stroke, matrix, dpr, alpha);
}

/**
 * Paint the stroke under the pen from its incremental outline.
 *
 * The live stroke grows every frame, so rebuilding its polygon with
 * `strokeOutline` (dedupe + tangents + polygon allocation over all points)
 * makes the pen heavier the longer the stroke gets. `LiveOutline` keeps the
 * sides cached and only re-derives the two tail vertices, so this costs the
 * same for point 10 and point 8000 — the fill stays the only O(pixels) part.
 */
export function paintLiveOutline(
  ctx: Ctx2D,
  outline: LiveOutline,
  matrix: readonly [number, number, number, number, number, number],
  dpr: number,
  color: number,
  alpha: number,
): void {
  if (outline.size === 0) return;
  ctx.save();
  const [a, b, c, d, e, f] = matrix;
  ctx.setTransform(dpr * a, dpr * b, dpr * c, dpr * d, dpr * e, dpr * f);
  ctx.fillStyle = colorToCss(color, alpha);
  outline.trace(ctx);
  ctx.fill();
  ctx.restore();
}
