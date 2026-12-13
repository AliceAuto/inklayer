/**
 * Deep-link viewport focus:
 *   - 15% breathing margin around the target rect
 *   - 420 ms smooth zoom/pan with cubic-bezier(0.22, 1, 0.36, 1)
 *   - 1.8 s breathing highlight (0.15 → 0.55 → 0.15, 900 ms period), then a
 *     300 ms fade-out
 *
 * The animator only produces frames; `FocusHighlight` draws them.
 */

import { CoordTransformer, type Viewport } from "../engine/coord/CoordTransformer";
import type { FocusFrame } from "./FocusHighlight";

export type { FocusFrame } from "./FocusHighlight";

export const FOCUS_MARGIN_RATIO = 0.15;
export const FOCUS_DURATION_MS = 420;
export const HIGHLIGHT_DURATION_MS = 1800;
export const HIGHLIGHT_FADE_MS = 300;
/** One breathing cycle; two cycles fill `HIGHLIGHT_DURATION_MS`. */
export const BREATH_PERIOD_MS = 900;
/** The frame draws itself on during the first moments of the highlight. */
export const FOCUS_DRAW_MS = 260;
/** Contract easing for the zoom/pan (ARCHITECTURE §11.9). */
export const FOCUS_EASE = [0.22, 1, 0.36, 1] as const;

export interface FocusOptions {
  viewportWidth: number;
  viewportHeight: number;
  minScale?: number;
  maxScale?: number;
}

/** CSS `cubic-bezier()` as a JS easing function. */
export function cubicBezier(x1: number, y1: number, x2: number, y2: number): (t: number) => number {
  const cx = 3 * x1;
  const bx = 3 * (x2 - x1) - cx;
  const ax = 1 - cx - bx;
  const cy = 3 * y1;
  const by = 3 * (y2 - y1) - cy;
  const ay = 1 - cy - by;
  const sampleX = (t: number): number => ((ax * t + bx) * t + cx) * t;
  const sampleY = (t: number): number => ((ay * t + by) * t + cy) * t;
  const slopeX = (t: number): number => (3 * ax * t + 2 * bx) * t + cx;

  return (x: number): number => {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    let t = x;
    for (let attempt = 0; attempt < 8; attempt += 1) {
      const error = sampleX(t) - x;
      if (Math.abs(error) < 1e-6) return sampleY(t);
      const slope = slopeX(t);
      if (Math.abs(slope) < 1e-6) break;
      t -= error / slope;
    }
    let low = 0;
    let high = 1;
    t = x;
    for (let attempt = 0; attempt < 24; attempt += 1) {
      const value = sampleX(t);
      if (Math.abs(value - x) < 1e-6) break;
      if (value < x) low = t;
      else high = t;
      t = (low + high) / 2;
    }
    return sampleY(t);
  };
}

const easeFocus = cubicBezier(FOCUS_EASE[0], FOCUS_EASE[1], FOCUS_EASE[2], FOCUS_EASE[3]);

/** Compute the viewport that centers `rect` with a 15% margin on every side. */
export function computeFocusViewport(
  transformer: CoordTransformer,
  rect: readonly [number, number, number, number],
  options: FocusOptions,
): Viewport {
  const probe = new CoordTransformer(transformer.page, { scale: 1, panX: 0, panY: 0 });
  const screen = probe.canonicalRectToScreen(rect);

  const minScale = options.minScale ?? 0.1;
  const maxScale = options.maxScale ?? 40;
  const targetScale = Math.min(
    maxScale,
    Math.max(
      minScale,
      Math.min(
        options.viewportWidth / Math.max(1, screen.width * (1 + FOCUS_MARGIN_RATIO)),
        options.viewportHeight / Math.max(1, screen.height * (1 + FOCUS_MARGIN_RATIO)),
      ),
    ),
  );

  probe.setViewport({ scale: targetScale, panX: 0, panY: 0 });
  const scaledRect = probe.canonicalRectToScreen(rect);
  return {
    scale: targetScale,
    panX: options.viewportWidth / 2 - (scaledRect.x + scaledRect.width / 2),
    panY: options.viewportHeight / 2 - (scaledRect.y + scaledRect.height / 2),
  };
}

