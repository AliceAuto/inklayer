/**
 * Three-layer canvas pipeline: PDF base, committed ink, transient UI.
 *
 * Each layer is an `OffscreenCanvas` when the browser supports it (fallback:
 * a detached `<canvas>`), composited into one visible canvas. Keeping the base
 * layer offscreen means a moving pen never forces the PDF tiles to re-decode.
 */

import type { Ctx2D } from "./InkRenderer";

export type LayerName = "base" | "ink" | "ui";

/** Rectangle in device pixels (the backing-store space of every layer). */
export interface DeviceRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

type Surface = OffscreenCanvas | HTMLCanvasElement;

const ANDROID_WEBVIEW = typeof navigator !== "undefined" && /Android/i.test(navigator.userAgent);

/** High-DPI tablets otherwise allocate 3× canvases for little visual gain. */
function preferredDpr(): number {
  const raw = (typeof window !== "undefined" ? window.devicePixelRatio : 1) || 1;
  return ANDROID_WEBVIEW ? Math.min(raw, 2) : raw;
}

function createSurface(width: number, height: number): Surface {
  if (typeof OffscreenCanvas !== "undefined") {
    return new OffscreenCanvas(width, height);
  }
  const canvas = document.createElement("canvas");
  canvas.width = width;
  canvas.height = height;
  return canvas;
}

function context2d(surface: Surface): Ctx2D {
  const context = surface.getContext("2d");
  if (!context) {
    throw new Error("2D canvas context is unavailable");
  }
  return context as Ctx2D;
}

export class TriLayerCanvas {
  readonly element: HTMLCanvasElement;

  private readonly surfaces: Record<LayerName, Surface>;

  private readonly contexts: Record<LayerName, Ctx2D>;

  private readonly display: CanvasRenderingContext2D;

  private cssWidth = 1;

  private cssHeight = 1;

  private devicePixelRatio = 1;

  /** Scale of the temporary CSS transform used during pan/zoom previews. */
  private previewScale = 1;

  private previewTranslateX = 0;

  private previewTranslateY = 0;

  private resizeGeneration = 0;

  constructor(container: HTMLElement) {
    this.element = document.createElement("canvas");
    this.element.className = "inklayer-surface";
    this.element.style.touchAction = "none";
    this.element.style.width = "100%";
    this.element.style.height = "100%";
    this.element.style.display = "block";
    container.appendChild(this.element);

    const displayContext = this.element.getContext("2d", {
      alpha: true,
      // Low-latency presentation for stylus input; ignored where unsupported.
      desynchronized: true,
    });
    if (!displayContext) {
      throw new Error("2D canvas context is unavailable");
    }
    this.display = displayContext;

    this.surfaces = {
      base: createSurface(1, 1),
      ink: createSurface(1, 1),
      ui: createSurface(1, 1),
    };
    this.contexts = {
      base: context2d(this.surfaces.base),
      ink: context2d(this.surfaces.ink),
      ui: context2d(this.surfaces.ui),
    };
  }

  get dpr(): number {
    return this.devicePixelRatio;
  }

  get width(): number {
    return this.cssWidth;
  }

  get height(): number {
    return this.cssHeight;
  }

  get generation(): number {
    return this.resizeGeneration;
  }

  /** Resize all buffers; returns `true` when the backing size changed. */
  resize(cssWidth: number, cssHeight: number, dpr = preferredDpr()): boolean {
    const pixelWidth = Math.max(1, Math.round(cssWidth * dpr));
    const pixelHeight = Math.max(1, Math.round(cssHeight * dpr));
    const changed =
      this.element.width !== pixelWidth ||
      this.element.height !== pixelHeight ||
      this.devicePixelRatio !== dpr;
    this.cssWidth = cssWidth;
    this.cssHeight = cssHeight;
    this.devicePixelRatio = dpr;
    if (changed) {
      this.resizeGeneration += 1;
      this.element.width = pixelWidth;
      this.element.height = pixelHeight;
      for (const name of ["base", "ink", "ui"] as const) {
        this.surfaces[name].width = pixelWidth;
        this.surfaces[name].height = pixelHeight;
        const ctx = this.contexts[name];
        ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
        ctx.clearRect(0, 0, cssWidth, cssHeight);
      }
      this.display.setTransform(dpr, 0, 0, dpr, 0, 0);
      this.display.clearRect(0, 0, cssWidth, cssHeight);
    }
    return changed;
  }

  context(layer: LayerName): Ctx2D {
    return this.contexts[layer];
  }

