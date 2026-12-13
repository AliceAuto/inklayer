/** Two-finger pan/pinch math, rotation-aware via `CoordTransformer`. */

import {
  CoordTransformer,
  clamp,
  MAX_SCALE,
  MIN_SCALE,
  type PageBox,
  type Point,
  type Viewport,
} from "./coord/CoordTransformer";

/**
 * Compute a viewport after a pinch/pan gesture.
 *
 * `startMid`/`currentMid` are canvas-local CSS pixels; `ratio` is the change in
 * finger distance. The canonical point under the initial midpoint stays under
 * the current midpoint, so the content tracks the gesture exactly.
 */
export function pinchToViewport(
  page: PageBox,
  startViewport: Viewport,
  startMid: Point,
  currentMid: Point,
  ratio: number,
): Viewport {
  const scale = clamp(startViewport.scale * ratio, MIN_SCALE, MAX_SCALE);
  const before = new CoordTransformer(page, startViewport);
  const anchor = before.screenToCanonical(startMid.x, startMid.y);
  const after = new CoordTransformer(page, { scale, panX: 0, panY: 0 });
  const mapped = after.canonicalToScreen(anchor.x, anchor.y);
  return {
    scale,
    panX: currentMid.x - mapped.x,
    panY: currentMid.y - mapped.y,
  };
}

export function midpoint(a: Point, b: Point): Point {
  return { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 };
}

export function distance(a: Point, b: Point): number {
  return Math.hypot(a.x - b.x, a.y - b.y);
}
