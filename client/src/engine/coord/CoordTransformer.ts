/**
 * Invariant 1: the only legal screen ⇄ canonical-PDF-user-space conversion.
 * Canonical space is unrotated, y-up, origin at the CropBox lower-left corner,
 * unit = PDF point. Screen space is CSS pixels, y-down, origin at canvas top-left.
 */

export type Rotation = 0 | 90 | 180 | 270;

export interface PageBox {
  index: number;
  /** CropBox in absolute PDF coordinates: [x0, y0, x1, y1]. */
  crop: readonly [number, number, number, number];
  rotation: Rotation;
}

export interface Viewport {
  /** CSS px per PDF point. */
  scale: number;
  panX: number;
  panY: number;
}

export interface Point {
  x: number;
  y: number;
}

export interface Rect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export const COORD_QUANTUM = 0.001;
export const MIN_SCALE = 0.1;
export const MAX_SCALE = 40;

export function normalizeRotation(value: number): Rotation {
  const normalized = ((Math.round(value) % 360) + 360) % 360;
  if (normalized >= 45 && normalized <= 134) return 90;
  if (normalized >= 135 && normalized <= 224) return 180;
  if (normalized >= 225 && normalized <= 314) return 270;
  return 0;
}

export class CoordTransformer {
  readonly page: PageBox;

  private viewport: Viewport;

  constructor(page: PageBox, viewport: Viewport = { scale: 1, panX: 0, panY: 0 }) {
    this.page = { ...page, rotation: normalizeRotation(page.rotation) };
    this.viewport = { ...viewport };
  }

  get width(): number {
    return Math.abs(this.page.crop[2] - this.page.crop[0]);
  }

  get height(): number {
    return Math.abs(this.page.crop[3] - this.page.crop[1]);
  }

  /** Display-space size after `/Rotate`. */
  get displaySize(): { width: number; height: number } {
    return this.page.rotation === 90 || this.page.rotation === 270
      ? { width: this.height, height: this.width }
      : { width: this.width, height: this.height };
  }

  get rotation(): Rotation {
    return this.page.rotation;
  }

  get scale(): number {
    return this.viewport.scale;
  }

  get pan(): Point {
    return { x: this.viewport.panX, y: this.viewport.panY };
  }

  setViewport(viewport: Viewport): void {
    this.viewport = { ...viewport, scale: clamp(viewport.scale, MIN_SCALE, MAX_SCALE) };
  }

  /** Canonical (C) → display (D), both y-up. */
  toDisplay(u: number, v: number): Point {
    const w = this.width;
    const h = this.height;
    switch (this.page.rotation) {
      case 90:
        return { x: v, y: w - u };
      case 180:
        return { x: w - u, y: h - v };
      case 270:
        return { x: h - v, y: u };
      default:
        return { x: u, y: v };
    }
  }

  /** Display (D) → canonical (C). */
  toCanonical(dx: number, dy: number): Point {
    const w = this.width;
    const h = this.height;
    switch (this.page.rotation) {
      case 90:
        return { x: w - dy, y: dx };
      case 180:
        return { x: w - dx, y: h - dy };
      case 270:
        return { x: dy, y: h - dx };
      default:
        return { x: dx, y: dy };
    }
  }

  /** Canvas-local CSS px → canonical PDF points (quantized). */
  screenToCanonical(x: number, y: number): Point {
    const { scale, panX, panY } = this.viewport;
    const dx = (x - panX) / scale;
    const dy = this.displaySize.height - (y - panY) / scale;
    const point = this.toCanonical(dx, dy);
    return { x: quantize(point.x), y: quantize(point.y) };
  }

  /** Canonical PDF points → canvas-local CSS px. */
  canonicalToScreen(u: number, v: number): Point {
    const display = this.toDisplay(u, v);
    return {
      x: display.x * this.viewport.scale + this.viewport.panX,
      y: (this.displaySize.height - display.y) * this.viewport.scale + this.viewport.panY,
    };
  }

  /**
   * Affine matrix mapping canonical points to CSS pixels:
   * [a b c d e f] with x' = a*x + c*y + e, y' = b*x + d*y + f.
   * Derived from three sample points so every rotation is covered by one path.
   */
  canonicalMatrix(): [number, number, number, number, number, number] {
    const origin = this.canonicalToScreen(0, 0);
    const unitX = this.canonicalToScreen(1, 0);
    const unitY = this.canonicalToScreen(0, 1);
    return [
      unitX.x - origin.x,
      unitX.y - origin.y,
      unitY.x - origin.x,
      unitY.y - origin.y,
      origin.x,
      origin.y,
    ];
  }

  screenRectToCanonical(rect: Rect): [number, number, number, number] {
    const corners = [
      this.screenToCanonical(rect.x, rect.y),
      this.screenToCanonical(rect.x + rect.width, rect.y),
      this.screenToCanonical(rect.x, rect.y + rect.height),
      this.screenToCanonical(rect.x + rect.width, rect.y + rect.height),
    ];
    const xs = corners.map((corner) => corner.x);
    const ys = corners.map((corner) => corner.y);
    const minX = Math.min(...xs);
    const minY = Math.min(...ys);
    return [minX, minY, Math.max(...xs) - minX, Math.max(...ys) - minY];
  }

  canonicalRectToScreen(rect: readonly [number, number, number, number]): Rect {
    const corners = [
      this.canonicalToScreen(rect[0], rect[1]),
      this.canonicalToScreen(rect[0] + rect[2], rect[1]),
      this.canonicalToScreen(rect[0], rect[1] + rect[3]),
      this.canonicalToScreen(rect[0] + rect[2], rect[1] + rect[3]),
    ];
    const xs = corners.map((corner) => corner.x);
    const ys = corners.map((corner) => corner.y);
    const minX = Math.min(...xs);
    const minY = Math.min(...ys);
    return { x: minX, y: minY, width: Math.max(...xs) - minX, height: Math.max(...ys) - minY };
  }
}

export function quantize(value: number): number {
  return Math.round(value / COORD_QUANTUM) * COORD_QUANTUM;
}

export function clamp(value: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, value));
}
