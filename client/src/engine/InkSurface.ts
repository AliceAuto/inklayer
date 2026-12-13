/**
 * Pointer → ink orchestrator: hardware palm rejection, coalesced sampling
 * events, object eraser, lasso selection and undo.
 */

import {
  TOOL_ALPHA,
  TOOL_CODE,
  TOOL_COLOR,
  TOOL_WIDTH,
  bboxOf,
  colorToCss,
  uuidv7,
  type InkPoint,
  type Stroke,
  type ToolName,
} from "../model";
import { CoordTransformer, type Point, type Viewport } from "./coord/CoordTransformer";
import { distance, midpoint, pinchToViewport } from "./gestures";
import { drawStroke, drawStrokes, paintLiveOutline } from "./render/InkRenderer";
import { LiveOutline } from "./render/strokeOutline";
import { TriLayerCanvas, type DeviceRect } from "./render/TriLayerCanvas";
import {
  buildObsidianLink,
  buildTree,
  eraseAt,
  strokesInLasso,
  translateStrokes,
  unionBbox,
} from "./spatial/SpatialTools";
import type { StrokeStore } from "../sync/StrokeStore";
import type { LiveStroke, SyncManager } from "../sync/SyncManager";
import type { TileSource } from "../pdf/TileSource";

export type Tool = ToolName | "eraser" | "lasso" | "text";

export interface InkSurfaceOptions {
  canvas: TriLayerCanvas;
  transformer: CoordTransformer;
  store: StrokeStore;
  sync: SyncManager;
  author: string;
  page: number;
  tileSource?: TileSource;
  getRevision?: () => { epoch: number; inkRev: number };
  onViewportChange?: (viewport: Viewport) => void;
  onSelectionChange?: (selection: Stroke[]) => void;
  /** Text tool clicked: canonical point plus canvas-local screen point. */
  onTextRequest?: (canonical: Point, screen: Point) => void;
  onBaseReady?: () => void;
}

interface UndoEntry {
  added: string[];
  deleted: string[];
}

interface ActiveStroke {
  id: string;
  tool: ToolName;
  points: InkPoint[];
  startedAt: number;
  color: number;
  width: number;
}

const PALM_WINDOW_MS = 500;
const PALM_CONTACT_PX = 60;
const ERASER_RADIUS_PT = 6;
const MAX_ACTIVE_POINTS = 8192;
/**
 * Smallest gap between two forced ui composites. Pointer events are delivered
 * ahead of the frame's rAF phase, so painting inside the move handler lands in
 * the *current* frame; the floor only stops 500–1000 Hz mice from compositing
 * the three layers several times per frame.
 */
const UI_PAINT_FLOOR_MS = 4;

/** The 16-byte id used by `INK_LIVE` frames. */
function wireStrokeId(id: string): string {
  return id.replace(/-/g, "").padEnd(32, "0").slice(0, 32);
}

export class InkSurface {
  private readonly canvas: TriLayerCanvas;

  private readonly transformer: CoordTransformer;

  private readonly store: StrokeStore;

  private readonly sync: SyncManager;

  private readonly options: InkSurfaceOptions;

  private tool: Tool = "pen";

  private brushWidth = TOOL_WIDTH.pen;

  private brushColor = TOOL_COLOR.pen;

  private pressureEma: number | null = null;

  private eraserRadius = ERASER_RADIUS_PT;

  private active: ActiveStroke | null = null;

  /** Incremental outline of the stroke under the pen, in canonical space. */
  private liveOutline: LiveOutline | null = null;

  /** Canonical bbox of the growing stroke; monotonic, used for dirty rects. */
  private liveBounds = { minX: 0, minY: 0, maxX: 0, maxY: 0 };

  private liveHasBounds = false;

  private lastUiPaintAt = 0;

  private lasso: Point[] = [];

  private selection: Stroke[] = [];

  private undoStack: UndoEntry[] = [];

  private lastPenAt = 0;

  private penDetected = false;

  private penActive = false;

  private erasing = false;

  private readonly remoteLive = new Map<string, { stroke: Stroke; timer: number }>();

  /** Own live-ink ids echoed by the server; never draw these twice. */
  private readonly selfLive = new Map<string, number>();

  private pointerId: number | null = null;

  /** Active touch contacts in raw client coordinates. */
  private readonly touchPoints = new Map<number, Point>();

  /**
   * Gesture starts in display space, but every subsequent sample is derived
   * from the raw client delta. The canvas itself is CSS-transformed during the
   * preview, so re-reading its bounding box each move would subtract the very
   * movement the gesture is supposed to apply.
   */
  private gesture: {
    startViewport: Viewport;
    startMid: Point;
    startClientMid: Point;
    startDistance: number;
  } | null = null;

  private panGesture: {
    startViewport: Viewport;
    startMid: Point;
    startClientMid: Point;
  } | null = null;

  private panPointerId: number | null = null;

  private unsubscribeStore: (() => void) | null = null;

  private readonly cleanup: (() => void)[] = [];

  private baseToken = 0;

  private baseAbort: AbortController | null = null;

  private baseStage: OffscreenCanvas | HTMLCanvasElement | null = null;

  private baseStageCtx: ReturnType<TriLayerCanvas["context"]> | null = null;

  private renderedViewport: Viewport | null = null;

  private baseGeneration = -1;

  private baseCompositeFrame = 0;

  private inkFrame = 0;

  private uiFrame = 0;

  private wheelCommitTimer: number | null = null;

  /** Viewport whose pixels are currently on the canvas during a CSS preview. */
  private previewBase: Viewport | null = null;

  private layerCache: { viewport: Viewport; transformer: CoordTransformer } | null = null;

  private eraserTree: ReturnType<typeof buildTree> | null = null;

  constructor(options: InkSurfaceOptions) {
    this.options = options;
    this.canvas = options.canvas;
    this.transformer = options.transformer;
    this.store = options.store;
    this.sync = options.sync;
    this.bindPointer();
    this.bindWheel();
    this.unsubscribeStore = this.store.observe(() => {
      this.eraserTree = null;
      this.scheduleInkRedraw();
      this.scheduleUiRedraw();
    });
  }

