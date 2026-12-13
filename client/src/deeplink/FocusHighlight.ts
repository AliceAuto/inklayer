/**
 * Deep-link focus overlay: a spotlight that dims everything outside the target,
 * an ink frame that draws itself on, corner brackets and an expanding ring.
 * Pure drawing code — the timing lives in `ViewportFocusAnimator`.
 */

import type { Rect } from "../engine/coord/CoordTransformer";
import { outlineFor, type Ctx2D } from "../engine/render/InkRenderer";
import type { Stroke } from "../model";

export interface FocusFrame {
  /** Target rectangle in canvas CSS pixels. */
  rect: Rect;
  /** Contract breathing opacity (0.15 .. 0.55, then fading to 0). */
  alpha: number;
  /** 0..1 progress of the frame draw-on. */
  draw: number;
  /** 0..1 progress inside the current breathing cycle (drives the ring). */
  pulse: number;
}

/** Accent blue, kept in sync with `--accent` in styles.css. */
export const FOCUS_RGB = "37, 99, 235";

const MAX_ALPHA = 0.55;

function roundedRectPath(
  ctx: Ctx2D,
  x: number,
  y: number,
  width: number,
  height: number,
  radius: number,
): void {
  const r = Math.max(0, Math.min(radius, width / 2, height / 2));
  ctx.moveTo(x + r, y);
  ctx.arcTo(x + width, y, x + width, y + height, r);
  ctx.arcTo(x + width, y + height, x, y + height, r);
  ctx.arcTo(x, y + height, x, y, r);
  ctx.arcTo(x, y, x + width, y, r);
  ctx.closePath();
}

export interface FocusViewport {
  width: number;
  height: number;
}

/** Draw one frame of the focus overlay. The context must already be DPR-scaled. */
export function drawFocusFrame(
  ctx: Ctx2D,
  frame: FocusFrame,
  viewport: FocusViewport,
): void {
  const { rect, draw, pulse } = frame;
  const strength = Math.max(0, Math.min(1, frame.alpha / MAX_ALPHA));
  if (strength <= 0.001) return;

  const radius = 10;
  const inflate = 6;

  ctx.save();

  // Spotlight: dim everything outside the target.
  ctx.beginPath();
  ctx.rect(0, 0, viewport.width, viewport.height);
  roundedRectPath(
    ctx,
    rect.x - inflate,
    rect.y - inflate,
    rect.width + inflate * 2,
    rect.height + inflate * 2,
    radius,
  );
  ctx.fillStyle = `rgba(8, 11, 16, ${(0.32 * strength).toFixed(3)})`;
  ctx.fill("evenodd");

  // Expanding ring, one per breathing cycle.
  if (pulse > 0 && pulse < 1) {
    const spread = inflate + pulse * 16;
    ctx.beginPath();
    roundedRectPath(
      ctx,
      rect.x - spread,
      rect.y - spread,
      rect.width + spread * 2,
      rect.height + spread * 2,
      radius + pulse * 10,
    );
    ctx.strokeStyle = `rgba(${FOCUS_RGB}, ${((1 - pulse) * 0.42 * strength).toFixed(3)})`;
    ctx.lineWidth = 1.5;
    ctx.stroke();
  }

  // Frame, drawn on along its perimeter.
  const perimeter = 2 * (rect.width + rect.height) + 4 * radius;
  ctx.beginPath();
  roundedRectPath(
    ctx,
    rect.x - inflate,
    rect.y - inflate,
    rect.width + inflate * 2,
    rect.height + inflate * 2,
    radius,
  );
  ctx.setLineDash([Math.max(0.001, perimeter * draw), perimeter * 2]);
  ctx.shadowColor = `rgba(${FOCUS_RGB}, ${(0.55 * strength).toFixed(3)})`;
  ctx.shadowBlur = 14;
  ctx.strokeStyle = `rgba(${FOCUS_RGB}, ${(0.3 + 0.5 * strength).toFixed(3)})`;
  ctx.lineWidth = 2;
  ctx.stroke();
  ctx.setLineDash([]);
  ctx.shadowBlur = 0;
  ctx.shadowColor = "transparent";

  // Corner brackets: always fully drawn, they only fade with the frame.
  const bracket = Math.max(10, Math.min(26, Math.min(rect.width, rect.height) * 0.24));
  const left = rect.x - inflate;
  const top = rect.y - inflate;
  const right = rect.x + rect.width + inflate;
  const bottom = rect.y + rect.height + inflate;
  ctx.beginPath();
  ctx.moveTo(left, top + bracket);
  ctx.lineTo(left, top + radius * 0.4);
  ctx.quadraticCurveTo(left, top, left + radius * 0.4, top);
  ctx.lineTo(left + bracket, top);
  ctx.moveTo(right - bracket, top);
  ctx.lineTo(right - radius * 0.4, top);
  ctx.quadraticCurveTo(right, top, right, top + radius * 0.4);
  ctx.lineTo(right, top + bracket);
  ctx.moveTo(right, bottom - bracket);
  ctx.lineTo(right, bottom - radius * 0.4);
  ctx.quadraticCurveTo(right, bottom, right - radius * 0.4, bottom);
  ctx.lineTo(right - bracket, bottom);
  ctx.moveTo(left + bracket, bottom);
  ctx.lineTo(left + radius * 0.4, bottom);
  ctx.quadraticCurveTo(left, bottom, left, bottom - radius * 0.4);
  ctx.lineTo(left, bottom - bracket);
  ctx.strokeStyle = `rgba(${FOCUS_RGB}, ${strength.toFixed(3)})`;
  ctx.lineWidth = 3;
  ctx.lineCap = "round";
  ctx.lineJoin = "round";
  ctx.stroke();

  ctx.restore();
}

/** Pulse the outline of the strokes a deep link points at. */
export function drawStrokePulse(
  ctx: Ctx2D,
  strokes: readonly Stroke[],
  matrix: readonly [number, number, number, number, number, number],
  dpr: number,
  alpha: number,
  widthPx = 2.5,
): void {
  if (strokes.length === 0 || alpha <= 0.001) return;
  const [a, b, c, d, e, f] = matrix;
  const scale = Math.hypot(a, b) || 1;
  ctx.save();
  ctx.setTransform(dpr * a, dpr * b, dpr * c, dpr * d, dpr * e, dpr * f);
  ctx.lineWidth = widthPx / scale;
  ctx.lineJoin = "round";
  ctx.strokeStyle = `rgba(${FOCUS_RGB}, ${Math.min(1, alpha).toFixed(3)})`;
  for (const stroke of strokes) {
    const outline = outlineFor(stroke);
    if (outline.length < 3) continue;
    ctx.beginPath();
    const first = outline[0];
    if (!first) continue;
    ctx.moveTo(first[0] ?? 0, first[1] ?? 0);
    for (let index = 1; index < outline.length; index += 1) {
      const point = outline[index];
      if (point) ctx.lineTo(point[0] ?? 0, point[1] ?? 0);
    }
    ctx.closePath();
    ctx.stroke();
  }
  ctx.restore();
}