  clear(layer: LayerName): void {
    const ctx = this.contexts[layer];
    ctx.save();
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, this.surfaces[layer].width, this.surfaces[layer].height);
    ctx.restore();
  }

  /** Clear only `rect` (device pixels) of one layer. */
  clearRect(layer: LayerName, rect: DeviceRect): void {
    const ctx = this.contexts[layer];
    ctx.save();
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(rect.x, rect.y, rect.width, rect.height);
    ctx.restore();
  }

  clearAll(): void {
    this.clear("base");
    this.clear("ink");
    this.clear("ui");
    this.composite();
  }

  /** Blit base → ink → ui onto the visible canvas. */
  composite(): void {
    const display = this.display;
    display.save();
    display.setTransform(1, 0, 0, 1, 0, 0);
    display.clearRect(0, 0, this.element.width, this.element.height);
    display.setTransform(this.devicePixelRatio, 0, 0, this.devicePixelRatio, 0, 0);
    display.drawImage(this.surfaces.base, 0, 0, this.cssWidth, this.cssHeight);
    display.drawImage(this.surfaces.ink, 0, 0, this.cssWidth, this.cssHeight);
    display.drawImage(this.surfaces.ui, 0, 0, this.cssWidth, this.cssHeight);
    display.restore();
  }

  /**
   * Partial `composite`: rebuild only `rect` (device pixels), 1:1, so the
   * remaining display pixels keep their previous content. Used while a stroke
   * is growing — a full three-layer blit per stylus sample on a 4K/DPR-2 canvas
   * is what turns "ink follows the pen" into a visible trail. The caller is
   * responsible for ensuring only the ui layer changed inside `rect`.
   */
  compositeRect(rect: DeviceRect): void {
    const x = Math.max(0, Math.floor(rect.x));
    const y = Math.max(0, Math.floor(rect.y));
    const right = Math.min(this.element.width, Math.ceil(rect.x + rect.width));
    const bottom = Math.min(this.element.height, Math.ceil(rect.y + rect.height));
    if (right <= x || bottom <= y) return;
    const width = right - x;
    const height = bottom - y;
    const display = this.display;
    display.save();
    display.setTransform(1, 0, 0, 1, 0, 0);
    display.clearRect(x, y, width, height);
    display.drawImage(this.surfaces.base, x, y, width, height, x, y, width, height);
    display.drawImage(this.surfaces.ink, x, y, width, height, x, y, width, height);
    display.drawImage(this.surfaces.ui, x, y, width, height, x, y, width, height);
    display.restore();
  }

  /** Current PDF base bitmap, used as a low-res placeholder while sharpening. */
  baseImage(): CanvasImageSource {
    return this.surfaces.base;
  }

  /** Canvas-local CSS coordinates for a pointer/mouse event. */
  eventPoint(event: { clientX: number; clientY: number }): { x: number; y: number } {
    const rect = this.element.getBoundingClientRect();
    // While a preview transform is active the element's box is already scaled;
    // undo it so gestures keep working in the canvas' own CSS pixels.
    return {
      x: (event.clientX - rect.left) / this.previewScale,
      y: (event.clientY - rect.top) / this.previewScale,
    };
  }

  /** Coordinates in the currently displayed (preview-transformed) space. */
  displayPoint(event: { clientX: number; clientY: number }): { x: number; y: number } {
    const rect = this.element.getBoundingClientRect();
    return { x: event.clientX - rect.left, y: event.clientY - rect.top };
  }

  /** Same as `displayPoint`, for an already-extracted client-space point. */
  displayClientPoint(point: { x: number; y: number }): { x: number; y: number } {
    const rect = this.element.getBoundingClientRect();
    return { x: point.x - rect.left, y: point.y - rect.top };
  }

  /**
   * Coordinates in the viewport currently being displayed, i.e. local canvas
   * space *including* the preview translation. Gesture anchors must use this:
   * `displayPoint` excludes the translation because a drawing point has to
   * remain expressed in the old bitmap's space.
   */
  targetPoint(event: { clientX: number; clientY: number }): { x: number; y: number } {
    const rect = this.element.getBoundingClientRect();
    return {
      x: event.clientX - rect.left + this.previewTranslateX,
      y: event.clientY - rect.top + this.previewTranslateY,
    };
  }

  /** Same as `targetPoint`, for an already-extracted client-space point. */
  targetClientPoint(point: { x: number; y: number }): { x: number; y: number } {
    const rect = this.element.getBoundingClientRect();
    return {
      x: point.x - rect.left + this.previewTranslateX,
      y: point.y - rect.top + this.previewTranslateY,
    };
  }

  /**
   * Apply a temporary CSS transform so pan/pinch can move the already-rendered
   * canvas at display refresh rate without re-fetching tiles per frame. The
   * transform is expressed in canvas CSS pixels and must be cleared with
   * `clearPreviewTransform()` once the viewport is committed.
   */
  setPreviewTransform(
    scale: number,
    translateX: number,
    translateY: number,
  ): void {
    this.previewScale = scale > 0 ? scale : 1;
    this.previewTranslateX = translateX;
    this.previewTranslateY = translateY;
    this.element.style.transformOrigin = "0 0";
    this.element.style.transform = `translate3d(${translateX}px, ${translateY}px, 0) scale(${this.previewScale})`;
    this.element.style.willChange = "transform";
  }

  clearPreviewTransform(): void {
    if (
      this.previewScale === 1 &&
      this.previewTranslateX === 0 &&
      this.previewTranslateY === 0 &&
      this.element.style.transform === ""
    ) {
      return;
    }
    this.previewScale = 1;
    this.previewTranslateX = 0;
    this.previewTranslateY = 0;
    this.element.style.transform = "";
    this.element.style.transformOrigin = "";
    this.element.style.willChange = "";
  }

  destroy(): void {
    this.clearPreviewTransform();
    this.element.remove();
  }
}