  get committed(): Stroke[] {
    return this.store.list(this.options.page);
  }

  get selected(): Stroke[] {
    return this.selection;
  }

  setTool(tool: Tool): void {
    this.tool = tool;
    this.selection = [];
    this.options.onSelectionChange?.([]);
    this.redrawUi();
  }

  /** Base width/color for newly started strokes (pressure still modulates width). */
  setBrush(width: number, color: number): void {
    this.brushWidth = Math.min(64, Math.max(0.25, width));
    this.brushColor = color >>> 0;
  }

  setEraserRadius(radius: number): void {
    this.eraserRadius = Math.min(120, Math.max(1, radius));
  }

  setViewport(viewport: Viewport, options?: { transient?: boolean }): void {
    if (options?.transient) {
      this.applyPreview(viewport);
      return;
    }
    this.clearPreview(false);
    this.transformer.setViewport(viewport);
    this.redrawAll();
  }

  /** Commit a preview produced by `setViewport(..., { transient: true })`. */
  commitViewport(): void {
    if (!this.previewBase) return;
    // Keep the CSS preview visible while the new tiles render into a staging
    // surface; the swap happens atomically with the ink/text layers.
    this.redrawBase();
  }

  get viewport(): Viewport {
    return {
      scale: this.transformer.scale,
      panX: this.transformer.pan.x,
      panY: this.transformer.pan.y,
    };
  }

  /**
   * Canvas pixels currently hold the pre-gesture viewport while a CSS preview
   * transform maps them to the target viewport. Ink created during that window
   * must be rendered in this "layer" space so it stays under the pen; the CSS
   * transform then places it correctly on screen.
   */
  private layerForDisplay(): CoordTransformer {
    const base = this.previewBase;
    if (!base) return this.transformer;
    const cached = this.layerCache;
    if (
      cached &&
      cached.viewport.scale === base.scale &&
      cached.viewport.panX === base.panX &&
      cached.viewport.panY === base.panY
    ) {
      return cached.transformer;
    }
    const transformer = new CoordTransformer(this.transformer.page, base);
    this.layerCache = { viewport: { ...base }, transformer };
    return transformer;
  }

  redrawAll(): void {
    this.redrawBase();
  }