export interface ViewportFocusAnimatorOptions {
  getViewport: () => Viewport;
  setViewport: (viewport: Viewport) => void;
  /** Called once the zoom animation has finished, before the highlight. */
  onSettled?: () => void;
  drawHighlight?: (frame: FocusFrame | null) => void;
  reducedMotion?: () => boolean;
  onComplete?: () => void;
}

export class ViewportFocusAnimator {
  private readonly options: ViewportFocusAnimatorOptions;

  private token = 0;

  constructor(options: ViewportFocusAnimatorOptions) {
    this.options = options;
  }

  cancel(): void {
    this.token += 1;
    this.options.drawHighlight?.(null);
  }

  async focus(
    transformer: CoordTransformer,
    rect: readonly [number, number, number, number],
    viewportWidth: number,
    viewportHeight: number,
  ): Promise<void> {
    const token = ++this.token;
    const from = { ...this.options.getViewport() };
    const to = computeFocusViewport(transformer, rect, { viewportWidth, viewportHeight });
    const reduced = this.options.reducedMotion?.() ?? false;

    if (!reduced) {
      await this.animate(from, to, FOCUS_DURATION_MS, token);
    } else {
      this.options.setViewport(to);
    }
    if (token !== this.token) return;
    this.options.onSettled?.();

    await this.breathe(transformer, rect, token, reduced);
    if (token === this.token) this.options.onComplete?.();
  }

  private animate(from: Viewport, to: Viewport, duration: number, token: number): Promise<void> {
    return new Promise((resolve) => {
      const start = performance.now();
      const step = () => {
        if (token !== this.token) {
          resolve();
          return;
        }
        const elapsed = performance.now() - start;
        const t = Math.min(1, elapsed / duration);
        const eased = easeFocus(t);
        this.options.setViewport({
          // Zoom in log space so the perceived zoom rate stays even.
          scale: from.scale * (to.scale / from.scale) ** eased,
          panX: from.panX + (to.panX - from.panX) * eased,
          panY: from.panY + (to.panY - from.panY) * eased,
        });
        if (t >= 1) resolve();
        else requestAnimationFrame(step);
      };
      requestAnimationFrame(step);
    });
  }

  private breathe(
    transformer: CoordTransformer,
    rect: readonly [number, number, number, number],
    token: number,
    reduced: boolean,
  ): Promise<void> {
    return new Promise((resolve) => {
      const start = performance.now();
      const total = HIGHLIGHT_DURATION_MS + HIGHLIGHT_FADE_MS;
      const step = () => {
        if (token !== this.token) {
          resolve();
          return;
        }
        const elapsed = performance.now() - start;
        if (elapsed >= total) {
          this.options.drawHighlight?.(null);
          resolve();
          return;
        }
        const screenRect = transformer.canonicalRectToScreen(rect);
        const breathing = elapsed <= HIGHLIGHT_DURATION_MS;
        const cycle = (elapsed % BREATH_PERIOD_MS) / BREATH_PERIOD_MS;
        let alpha: number;
        let draw = 1;
        let pulse = 0;
        if (reduced) {
          // No motion: a steady frame that only fades out at the end.
          alpha = breathing
            ? 0.4
            : 0.4 * (1 - (elapsed - HIGHLIGHT_DURATION_MS) / HIGHLIGHT_FADE_MS);
        } else if (breathing) {
          alpha = 0.15 + 0.4 * (0.5 - 0.5 * Math.cos(cycle * Math.PI * 2));
          draw = Math.min(1, elapsed / FOCUS_DRAW_MS);
          pulse = cycle;
        } else {
          const fade = (elapsed - HIGHLIGHT_DURATION_MS) / HIGHLIGHT_FADE_MS;
          alpha = 0.15 * (1 - fade);
        }
        this.options.drawHighlight?.({ rect: screenRect, alpha, draw, pulse });
        requestAnimationFrame(step);
      };
      requestAnimationFrame(step);
    });
  }
}