  /** Copy the current base bitmap before it is overwritten by the next view. */
  private snapshotBase(): {
    surface: OffscreenCanvas | HTMLCanvasElement;
    ctx: ReturnType<TriLayerCanvas["context"]>;
  } | null {
    if (!this.renderedViewport || this.baseGeneration !== this.canvas.generation) {
      return null;
    }
    const width = this.canvas.element.width;
    const height = this.canvas.element.height;
    if (
      !this.baseStage ||
      this.baseStage.width !== width ||
      this.baseStage.height !== height ||
      !this.baseStageCtx
    ) {
      this.baseStage =
        typeof OffscreenCanvas !== "undefined"
          ? new OffscreenCanvas(width, height)
          : document.createElement("canvas");
      this.baseStage.width = width;
      this.baseStage.height = height;
      const ctx = this.baseStage.getContext("2d");
      if (!ctx) throw new Error("2D canvas context is unavailable");
      this.baseStageCtx = ctx as ReturnType<TriLayerCanvas["context"]>;
    }
    const ctx = this.baseStageCtx;
    ctx.save();
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, width, height);
    ctx.drawImage(this.canvas.baseImage(), 0, 0, width, height);
    ctx.restore();
    return { surface: this.baseStage, ctx };
  }

  private scheduleComposite(): void {
    if (this.baseCompositeFrame !== 0) return;
    this.baseCompositeFrame = requestAnimationFrame(() => {
      this.baseCompositeFrame = 0;
      this.canvas.composite();
    });
  }

  private scheduleInkRedraw(): void {
    if (this.inkFrame !== 0) return;
    this.inkFrame = requestAnimationFrame(() => {
      this.inkFrame = 0;
      this.redrawInk();
    });
  }

  private scheduleUiRedraw(): void {
    if (this.uiFrame !== 0) return;
    this.uiFrame = requestAnimationFrame(() => {
      this.uiFrame = 0;
      this.redrawUi();
    });
  }

  /**
   * During pan/pinch (and the deep-link zoom animation) the already rendered
   * canvas is transformed with CSS instead of reloading every visible tile on
   * every pointer frame. The viewport math stays authoritative; only pixels
   * are temporarily moved/scaled until `clearPreview` commits them.
   */
  private applyPreview(viewport: Viewport, base = this.previewBase ?? this.viewport): void {
    if (!this.previewBase) {
      // Freeze the base bitmap as-is: abort any tile pass that would paint
      // using the viewport that is about to move under it.
      this.baseToken += 1;
      this.baseAbort?.abort();
      this.baseAbort = null;
    }
    this.previewBase = { ...base };
    this.transformer.setViewport(viewport);
    this.options.onViewportChange?.(viewport);
    const scale = viewport.scale / base.scale;
    this.canvas.setPreviewTransform(
      scale,
      viewport.panX - scale * base.panX,
      viewport.panY - scale * base.panY,
    );
  }

  private clearPreview(redraw: boolean): void {
    const hadPreview = this.previewBase !== null;
    if (hadPreview) {
      this.previewBase = null;
      this.canvas.clearPreviewTransform();
    }
    if (redraw && hadPreview) this.redrawAll();
  }

  private redrawBase(): void {
    const token = ++this.baseToken;
    this.baseAbort?.abort();
    const abort = new AbortController();
    this.baseAbort = abort;

    const snapshot = this.snapshotBase();
    const previousViewport = this.renderedViewport;
    const ctx = this.canvas.context("base");
    const dpr = this.canvas.dpr;
    const display = this.transformer.displaySize;
    const scale = this.transformer.scale;
    const left = this.transformer.pan.x;
    const top = this.transformer.pan.y;

    ctx.save();
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, this.canvas.element.width, this.canvas.element.height);
    ctx.restore();
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);

    if (snapshot && previousViewport) {
      // Start from the previous bitmap transformed into the new viewport. It is
      // blurry but already in the right place, so the layout can switch
      // immediately; sharp tiles overwrite it as they arrive.
      const ratio = scale / previousViewport.scale;
      const dx = left - ratio * previousViewport.panX;
      const dy = top - ratio * previousViewport.panY;
      ctx.save();
      ctx.beginPath();
      ctx.rect(left, top, display.width * scale, display.height * scale);
      ctx.clip();
      ctx.setTransform(dpr * ratio, 0, 0, dpr * ratio, dpr * dx, dpr * dy);
      ctx.drawImage(snapshot.surface, 0, 0, this.canvas.width, this.canvas.height);
      ctx.restore();
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    } else {
      ctx.save();
      ctx.fillStyle = "#ffffff";
      ctx.fillRect(left, top, display.width * scale, display.height * scale);
      ctx.restore();
    }

    // The placeholder is already at the final viewport: commit the preview and
    // repaint ink/text now instead of waiting for the slowest tile.
    if (this.previewBase) {
      this.previewBase = null;
      this.canvas.clearPreviewTransform();
    }
    this.renderedViewport = { scale, panX: left, panY: top };
    this.baseGeneration = this.canvas.generation;
    this.redrawInk();
    this.redrawUi();

    const tileSource = this.options.tileSource;
    if (!tileSource) {
      this.options.onBaseReady?.();
      return;
    }
    const revision = this.options.getRevision?.() ?? { epoch: 0, inkRev: 0 };
    void tileSource
      .renderBase(
        ctx,
        this.transformer,
        this.canvas.width,
        this.canvas.height,
        revision.epoch,
        () => {
          if (token === this.baseToken) this.scheduleComposite();
        },
        abort.signal,
      )
      .then(() => {
        if (token === this.baseToken && !abort.signal.aborted) {
          this.canvas.composite();
          this.options.onBaseReady?.();
        }
      })
      .catch(() => {
        if (token === this.baseToken) this.options.onBaseReady?.();
      });
  }

  private redrawInk(): void {
    if (this.inkFrame !== 0) {
      cancelAnimationFrame(this.inkFrame);
      this.inkFrame = 0;
    }
    this.canvas.clear("ink");
    const ctx = this.canvas.context("ink");
    const layer = this.layerForDisplay();
    drawStrokes(
      ctx,
      this.visibleStrokes(layer),
      layer.canonicalMatrix(),
      this.canvas.dpr,
    );
    this.drawTextAnnotations(ctx, layer);
    this.canvas.composite();
  }

  private drawTextAnnotations(
    ctx: ReturnType<TriLayerCanvas["context"]>,
    layer: CoordTransformer,
  ): void {
    const texts = this.store.listTexts(this.options.page);
    if (texts.length === 0) return;
    const dpr = this.canvas.dpr;
    const scale = layer.scale;
    ctx.save();
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.textBaseline = "alphabetic";
    for (const text of texts) {
      const screen = layer.canonicalToScreen(text.x, text.y);
      const fontPx = Math.max(1, text.fontSize * scale);
      ctx.font = `${fontPx}px "Microsoft YaHei", "Noto Sans CJK SC", sans-serif`;
      ctx.fillStyle = colorToCss(text.color);
      const lines = text.text.split("\n");
      const lineHeight = fontPx * 1.25;
      for (let index = 0; index < lines.length; index += 1) {
        ctx.fillText(lines[index] ?? "", screen.x, screen.y + fontPx * 0.9 + index * lineHeight);
      }
    }
    ctx.restore();
  }

  /** Page strokes whose canonical bbox intersects the viewport (plus margin). */
  private visibleStrokes(layer: CoordTransformer): Stroke[] {
    const a = layer.screenToCanonical(0, 0);
    const b = layer.screenToCanonical(this.canvas.width, this.canvas.height);
    const minX = Math.min(a.x, b.x) - 2;
    const maxX = Math.max(a.x, b.x) + 2;
    const minY = Math.min(a.y, b.y) - 2;
    const maxY = Math.max(a.y, b.y) + 2;
    return this.store
      .list(this.options.page)
      .filter(
        (stroke) =>
          stroke.bbox[2] >= minX &&
          stroke.bbox[0] <= maxX &&
          stroke.bbox[3] >= minY &&
          stroke.bbox[1] <= maxY,
      );
  }

  /** Public hook for overlays (deep-link highlight) to restore the UI layer. */
  refreshUi(): void {
    this.redrawUi();
  }

  /** Immediate committed-ink repaint (used after text edits). */
  refreshInk(): void {
    this.redrawInk();
  }

  /** Record an external (text) edit so Ctrl/⌘+Z can reverse it. */
  recordTextChange(added: readonly string[], deleted: readonly string[]): void {
    if (added.length === 0 && deleted.length === 0) return;
    this.undoStack.push({ added: [...added], deleted: [...deleted] });
  }

  /**
   * Repaint the ui layer. With `rect` (device pixels) only that region is
   * cleared, clipped and re-composited; everything outside keeps its pixels,
   * so a growing stroke costs its own bbox instead of the whole canvas. The
   * caller must guarantee nothing outside `rect` changed.
   */
  private redrawUi(rect?: DeviceRect): void {
    if (this.uiFrame !== 0) {
      cancelAnimationFrame(this.uiFrame);
      this.uiFrame = 0;
    }
    if (rect) {
      this.canvas.clearRect("ui", rect);
    } else {
      this.canvas.clear("ui");
    }
    const ctx = this.canvas.context("ui");
    const dpr = this.canvas.dpr;
    const layer = this.layerForDisplay();
    const matrix = layer.canonicalMatrix();

    if (rect) {
      // Clip to the dirty region: translucent tools must not blend twice with
      // the pixels that are still sitting in the rest of the ui layer.
      ctx.save();
      ctx.setTransform(1, 0, 0, 1, 0, 0);
      ctx.beginPath();
      ctx.rect(rect.x, rect.y, rect.width, rect.height);
      ctx.clip();
    }

    for (const live of this.remoteLive.values()) {
      drawStroke(ctx, live.stroke, matrix, dpr, 0.7);
    }
    if (this.active) {
      if (this.liveOutline) {
        paintLiveOutline(
          ctx,
          this.liveOutline,
          matrix,
          dpr,
          this.active.color,
          TOOL_ALPHA[this.active.tool],
        );
      } else {
        drawStroke(ctx, this.activeStroke(), matrix, dpr, TOOL_ALPHA[this.active.tool]);
      }
    }
    if (this.lasso.length > 1) {
      ctx.save();
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.strokeStyle = "rgba(37, 99, 235, 0.9)";
      ctx.fillStyle = "rgba(37, 99, 235, 0.08)";
      ctx.lineWidth = 1.5;
      ctx.setLineDash([5, 4]);
      ctx.beginPath();
      for (const [index, point] of this.lasso.entries()) {
        if (index === 0) ctx.moveTo(point.x, point.y);
        else ctx.lineTo(point.x, point.y);
      }
      ctx.closePath();
      ctx.fill();
      ctx.stroke();
      ctx.restore();
    }
    if (this.selection.length > 0) {
      const bbox = unionBbox(this.selection);
      const screen = layer.canonicalRectToScreen(bbox);
      ctx.save();
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.strokeStyle = "rgba(16, 185, 129, 0.9)";
      ctx.lineWidth = 1.5;
      ctx.setLineDash([4, 4]);
      ctx.strokeRect(screen.x - 2, screen.y - 2, screen.width + 4, screen.height + 4);
      ctx.restore();
    }
    if (rect) {
      ctx.restore();
      this.canvas.compositeRect(rect);
    } else {
      this.canvas.composite();
    }
  }

  private activeStroke(): Stroke {
    const active = this.active;
    if (!active) {
      throw new Error("no active stroke");
    }
    return {
      id: active.id,
      page: this.options.page,
      tool: active.tool,
      color: active.color,
      width: active.width,
      points: active.points,
      bbox: bboxOf(active.points, active.width),
      created: Date.now(),
      author: this.options.author,
    };
  }

  private bindPointer(): void {
    const element = this.canvas.element;
    const down = (event: PointerEvent) => this.onPointerDown(event);
    const move = (event: PointerEvent) => this.onPointerMove(event);
    const up = (event: PointerEvent) => this.onPointerUp(event);
    const cancel = (event: PointerEvent) => this.onPointerCancel(event);
    // Chromium dispatches `pointerrawupdate` ahead of the rAF-aligned
    // `pointermove`, so the newest stylus sample reaches the canvas up to a
    // frame earlier. Unsupported engines simply never fire it.
    const raw = (event: Event) => this.onPointerRawUpdate(event as PointerEvent);
    const supportsRaw = typeof window !== "undefined" && "onpointerrawupdate" in window;
    element.addEventListener("pointerdown", down);
    element.addEventListener("pointermove", move);
    element.addEventListener("pointerup", up);
    element.addEventListener("pointercancel", cancel);
    if (supportsRaw) element.addEventListener("pointerrawupdate", raw);
    const suppressMenu = (event: Event) => event.preventDefault();
    element.addEventListener("contextmenu", suppressMenu);
    this.cleanup.push(() => {
      element.removeEventListener("pointerdown", down);
      element.removeEventListener("pointermove", move);
      element.removeEventListener("pointerup", up);
      element.removeEventListener("pointercancel", cancel);
      if (supportsRaw) element.removeEventListener("pointerrawupdate", raw);
      element.removeEventListener("contextmenu", suppressMenu);
    });
  }

  private bindWheel(): void {
    const element = this.canvas.element;
    const handler = (event: WheelEvent) => {
      event.preventDefault();
      // Anchor on the pointer's position in the *displayed* viewport. During a
      // CSS preview the element box already moved, so `eventPoint` would follow
      // the transformed bitmap instead of staying under the cursor.
      const point = this.canvas.targetPoint(event);
      const before = this.transformer.screenToCanonical(point.x, point.y);
      const factor = Math.exp(-event.deltaY * 0.0015);
      const nextScale = Math.min(40, Math.max(0.1, this.transformer.scale * factor));
      const probe = new CoordTransformer(this.transformer.page, {
        scale: nextScale,
        panX: 0,
        panY: 0,
      });
      const after = probe.canonicalToScreen(before.x, before.y);
      const viewport: Viewport = {
        scale: nextScale,
        panX: point.x - after.x,
        panY: point.y - after.y,
      };
      this.applyPreview(viewport);
      if (this.wheelCommitTimer !== null) window.clearTimeout(this.wheelCommitTimer);
      this.wheelCommitTimer = window.setTimeout(() => {
        this.wheelCommitTimer = null;
        this.commitViewport();
      }, 140);
    };
    element.addEventListener("wheel", handler, { passive: false });
    this.cleanup.push(() => element.removeEventListener("wheel", handler));
  }

  private onPointerDown(event: PointerEvent): void {
    const now = performance.now();
    let css = this.canvas.eventPoint(event);
    if (event.pointerType === "touch" || event.pointerType === "pen") {
      event.preventDefault();
    }

    if (event.pointerType === "pen") {
      // A real stylus always wins: cancel any finger pan/pinch and any
      // accidental finger stroke that started before the pen landed.
      this.penDetected = true;
      this.penActive = true;
      this.lastPenAt = now;
      this.cancelActiveStroke();
      this.gesture = null;
      this.panGesture = null;
      this.panPointerId = null;
      this.canvas.element.style.cursor = "";
      this.touchPoints.clear();
      // Commit any preview a cancelled finger gesture left behind before the
      // stroke starts, otherwise the pen would draw in the old bitmap space.
      if (this.previewBase) {
        this.commitViewport();
        css = this.canvas.eventPoint(event);
      }
      this.capturePointer(event.pointerId);
      this.pointerId = event.pointerId;
    } else if (event.pointerType === "touch") {
      // A palm resting during/just after a pen stroke is ignored. Do not use
      // contact size on finger-only devices: Android tablets report large
      // ellipses for ordinary fingers, which used to block all gestures.
      if (this.penActive) {
        if (now - this.lastPenAt < 1500) return;
        this.penActive = false;
      }
      if (
        (this.penActive || now - this.lastPenAt < PALM_WINDOW_MS) &&
        (event.width > PALM_CONTACT_PX || event.height > PALM_CONTACT_PX)
      ) {
        return;
      }
      this.capturePointer(event.pointerId);
      const client = this.clientPoint(event);
      this.touchPoints.set(event.pointerId, client);
      if (this.touchPoints.size >= 2) {
        this.beginGesture();
        return;
      }
      if (this.penDetected || now - this.lastPenAt < PALM_WINDOW_MS) {
        // Stylus-first device: one finger pans, two fingers pinch.
        this.beginPan(this.canvas.targetPoint(event), client);
        return;
      }
      // Finger-only device: keep single-finger drawing.
      this.pointerId = event.pointerId;
    } else if (event.button === 2 || event.button === 1) {
      // Desktop pan: right-button or middle-button drag, without drawing.
      event.preventDefault();
      this.capturePointer(event.pointerId);
      this.beginMousePan(event.pointerId, this.canvas.targetPoint(event), this.clientPoint(event));
      return;
    } else if (event.button !== 0) {
      return;
    } else {
      this.capturePointer(event.pointerId);
      this.pointerId = event.pointerId;
    }

    if (this.tool === "eraser") {
      this.erasing = true;
      this.eraseAtScreen(css);
      return;
    }
    if (this.tool === "lasso") {
      this.lasso = [css];
      this.redrawUi();
      return;
    }
    if (this.tool === "text") {
      this.pointerId = null;
      const layer = this.layerForDisplay();
      const canonical = layer.screenToCanonical(css.x, css.y);
      const hadPreview = this.previewBase !== null;
      this.clearPreview(true);
      this.options.onTextRequest?.(
        canonical,
        hadPreview ? this.transformer.canonicalToScreen(canonical.x, canonical.y) : css,
      );
      return;
    }
    this.sync.setPresence({ page: this.options.page, tool: this.tool, cursor: this.layerForDisplay().screenToCanonical(css.x, css.y) });
    this.startStroke(event, css);
  }

  private capturePointer(pointerId: number): void {
    try {
      this.canvas.element.setPointerCapture(pointerId);
    } catch {
      // Some Android WebViews reject capture for a pointer that was already
      // cancelled; losing capture is harmless, losing the handler is not.
    }
  }

  private clientPoint(event: { clientX: number; clientY: number }): Point {
    return { x: event.clientX, y: event.clientY };
  }

  /** Drop an in-progress finger/stylus stroke without committing it. */
  private cancelActiveStroke(): void {
    const active = this.active;
    if (active) {
      this.sync.sendLiveStroke({
        strokeId: active.id,
        page: this.options.page,
        tool: TOOL_CODE[active.tool],
        width: active.width,
        color: active.color,
        points: active.points,
        final: true,
        cancelled: true,
      });
    }
    this.active = null;
    this.liveOutline = null;
    this.liveHasBounds = false;
    this.lasso = [];
    this.erasing = false;
  }

  private startStroke(event: PointerEvent, css: Point): void {
    const tool = this.tool;
    if (tool === "eraser" || tool === "lasso" || tool === "text") return;
    this.pressureEma = null;
    const point = this.pointFrom(event, css, performance.now());
    const id = uuidv7();
    const wireId = wireStrokeId(id);
    const timer = window.setTimeout(() => this.selfLive.delete(wireId), 5000);
    this.selfLive.set(wireId, timer);
    this.liveOutline = new LiveOutline(this.brushWidth);
    this.liveOutline.push(point);
    this.liveHasBounds = false;
    this.trackLiveBounds(point);
    this.active = {
      id,
      tool,
      points: [point],
      startedAt: performance.now(),
      color: this.brushColor,
      width: this.brushWidth,
    };
    this.redrawUi();
  }

  private pointFrom(event: PointerEvent, css: Point, startedAt: number): InkPoint {
    const canonical = this.layerForDisplay().screenToCanonical(css.x, css.y);
    const rawPressure = Number.isFinite(event.pressure) ? event.pressure : 0;
    let pressure =
      event.pointerType === "mouse"
        ? 1
        : event.pointerType === "pen"
          ? rawPressure > 0
            ? Math.min(1, rawPressure)
            : 0.35
          : rawPressure > 0
            ? Math.min(1, rawPressure)
            : 0.5;
    if (event.pointerType === "pen") {
      // Stylus pressure is noisy at high sample rates; a short EMA removes
      // width shimmer without making intentional pressure changes feel laggy.
      this.pressureEma =
        this.pressureEma === null ? pressure : this.pressureEma * 0.7 + pressure * 0.3;
      pressure = this.pressureEma;
    }
    return {
      x: canonical.x,
      y: canonical.y,
      pressure,
      t: Math.max(0, Math.min(65535, Math.round(performance.now() - startedAt))),
    };
  }

  private onPointerMove(event: PointerEvent): void {
    if (event.pointerType === "pen") {
      this.penDetected = true;
      this.lastPenAt = performance.now();
    }
    if (event.pointerType === "touch" && this.touchPoints.has(event.pointerId)) {
      const client = this.clientPoint(event);
      this.touchPoints.set(event.pointerId, client);
      if (this.gesture) {
        this.updateGesture();
        return;
      }
      if (this.panGesture) {
        this.updatePan(client);
        return;
      }
    }
    if (this.panPointerId === event.pointerId && this.panGesture) {
      this.updatePan(this.clientPoint(event));
      return;
    }
    if (this.pointerId !== null && event.pointerId !== this.pointerId) return;
    const css = this.canvas.eventPoint(event);
    this.sync.setPresence({
      page: this.options.page,
      tool: this.tool,
      cursor: this.layerForDisplay().screenToCanonical(css.x, css.y),
    });

    if (this.erasing) {
      this.eraseAtScreen(css);
      return;
    }
    if (this.tool === "lasso" && this.pointerId === event.pointerId) {
      this.lasso.push(css);
      this.scheduleUiRedraw();
      return;
    }
    const active = this.active;
    if (!active) return;

    this.appendSamples(active, event);
    this.paintLive();
    this.sync.sendLiveStroke({
      strokeId: active.id,
      page: this.options.page,
      tool: TOOL_CODE[active.tool],
      width: active.width,
      color: active.color,
      points: active.points,
      final: false,
    });
  }

  /**
   * Raw stylus samples arrive before the rAF-aligned `pointermove`; appending
   * and painting here moves the ink up to one frame earlier. The later
   * `pointermove` re-offers the same samples and dedupe drops them.
   */
  private onPointerRawUpdate(event: PointerEvent): void {
    if (event.pointerType !== "pen") return;
    const active = this.active;
    if (!active || this.pointerId !== event.pointerId) return;
    this.penDetected = true;
    this.penActive = true;
    this.lastPenAt = performance.now();
    this.appendSamples(active, event);
    this.paintLive();
  }

  /** Append every coalesced sample of `event` to the active stroke. */
  private appendSamples(active: ActiveStroke, event: PointerEvent): void {
    const events =
      typeof event.getCoalescedEvents === "function" ? event.getCoalescedEvents() : [event];
    const batch = events.length > 0 ? events : [event];
    for (const coalesced of batch) {
      const pointCss = this.canvas.eventPoint(coalesced);
      const point = this.pointFrom(coalesced, pointCss, active.startedAt);
      if (!Number.isFinite(point.x) || !Number.isFinite(point.y)) continue;
      const last = active.points[active.points.length - 1];
      if (last && Math.hypot(point.x - last.x, point.y - last.y) < 0.05) continue;
      if (active.points.length >= MAX_ACTIVE_POINTS) break;
      active.points.push(point);
      this.trackLiveBounds(point);
    }
    // Very long strokes are halved once they hit the cap instead of silently
    // dropping subsequent input; the outline stays smooth and rendering cost
    // stays bounded.
    if (active.points.length >= MAX_ACTIVE_POINTS) {
      const reduced: InkPoint[] = [];
      for (let index = 0; index < active.points.length; index += 2) {
        const point = active.points[index];
        if (point) reduced.push(point);
      }
      const last = active.points[active.points.length - 1];
      if (last && reduced[reduced.length - 1] !== last) reduced.push(last);
      active.points = reduced;
      // The bbox is monotonic and halving only drops samples, so the existing
      // bounds still contain every kept point (and the next dirty rect).
    }
    // Prediction is deliberately absent: several stylus drivers report noisy
    // extrapolations and the short-lived ghost is worse than one frame of
    // honest lag. The incremental outline is what buys that frame back.
    if (this.liveOutline) {
      if (this.liveOutline.consumed > active.points.length) {
        // The list shrank (halving above): rebuild from the kept samples.
        this.liveOutline = new LiveOutline(active.width);
      }
      this.liveOutline.feed(active.points);
    }
  }

  /**
   * Paint the growing stroke now. Input dispatch happens before the frame's
   * rAF phase, so this lands in the current frame, while a rAF-deferred paint
   * always costs one extra frame. Only the stroke's own bbox is recomposited;
   * the floor caps sub-frame input rates (a 1000 Hz mouse) without resorting
   * to a deferred full-canvas repaint.
   */
  private paintLive(): void {
    if (this.uiFrame !== 0) {
      // Something else (remote ink, lasso…) queued a full ui repaint; honour
      // it instead of clipping that change away.
      this.redrawUi();
      return;
    }
    const now = performance.now();
    if (now - this.lastUiPaintAt < UI_PAINT_FLOOR_MS) return;
    const rect = this.liveUiRect();
    if (!rect) {
      this.redrawUi();
      return;
    }
    this.lastUiPaintAt = now;
    this.redrawUi(rect);
  }

  /** Device-pixel bbox of the growing stroke, padded for outline and caps. */
  private liveUiRect(): DeviceRect | null {
    const active = this.active;
    if (!active || !this.liveHasBounds) return null;
    const layer = this.layerForDisplay();
    const [a, b, c, d, e, f] = layer.canonicalMatrix();
    const half = active.width * 0.5 + 1;
    const x0 = this.liveBounds.minX - half;
    const y0 = this.liveBounds.minY - half;
    const x1 = this.liveBounds.maxX + half;
    const y1 = this.liveBounds.maxY + half;
    let minX = Infinity;
    let minY = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;
    const corners: readonly (readonly [number, number])[] = [
      [x0, y0],
      [x1, y0],
      [x0, y1],
      [x1, y1],
    ];
    for (const [x, y] of corners) {
      const sx = a * x + c * y + e;
      const sy = b * x + d * y + f;
      if (sx < minX) minX = sx;
      if (sx > maxX) maxX = sx;
      if (sy < minY) minY = sy;
      if (sy > maxY) maxY = sy;
    }
    const dpr = this.canvas.dpr;
    const pad = 2;
    return {
      x: Math.floor(minX * dpr) - pad,
      y: Math.floor(minY * dpr) - pad,
      width: Math.ceil((maxX - minX) * dpr) + pad * 2,
      height: Math.ceil((maxY - minY) * dpr) + pad * 2,
    };
  }

  private trackLiveBounds(point: InkPoint): void {
    if (!this.liveHasBounds) {
      this.liveHasBounds = true;
      this.liveBounds = { minX: point.x, minY: point.y, maxX: point.x, maxY: point.y };
      return;
    }
    const bounds = this.liveBounds;
    if (point.x < bounds.minX) bounds.minX = point.x;
    if (point.x > bounds.maxX) bounds.maxX = point.x;
    if (point.y < bounds.minY) bounds.minY = point.y;
    if (point.y > bounds.maxY) bounds.maxY = point.y;
  }

  private onPointerUp(event: PointerEvent): void {
    if (event.pointerType === "pen") {
      this.penActive = false;
      this.lastPenAt = performance.now();
    }
    if (this.panPointerId === event.pointerId) {
      this.finishMousePan();
      return;
    }
    if (this.touchPoints.delete(event.pointerId)) {
      if (this.gesture) {
        this.gesture = null;
        this.pointerId = null;
        this.continueTouchGesture();
        return;
      }
      if (this.panGesture) {
        this.panGesture = null;
        this.pointerId = null;
        this.continueTouchGesture();
        return;
      }
    }
    if (this.pointerId !== null && event.pointerId !== this.pointerId) return;
    this.pointerId = null;
    if (this.erasing) {
      this.erasing = false;
      return;
    }
    if (this.tool === "lasso") {
      this.finishLasso();
      return;
    }
    const active = this.active;
    if (!active) return;
    this.active = null;
    this.liveOutline = null;
    this.liveHasBounds = false;
    if (active.points.length === 0) {
      this.redrawUi();
      return;
    }
    const stroke: Stroke = {
      id: active.id,
      page: this.options.page,
      tool: active.tool,
      color: active.color,
      width: active.width,
      points: active.points,
      bbox: bboxOf(active.points, active.width),
      created: Date.now(),
      author: this.options.author,
    };
    this.store.add(stroke);
    this.undoStack.push({ added: [stroke.id], deleted: [] });
    this.sync.sendLiveStroke({
      strokeId: active.id,
      page: this.options.page,
      tool: TOOL_CODE[active.tool],
      width: active.width,
      color: active.color,
      points: active.points,
      final: true,
    });
    this.redrawInk();
    this.redrawUi();
  }

  private onPointerCancel(event: PointerEvent): void {
    if (event.pointerType === "pen") {
      this.penActive = false;
      this.lastPenAt = performance.now();
    }
    if (this.panPointerId === event.pointerId) {
      this.finishMousePan();
      return;
    }
    if (this.touchPoints.delete(event.pointerId)) {
      if (this.gesture) {
        this.gesture = null;
        this.pointerId = null;
        this.continueTouchGesture();
        return;
      }
      if (this.panGesture) {
        this.panGesture = null;
        this.pointerId = null;
        this.continueTouchGesture();
        return;
      }
    }
    if (this.pointerId !== null && event.pointerId !== this.pointerId) return;
    this.pointerId = null;
    this.active = null;
    this.liveOutline = null;
    this.liveHasBounds = false;
    this.erasing = false;
    this.lasso = [];
    this.redrawUi();
  }

  private beginPan(mid: Point, clientMid: Point): void {
    this.gesture = null;
    this.panGesture = {
      startViewport: this.viewport,
      startMid: mid,
      startClientMid: clientMid,
    };
    this.pointerId = null;
  }

  private beginMousePan(pointerId: number, mid: Point, clientMid: Point): void {
    this.gesture = null;
    this.touchPoints.clear();
    this.active = null;
    this.liveOutline = null;
    this.liveHasBounds = false;
    this.erasing = false;
    this.lasso = [];
    this.pointerId = pointerId;
    this.panPointerId = pointerId;
    this.panGesture = {
      startViewport: this.viewport,
      startMid: mid,
      startClientMid: clientMid,
    };
    this.canvas.element.style.cursor = "grabbing";
    if (!this.previewBase) this.redrawUi();
  }

  private finishMousePan(): void {
    this.panPointerId = null;
    this.panGesture = null;
    this.pointerId = null;
    this.canvas.element.style.cursor = "";
    this.commitViewport();
  }

  private updatePan(client: Point): void {
    const pan = this.panGesture;
    if (!pan) return;
    const currentMid = {
      x: pan.startMid.x + (client.x - pan.startClientMid.x),
      y: pan.startMid.y + (client.y - pan.startClientMid.y),
    };
    const viewport = pinchToViewport(
      this.transformer.page,
      pan.startViewport,
      pan.startMid,
      currentMid,
      1,
    );
    this.applyPreview(viewport, this.previewBase ?? pan.startViewport);
  }

  private beginGesture(): void {
    this.panGesture = null;
    const points = [...this.touchPoints.values()];
    const first = points[0];
    const second = points[1];
    if (!first || !second) return;
    this.cancelActiveStroke();
    this.pointerId = null;
    const startClientMid = midpoint(first, second);
    this.gesture = {
      startViewport: this.viewport,
      startMid: this.canvas.targetClientPoint(startClientMid),
      startClientMid,
      startDistance: Math.max(1, distance(first, second)),
    };
    if (!this.previewBase) this.redrawUi();
  }

  private updateGesture(): void {
    const gesture = this.gesture;
    const points = [...this.touchPoints.values()];
    const first = points[0];
    const second = points[1];
    if (!gesture || !first || !second) return;
    const clientMid = midpoint(first, second);
    const currentMid = {
      x: gesture.startMid.x + (clientMid.x - gesture.startClientMid.x),
      y: gesture.startMid.y + (clientMid.y - gesture.startClientMid.y),
    };
    const ratio = Math.max(1, distance(first, second)) / gesture.startDistance;
    const viewport = pinchToViewport(
      this.transformer.page,
      gesture.startViewport,
      gesture.startMid,
      currentMid,
      ratio,
    );
    this.applyPreview(viewport, this.previewBase ?? gesture.startViewport);
  }

  /**
   * After one contact lifts, keep the remaining contact(s) driving the canvas
   * instead of freezing until every finger is released. This makes the common
   * "pinch then continue with one finger" sequence work on tablets.
   */
  private continueTouchGesture(): void {
    if (this.touchPoints.size >= 2) {
      this.beginGesture();
      return;
    }
    const remaining = [...this.touchPoints.values()][0];
    if (remaining) {
      this.beginPan(this.canvas.targetClientPoint(remaining), remaining);
      return;
    }
    this.commitViewport();
  }

  private eraseAtScreen(css: Point): void {
    const layer = this.layerForDisplay();
    const point = layer.screenToCanonical(css.x, css.y);
    if (!this.eraserTree) {
      this.eraserTree = buildTree(this.store.list(this.options.page));
    }
    const tree = this.eraserTree;
    // Keep the eraser's on-screen hit radius stable across zoom levels.
    const radius = this.eraserRadius / layer.scale;
    const ids = eraseAt(tree, point, radius);
    for (const text of this.store.listTexts(this.options.page)) {
      const lines = text.text.split("\n").length;
      const height = text.fontSize * 1.35 * Math.max(1, lines);
      if (
        point.x >= text.x - radius &&
        point.x <= text.x + text.width + radius &&
        point.y >= text.y - height - radius &&
        point.y <= text.y + radius
      ) {
        ids.push(text.id);
      }
    }
    if (ids.length > 0) {
      this.store.delete(ids);
      this.undoStack.push({ added: [], deleted: ids });
    }
  }

  private finishLasso(): void {
    const screen = this.lasso;
    this.lasso = [];
    if (screen.length < 3) {
      this.redrawUi();
      return;
    }
    const polygon = screen.map((point) => this.layerForDisplay().screenToCanonical(point.x, point.y));
    this.selection = strokesInLasso(this.store.list(this.options.page), polygon);
    this.options.onSelectionChange?.(this.selection);
    this.redrawUi();
  }

  clearSelection(): void {
    if (this.selection.length === 0) return;
    this.selection = [];
    this.options.onSelectionChange?.([]);
    this.redrawUi();
  }

  undo(): void {
    const entry = this.undoStack.pop();
    if (!entry) return;
    if (entry.deleted.length > 0) this.store.restore(entry.deleted);
    if (entry.added.length > 0) this.store.delete(entry.added);
    this.selection = [];
    this.options.onSelectionChange?.([]);
    this.redrawInk();
    this.redrawUi();
  }

  deleteSelection(): void {
    if (this.selection.length === 0) return;
    const ids = this.selection.map((stroke) => stroke.id);
    this.store.delete(ids);
    this.undoStack.push({ added: [], deleted: ids });
    this.selection = [];
    this.options.onSelectionChange?.([]);
  }

  nudgeSelection(dx: number, dy: number): void {
    if (this.selection.length === 0) return;
    const result = translateStrokes(this.selection, dx, dy, this.options.author);
    this.store.transaction(() => {
      this.store.delete(result.deleted);
      for (const stroke of result.created) this.store.add(stroke);
    });
    this.undoStack.push({
      added: result.created.map((stroke) => stroke.id),
      deleted: result.deleted,
    });
    this.selection = result.created;
    this.options.onSelectionChange?.(this.selection);
    this.redrawInk();
    this.redrawUi();
  }

  exportSelectionLink(serverUrl: string, docId: string): string | null {
    if (this.selection.length === 0) return null;
    const bbox = unionBbox(this.selection);
    const pad = 6;
    const rect: [number, number, number, number] = [
      bbox[0] - pad,
      bbox[1] - pad,
      bbox[2] - bbox[0] + pad * 2,
      bbox[3] - bbox[1] + pad * 2,
    ];
    return buildObsidianLink({
      serverUrl,
      docId,
      page: this.options.page,
      rect,
      strokes: this.selection.map((stroke) => stroke.id),
    });
  }

  /** Called by the app when a peer streams a live stroke. */
  applyRemoteLive(live: LiveStroke): void {
    if (live.page !== this.options.page) return;
    if (this.selfLive.has(live.strokeId)) return;
    const existing = this.remoteLive.get(live.strokeId);
    if (existing) {
      window.clearTimeout(existing.timer);
    }
    if (live.cancelled) {
      this.remoteLive.delete(live.strokeId);
      this.scheduleUiRedraw();
      return;
    }
    const stroke: Stroke = {
      id: live.strokeId,
      page: live.page,
      tool: live.tool === 1 ? "highlighter" : live.tool === 2 ? "marker" : "pen",
      color: live.color,
      width: live.width,
      points: live.points,
      bbox: bboxOf(live.points, live.width),
      created: Date.now(),
      author: "peer",
    };
    const timer = window.setTimeout(
      () => {
        this.remoteLive.delete(live.strokeId);
        this.scheduleUiRedraw();
      },
      // The committed CRDT stroke normally lands around the final preview
      // frame; keep it only briefly to avoid a 2.5 s double-draw.
      live.final ? 250 : 2500,
    );
    this.remoteLive.set(live.strokeId, { stroke, timer });
    this.scheduleUiRedraw();
  }

  destroy(): void {
    this.unsubscribeStore?.();
    for (const dispose of this.cleanup) dispose();
    this.baseAbort?.abort();
    if (this.baseCompositeFrame !== 0) cancelAnimationFrame(this.baseCompositeFrame);
    if (this.inkFrame !== 0) cancelAnimationFrame(this.inkFrame);
    if (this.uiFrame !== 0) cancelAnimationFrame(this.uiFrame);
    if (this.wheelCommitTimer !== null) window.clearTimeout(this.wheelCommitTimer);
    this.previewBase = null;
    this.canvas.clearPreviewTransform();
    for (const entry of this.remoteLive.values()) window.clearTimeout(entry.timer);
    this.remoteLive.clear();
    for (const timer of this.selfLive.values()) window.clearTimeout(timer);
    this.selfLive.clear();
  }
}

/** Fit a page into a viewport with a small margin. */
export function fitViewport(
  displayWidth: number,
  displayHeight: number,
  viewportWidth: number,
  viewportHeight: number,
  margin = 24,
): Viewport {
  const scale = Math.min(
    (viewportWidth - margin * 2) / Math.max(1, displayWidth),
    (viewportHeight - margin * 2) / Math.max(1, displayHeight),
  );
  const clamped = Math.max(0.1, Math.min(8, scale));
  return {
    scale: clamped,
    panX: (viewportWidth - displayWidth * clamped) / 2,
    panY: (viewportHeight - displayHeight * clamped) / 2,
  };
}
