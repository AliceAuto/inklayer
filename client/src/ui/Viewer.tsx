/** Document workspace: document bar, tool rail, ink stage and selection actions. */

import { useCallback, useEffect, useRef, useState, type CSSProperties, type JSX } from "react";
import { CoordTransformer, type PageBox, type Viewport } from "../engine/coord/CoordTransformer";
import { InkSurface, fitViewport, type Tool } from "../engine/InkSurface";
import { TriLayerCanvas } from "../engine/render/TriLayerCanvas";
import type { DeepLink } from "../deeplink/DeepLinkRouter";
import { drawFocusFrame, drawStrokePulse } from "../deeplink/FocusHighlight";
import { ViewportFocusAnimator } from "../deeplink/ViewportFocusAnimator";
import type { Stroke } from "../model";
import { TOOL_COLOR, TOOL_WIDTH, uuidv7, type TextAnnotation, type ToolName } from "../model";
import { TileSource, type Manifest } from "../pdf/TileSource";
import { SyncManager, defaultDeviceName, type Presence, type SyncStatus } from "../sync/SyncManager";
import { resolveServerBase } from "../platform/base";
import type { Config } from "./config";
import { basename, dirname, isTypingTarget } from "./format";
import { Icon, InkLoader, type IconName } from "./icons";
import type { Notify } from "./toasts";

interface ToolSpec {
  id: Tool;
  label: string;
  shortcut: string;
  icon: IconName;
  swatch?: string;
}

const TOOLS: readonly ToolSpec[] = [
  { id: "pen", label: "钢笔", shortcut: "P", icon: "pen", swatch: "#111827" },
  { id: "highlighter", label: "荧光笔", shortcut: "H", icon: "highlighter", swatch: "#ffd400" },
  { id: "marker", label: "马克笔", shortcut: "M", icon: "marker", swatch: "#2563eb" },
  { id: "eraser", label: "橡皮", shortcut: "E", icon: "eraser" },
  { id: "lasso", label: "套索", shortcut: "L", icon: "lasso" },
  { id: "text", label: "文本", shortcut: "T", icon: "text" },
];

const MIN_SCALE = 0.1;
const MAX_SCALE = 40;

type BrushTool = ToolName;

interface BrushSettings {
  widths: Record<BrushTool, number>;
  colors: Record<BrushTool, number>;
  eraserRadius: number;
}

interface TextDraft {
  id: string | null;
  x: number;
  y: number;
  screen: { x: number; y: number };
  text: string;
  created: number;
}

const BRUSH_STORAGE_KEY = "inklayer:brushes";

const DEFAULT_BRUSHES: BrushSettings = {
  widths: { ...TOOL_WIDTH },
  colors: { ...TOOL_COLOR },
  eraserRadius: 6,
};

const COLOR_PALETTE: readonly { label: string; value: number }[] = [
  { label: "墨黑", value: 0x111827ff },
  { label: "钢蓝", value: 0x2563ebff },
  { label: "朱红", value: 0xdc2626ff },
  { label: "翠绿", value: 0x059669ff },
  { label: "橙色", value: 0xea580cff },
  { label: "紫色", value: 0x7c3aedff },
  { label: "玫红", value: 0xdb2777ff },
  { label: "灰色", value: 0x6b7280ff },
];

function cssColor(value: number): string {
  const r = (value >>> 24) & 0xff;
  const g = (value >>> 16) & 0xff;
  const b = (value >>> 8) & 0xff;
  return `#${[r, g, b].map((channel) => channel.toString(16).padStart(2, "0")).join("")}`;
}

function loadBrushes(): BrushSettings {
  try {
    const raw = localStorage.getItem(BRUSH_STORAGE_KEY);
    if (raw) {
      const parsed: unknown = JSON.parse(raw);
      if (typeof parsed === "object" && parsed !== null) {
        const record = parsed as Record<string, unknown>;
        const widths = record["widths"] as Record<string, unknown> | undefined;
        const colors = record["colors"] as Record<string, unknown> | undefined;
        const width = (tool: BrushTool): number => {
          const value = widths?.[tool];
          return typeof value === "number" && Number.isFinite(value)
            ? Math.min(64, Math.max(0.25, value))
            : DEFAULT_BRUSHES.widths[tool];
        };
        const color = (tool: BrushTool): number => {
          const value = colors?.[tool];
          return typeof value === "number" ? value >>> 0 : DEFAULT_BRUSHES.colors[tool];
        };
        const eraser =
          typeof record["eraserRadius"] === "number" && Number.isFinite(record["eraserRadius"])
            ? Math.min(120, Math.max(1, record["eraserRadius"] as number))
            : DEFAULT_BRUSHES.eraserRadius;
        return {
          widths: { pen: width("pen"), highlighter: width("highlighter"), marker: width("marker") },
          colors: {
            pen: color("pen"),
            highlighter: color("highlighter"),
            marker: color("marker"),
          },
          eraserRadius: eraser,
        };
      }
    }
  } catch {
    // Ignore corrupted settings.
  }
  return DEFAULT_BRUSHES;
}

function saveBrushes(settings: BrushSettings): void {
  try {
    localStorage.setItem(BRUSH_STORAGE_KEY, JSON.stringify(settings));
  } catch {
    // Storage unavailable; the session still works.
  }
}

function applyBrushToSurface(
  surface: InkSurface | null,
  activeTool: Tool,
  settings: BrushSettings,
): void {
  if (!surface) return;
  if (activeTool === "eraser") {
    surface.setEraserRadius(settings.eraserRadius);
  } else if (activeTool === "pen" || activeTool === "highlighter" || activeTool === "marker") {
    surface.setBrush(settings.widths[activeTool], settings.colors[activeTool]);
  }
}

function widthRange(tool: Tool): { min: number; max: number; step: number } {
  if (tool === "eraser") return { min: 2, max: 40, step: 1 };
  if (tool === "highlighter") return { min: 4, max: 48, step: 1 };
  return { min: 0.5, max: 24, step: 0.5 };
}

function statusLabel(status: SyncStatus): string {
  switch (status) {
    case "live":
      return "已同步";
    case "syncing":
      return "同步中";
    case "connecting":
      return "连接中";
    case "offline":
      return "离线可写";
    case "readonly":
      return "只读";
    default:
      return "本地";
  }
}

export interface ViewerProps {
  config: Config;
  docId: string;
  focus: DeepLink | null;
  onFocusHandled: () => void;
  onOpenShortcuts: () => void;
  onUpdateAvailable?: () => void;
  notify: Notify;
}

export function Viewer(props: ViewerProps): JSX.Element {
  const stageRef = useRef<HTMLDivElement | null>(null);
  const canvasRef = useRef<TriLayerCanvas | null>(null);
  const surfaceRef = useRef<InkSurface | null>(null);
  const transformerRef = useRef<CoordTransformer | null>(null);
  const syncRef = useRef<SyncManager | null>(null);
  const tileSourceRef = useRef<TileSource | null>(null);
  const revisionRef = useRef({ epoch: 0, inkRev: 0 });
  const manifestRef = useRef<Manifest | null>(null);
  const pendingFocusRef = useRef<DeepLink | null>(null);
  const animatorRef = useRef<ViewportFocusAnimator | null>(null);
  const pageInfoRef = useRef<{ width: number; height: number } | null>(null);
  const toolRef = useRef<Tool>("pen");
  const pageIndexRef = useRef(1);
  const pageTurnRef = useRef(0);
  const zoomFrameRef = useRef(0);
  const brushesRef = useRef<BrushSettings>(DEFAULT_BRUSHES);
  const onFocusHandledRef = useRef(props.onFocusHandled);
  const onUpdateAvailableRef = useRef(props.onUpdateAvailable);
  const runFocusRef = useRef<(link: DeepLink) => void>(() => undefined);
  const openTextRef = useRef<(canonical: { x: number; y: number }, screen: { x: number; y: number }) => void>(() => undefined);

  const [manifest, setManifest] = useState<Manifest | null>(null);
  const [pageIndex, setPageIndex] = useState(1);
  const [pageInput, setPageInput] = useState("1");
  const [tool, setTool] = useState<Tool>("pen");
  const [brushes, setBrushes] = useState<BrushSettings>(loadBrushes);
  const [brushPanel, setBrushPanel] = useState(false);
  const [textDraft, setTextDraft] = useState<TextDraft | null>(null);
  const [status, setStatus] = useState<SyncStatus>("local");
  const [peers, setPeers] = useState<Presence[]>([]);
  const [selectionCount, setSelectionCount] = useState(0);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [zoom, setZoom] = useState(1);
  const [reloadNonce, setReloadNonce] = useState(0);

  onFocusHandledRef.current = props.onFocusHandled;
  onUpdateAvailableRef.current = props.onUpdateAvailable;
  toolRef.current = tool;
  pageIndexRef.current = pageIndex;
  brushesRef.current = brushes;

  const author = defaultDeviceName();

  openTextRef.current = (canonical, screen) => {
    const store = syncRef.current?.store;
    const loaded = manifest;
    const transformer = transformerRef.current;
    if (!store || !loaded || !transformer) return;
    const page = loaded.pages.find((candidate) => candidate.index === pageIndex);
    if (!page) return;
    const pageWidth = page.cropbox[2] - page.cropbox[0];
    const pageHeight = page.cropbox[3] - page.cropbox[1];
    const existing = store.listTexts(pageIndex).find((text) => {
      const lines = text.text.split("\n").length;
      const height = text.fontSize * 1.35 * Math.max(1, lines);
      return (
        canonical.x >= text.x &&
        canonical.x <= text.x + text.width &&
        canonical.y <= text.y &&
        canonical.y >= text.y - height
      );
    });
    if (existing) {
      const topLeft = transformer.canonicalToScreen(existing.x, existing.y);
      setTextDraft({
        id: existing.id,
        x: existing.x,
        y: existing.y,
        screen: {
          x: Math.max(8, Math.min(topLeft.x, (canvasRef.current?.width ?? 1000) - 300)),
          y: Math.max(8, topLeft.y),
        },
        text: existing.text,
        created: existing.created,
      });
      return;
    }
    const x = Math.min(Math.max(2, canonical.x), Math.max(2, pageWidth - 48));
    const y = Math.min(Math.max(32, canonical.y), Math.max(32, pageHeight - 2));
    setTextDraft({
      id: null,
      x,
      y,
      screen: {
        x: Math.max(8, Math.min(screen.x, (canvasRef.current?.width ?? 1000) - 300)),
        y: Math.max(8, screen.y),
      },
      text: "",
      created: 0,
    });
  };

  const commitTextDraft = (): void => {
    const draft = textDraft;
    const store = syncRef.current?.store;
    if (!draft || !store) return;
    const content = draft.text.replace(/\r/g, "");
    if (content.trim() === "") {
      if (draft.id) store.delete([draft.id]);
      setTextDraft(null);
      surfaceRef.current?.refreshInk();
      return;
    }
    const fontSize = 14;
    const canvas = document.createElement("canvas");
    const context = canvas.getContext("2d");
    let measured = 80;
    if (context) {
      context.font = `${fontSize}px "Microsoft YaHei", "Noto Sans CJK SC", sans-serif`;
      for (const line of content.split("\n")) {
        measured = Math.max(measured, context.measureText(line).width + 8);
      }
    }
    const page = manifest?.pages.find((candidate) => candidate.index === pageIndex);
    const pageWidth = page ? page.cropbox[2] - page.cropbox[0] : 600;
    const width = Math.min(Math.max(80, Math.ceil(measured)), Math.max(80, pageWidth - draft.x - 2));
    // Text values are immutable in the PDF reconciliation model: an edited
    // annotation gets a fresh id and tombstones the old one so the baker
    // removes and re-adds the `/NM` instead of skipping it as present.
    if (draft.id) store.delete([draft.id]);
    const record: TextAnnotation = {
      id: uuidv7(),
      page: pageIndex,
      x: draft.x,
      y: draft.y,
      width,
      fontSize,
      color: brushes.colors.pen,
      text: content,
      created: draft.created || Date.now(),
      author,
    };
    store.addText(record);
    surfaceRef.current?.recordTextChange(
      [record.id],
      draft.id ? [draft.id] : [],
    );
    setTextDraft(null);
    surfaceRef.current?.refreshInk();
  };

  const cancelTextDraft = (): void => {
    setTextDraft(null);
  };

  const publishZoom = useCallback((scale: number): void => {
    cancelAnimationFrame(zoomFrameRef.current);
    zoomFrameRef.current = requestAnimationFrame(() => setZoom(scale));
  }, []);

  useEffect(() => () => cancelAnimationFrame(zoomFrameRef.current), []);

  // Engine wiring: canvas, tile source, CRDT sync and the manifest.
  useEffect(() => {
    const stage = stageRef.current;
    if (!stage) return;
    let cancelled = false;
    setManifest(null);
    setLoadError(null);

    const canvas = new TriLayerCanvas(stage);
    canvasRef.current = canvas;
    const rect = stage.getBoundingClientRect();
    canvas.resize(Math.max(1, rect.width), Math.max(1, rect.height));

    const tileSource = new TileSource(props.config.serverUrl, props.docId, props.config.token);
    tileSourceRef.current = tileSource;

    const sync = new SyncManager({
      serverUrl: props.config.serverUrl,
      docId: props.docId,
      token: props.config.token,
      name: author,
      onStatus: (next) => {
        setStatus(next);
        if (next === "live") setLoadError(null);
      },
      onPresence: setPeers,
      onError: (message) => setLoadError(message),
      onDocEvent: (event) => {
        revisionRef.current = { epoch: event.epoch, inkRev: event.inkRev };
        if (event.kind === 9) {
          onUpdateAvailableRef.current?.();
          return;
        }
        if (event.kind === 2) {
          // Page geometry moved: rebuild the manifest (and the page surface).
          void tileSource
            .refreshManifest()
            .then((loaded) => {
              if (cancelled) return;
              manifestRef.current = loaded;
              revisionRef.current = { epoch: loaded.epoch, inkRev: loaded.ink_rev };
              setManifest(loaded);
              setPageIndex((current) => Math.min(Math.max(1, current), loaded.page_count));
            })
            .catch(() => undefined);
        } else if (event.kind === 0 || event.kind === 4) {
          // File bytes changed but page boxes still line up: only the bitmap
          // epoch is stale. Ink comes from the CRDT, so no ink rebuild here.
          surfaceRef.current?.redrawAll();
        }
      },
      onServerWelcome: (info) => {
        // Reconnects can miss DOC_EVENTs emitted while offline. A changed file
        // epoch invalidates every immutable tile URL.
        if (info.epoch === revisionRef.current.epoch) return;
        revisionRef.current = { epoch: info.epoch, inkRev: info.inkRev };
        void tileSource
          .refreshManifest()
          .then((loaded) => {
            if (cancelled) return;
            const previous = manifestRef.current;
            manifestRef.current = loaded;
            revisionRef.current = { epoch: loaded.epoch, inkRev: loaded.ink_rev };
            if (!previous || previous.page_box_sig !== loaded.page_box_sig) {
              setManifest(loaded);
              setPageIndex((current) => Math.min(Math.max(1, current), loaded.page_count));
            } else {
              surfaceRef.current?.redrawAll();
            }
          })
          .catch(() => undefined);
      },
      onLiveStroke: (live) => surfaceRef.current?.applyRemoteLive(live),
    });
    syncRef.current = sync;
    void sync.connect();

    void (async () => {
      try {
        const loaded = await tileSource.manifest();
        if (!cancelled) {
          manifestRef.current = loaded;
          revisionRef.current = { epoch: loaded.epoch, inkRev: loaded.ink_rev };
          setManifest(loaded);
          setPageIndex((current) => Math.min(Math.max(1, current), loaded.page_count));
        }
      } catch (error) {
        if (!cancelled) setLoadError(error instanceof Error ? error.message : "manifest failed");
      }
    })();

    const observer = new ResizeObserver((entries) => {
      const entry = entries[0];
      if (!entry) return;
      const box = entry.contentRect;
      const surface = surfaceRef.current;
      const page = pageInfoRef.current;
      const fitBefore = page
        ? fitViewport(page.width, page.height, canvas.width, canvas.height)
        : null;
      const wasFit =
        fitBefore !== null &&
        surface !== null &&
        Math.abs(surface.viewport.scale - fitBefore.scale) < 1e-3;
      const changed = canvas.resize(Math.max(1, box.width), Math.max(1, box.height));
      if (changed && surface) {
        if (wasFit && page) {
          surface.setViewport(
            fitViewport(page.width, page.height, canvas.width, canvas.height),
          );
        } else {
          surface.redrawAll();
        }
      }
    });
    observer.observe(stage);

    return () => {
      cancelled = true;
      observer.disconnect();
      animatorRef.current?.cancel();
      surfaceRef.current?.destroy();
      surfaceRef.current = null;
      void sync.destroy();
      syncRef.current = null;
      tileSource.clearCache();
      canvas.destroy();
      canvasRef.current = null;
    };
  }, [props.config.serverUrl, props.config.token, props.docId, author, reloadNonce]);

  const runFocus = useCallback((link: DeepLink): void => {
    const surface = surfaceRef.current;
    const canvas = canvasRef.current;
    const transformer = transformerRef.current;
    if (!surface || !canvas || !transformer || !link.rect) return;
    pendingFocusRef.current = link;
    const animator = new ViewportFocusAnimator({
      getViewport: () => surface.viewport,
      setViewport: (viewport: Viewport) => surface.setViewport(viewport, { transient: true }),
      onSettled: () => surface.commitViewport(),
      reducedMotion: () => window.matchMedia("(prefers-reduced-motion: reduce)").matches,
      drawHighlight: (frame) => {
        // `refreshUi` clears the UI layer and repaints lasso/selection/live ink.
        surface.refreshUi();
        if (!frame) return;
        const ctx = canvas.context("ui");
        ctx.save();
        ctx.setTransform(canvas.dpr, 0, 0, canvas.dpr, 0, 0);
        drawFocusFrame(ctx, frame, { width: canvas.width, height: canvas.height });
        ctx.restore();
        if (link.strokes.length > 0) {
          const store = syncRef.current?.store;
          const strokes: Stroke[] = [];
          if (store) {
            for (const id of link.strokes) {
              const stroke = store.get(id);
              if (stroke && stroke.page === pageIndexRef.current) strokes.push(stroke);
            }
          }
          drawStrokePulse(
            ctx,
            strokes,
            transformer.canonicalMatrix(),
            canvas.dpr,
            Math.min(1, frame.alpha * 1.5),
          );
        }
        canvas.composite();
      },
      onComplete: () => {
        pendingFocusRef.current = null;
        onFocusHandledRef.current();
        surface.refreshUi();
        window.dispatchEvent(
          new CustomEvent("inklayer:focus-complete", {
            detail: { doc: link.doc, page: link.page, rect: link.rect },
          }),
        );
      },
    });
    animatorRef.current?.cancel();
    animatorRef.current = animator;
    void animator.focus(transformer, link.rect, canvas.width, canvas.height);
  }, []);
  runFocusRef.current = runFocus;

  useEffect(() => {
    const link = props.focus;
    if (!link || !manifest) return;
    pendingFocusRef.current = link;
    if (link.page !== pageIndex) {
      setPageIndex(link.page);
      return;
    }
    runFocusRef.current(link);
  }, [props.focus, manifest, pageIndex]);

  // One ink surface per page; rebuilt whenever the page or manifest changes.
  useEffect(() => {
    const loaded = manifest;
    const sync = syncRef.current;
    const canvas = canvasRef.current;
    const tileSource = tileSourceRef.current;
    if (!loaded || !sync || !canvas || !tileSource) return;
    const page = loaded.pages.find((candidate) => candidate.index === pageIndex);
    if (!page) return;

    const pageBox: PageBox = TileSource.pageBox(page);
    const fit = fitViewport(page.display_width, page.display_height, canvas.width, canvas.height);
    const transformer = new CoordTransformer(pageBox, fit);
    transformerRef.current = transformer;

    pageInfoRef.current = { width: page.display_width, height: page.display_height };
    const surface = new InkSurface({
      canvas,
      transformer,
      store: sync.store,
      sync,
      author,
      page: pageIndex,
      tileSource,
      getRevision: () => revisionRef.current,
      onViewportChange: (viewport) => {
        transformer.setViewport(viewport);
        publishZoom(viewport.scale);
      },
      onSelectionChange: (selection) => setSelectionCount(selection.length),
      onTextRequest: (canonical, screen) => openTextRef.current(canonical, screen),
    });
    surfaceRef.current = surface;
    surface.setTool(toolRef.current);
    applyBrushToSurface(surface, toolRef.current, brushesRef.current);
    surface.setViewport(fit);
    publishZoom(fit.scale);

    // Page transition: slide in the direction of travel, plain fade on first paint.
    const previous = pageTurnRef.current;
    pageTurnRef.current = pageIndex;
    const turn =
      previous === 0 || previous === pageIndex
        ? "page-turn-in"
        : pageIndex > previous
          ? "page-turn-next"
          : "page-turn-prev";
    const element = canvas.element;
    element.classList.remove("page-turn-in", "page-turn-next", "page-turn-prev");
    void element.offsetWidth; // restart the animation
    element.classList.add(turn);

    if (pendingFocusRef.current?.page === pageIndex && pendingFocusRef.current.rect) {
      const link = pendingFocusRef.current;
      requestAnimationFrame(() => runFocusRef.current(link));
    }

    return () => {
      surface.destroy();
      if (surfaceRef.current === surface) surfaceRef.current = null;
    };
  }, [manifest, pageIndex, author, publishZoom]);

  useEffect(() => {
    setPageInput(String(pageIndex));
    setTextDraft(null);
  }, [pageIndex, props.docId]);

  useEffect(() => {
    document.title = manifest ? `${basename(manifest.path)} — Vessel PDF` : "Vessel PDF";
  }, [manifest]);

  const pageCount = manifest?.page_count ?? 0;

  const activeBrushTool: BrushTool | null =
    tool === "pen" || tool === "highlighter" || tool === "marker" ? tool : null;
  const activeColor = activeBrushTool ? brushes.colors[activeBrushTool] : 0;

  const goToPage = (target: number): void => {
    setPageIndex(Math.min(Math.max(1, Math.round(target)), Math.max(1, pageCount)));
  };

  const commitPageInput = (): void => {
    const parsed = Number(pageInput);
    if (pageInput.trim() !== "" && Number.isFinite(parsed) && parsed >= 1) goToPage(parsed);
    else setPageInput(String(pageIndex));
  };

  const commitBrushes = (next: BrushSettings): void => {
    brushesRef.current = next;
    setBrushes(next);
    saveBrushes(next);
    applyBrushToSurface(surfaceRef.current, tool, next);
  };

  const currentBrushValue = (): number => {
    if (tool === "eraser") return brushes.eraserRadius;
    if (tool === "lasso" || tool === "text") return 0;
    return brushes.widths[tool];
  };

  const adjustBrushWidth = (delta: number): void => {
    const range = widthRange(tool);
    setCurrentWidth(currentBrushValue() + delta, range);
  };

  const setCurrentWidth = (value: number, range = widthRange(tool)): void => {
    const nextValue = Math.min(range.max, Math.max(range.min, value));
    if (tool === "eraser") {
      commitBrushes({ ...brushesRef.current, eraserRadius: nextValue });
    } else if (tool === "pen" || tool === "highlighter" || tool === "marker") {
      commitBrushes({
        ...brushesRef.current,
        widths: { ...brushesRef.current.widths, [tool]: nextValue },
      });
    }
  };

  const setCurrentColor = (value: number): void => {
    if (tool === "eraser" || tool === "lasso" || tool === "text") return;
    commitBrushes({
      ...brushesRef.current,
      colors: { ...brushesRef.current.colors, [tool]: value },
    });
  };

  const resetCurrentBrush = (): void => {
    if (tool === "eraser") {
      commitBrushes({ ...brushesRef.current, eraserRadius: DEFAULT_BRUSHES.eraserRadius });
    } else if (tool === "pen" || tool === "highlighter" || tool === "marker") {
      commitBrushes({
        ...brushesRef.current,
        widths: { ...brushesRef.current.widths, [tool]: DEFAULT_BRUSHES.widths[tool] },
        colors: { ...brushesRef.current.colors, [tool]: DEFAULT_BRUSHES.colors[tool] },
      });
    }
  };

  const selectTool = (next: Tool): void => {
    setTool(next);
    toolRef.current = next;
    if (next !== "text") setTextDraft(null);
    surfaceRef.current?.setTool(next);
    applyBrushToSurface(surfaceRef.current, next, brushesRef.current);
  };

  const applyViewport = (viewport: Viewport): void => {
    surfaceRef.current?.setViewport(viewport);
    publishZoom(viewport.scale);
  };

  const zoomTo = (nextScale: number): void => {
    const surface = surfaceRef.current;
    const canvas = canvasRef.current;
    if (!surface || !canvas) return;
    const viewport = surface.viewport;
    const clamped = Math.max(MIN_SCALE, Math.min(MAX_SCALE, nextScale));
    const centerX = canvas.width / 2;
    const centerY = canvas.height / 2;
    const ratio = clamped / viewport.scale;
    applyViewport({
      scale: clamped,
      panX: centerX - (centerX - viewport.panX) * ratio,
      panY: centerY - (centerY - viewport.panY) * ratio,
    });
  };

  const fitPage = (): void => {
    const loaded = manifest;
    const canvas = canvasRef.current;
    if (!loaded || !canvas) return;
    const page = loaded.pages.find((candidate) => candidate.index === pageIndex);
    if (!page) return;
    applyViewport(
      fitViewport(page.display_width, page.display_height, canvas.width, canvas.height),
    );
  };

  const copySelectionLink = async (): Promise<void> => {
    const link = surfaceRef.current?.exportSelectionLink(
      resolveServerBase(props.config.serverUrl),
      props.docId,
    );
    if (!link) {
      props.notify("先用套索圈选笔画");
      return;
    }
    try {
      await navigator.clipboard.writeText(link);
      props.notify("已复制 Obsidian 双链", "success");
    } catch {
      props.notify(link);
    }
  };

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent): void => {
      if (event.defaultPrevented || isTypingTarget(event.target)) return;
      const surface = surfaceRef.current;
      if (event.ctrlKey || event.metaKey) {
        if (event.key.toLowerCase() === "z") {
          event.preventDefault();
          surface?.undo();
        }
        return;
      }
      if (event.altKey) return;
      const step = event.shiftKey ? 10 : 2;
      switch (event.key) {
        case "p":
        case "P":
          selectTool("pen");
          break;
        case "h":
        case "H":
          selectTool("highlighter");
          break;
        case "m":
        case "M":
          selectTool("marker");
          break;
        case "e":
        case "E":
          selectTool("eraser");
          break;
        case "l":
        case "L":
          selectTool("lasso");
          break;
        case "t":
        case "T":
          selectTool("text");
          break;
        case "[":
        case "【":
          event.preventDefault();
          adjustBrushWidth(-widthRange(tool).step);
          break;
        case "]":
        case "】":
          event.preventDefault();
          adjustBrushWidth(widthRange(tool).step);
          break;
        case "Delete":
        case "Backspace":
          if (selectionCount > 0) {
            event.preventDefault();
            surface?.deleteSelection();
          }
          break;
        case "ArrowLeft":
          if (selectionCount > 0) {
            event.preventDefault();
            surface?.nudgeSelection(-step, 0);
          }
          break;
        case "ArrowRight":
          if (selectionCount > 0) {
            event.preventDefault();
            surface?.nudgeSelection(step, 0);
          }
          break;
        case "ArrowUp":
          if (selectionCount > 0) {
            event.preventDefault();
            surface?.nudgeSelection(0, -step);
          }
          break;
        case "ArrowDown":
          if (selectionCount > 0) {
            event.preventDefault();
            surface?.nudgeSelection(0, step);
          }
          break;
        case "=":
        case "+":
          event.preventDefault();
          zoomTo((surfaceRef.current?.viewport.scale ?? 1) * 1.25);
          break;
        case "-":
        case "_":
          event.preventDefault();
          zoomTo((surfaceRef.current?.viewport.scale ?? 1) / 1.25);
          break;
        case "0":
          event.preventDefault();
          fitPage();
          break;
        case "PageDown":
          event.preventDefault();
          goToPage(pageIndex + 1);
          break;
        case "PageUp":
          event.preventDefault();
          goToPage(pageIndex - 1);
          break;
        case "Escape":
          surface?.clearSelection();
          break;
        default:
          return;
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  });

  return (
    <div className="viewer">
      <div className="docbar">
        <div className="doc-title" title={manifest?.path}>
          <span className="doc-name">{manifest ? basename(manifest.path) : "载入中…"}</span>
          {manifest ? <span className="doc-path">{dirname(manifest.path)}</span> : null}
        </div>

        <div className="control-group">
          <button
            className="icon-btn"
            aria-label="上一页"
            title="上一页（PgUp）"
            disabled={pageIndex <= 1}
            onClick={() => goToPage(pageIndex - 1)}
          >
            <Icon name="chevron-left" size={16} />
          </button>
          <input
            className="page-input"
            inputMode="numeric"
            aria-label="页码"
            value={pageInput}
            onChange={(event) => setPageInput(event.target.value)}
            onBlur={commitPageInput}
            onKeyDown={(event) => {
              if (event.key === "Enter") event.currentTarget.blur();
              if (event.key === "Escape") setPageInput(String(pageIndex));
            }}
          />
          <span className="page-total">/ {pageCount || "–"}</span>
          <button
            className="icon-btn"
            aria-label="下一页"
            title="下一页（PgDn）"
            disabled={pageIndex >= pageCount}
            onClick={() => goToPage(pageIndex + 1)}
          >
            <Icon name="chevron-right" size={16} />
          </button>
        </div>

        <div className="control-group">
          <button
            className="icon-btn"
            aria-label="缩小"
            title="缩小（−）"
            onClick={() => zoomTo((surfaceRef.current?.viewport.scale ?? 1) / 1.25)}
          >
            <Icon name="zoom-out" size={16} />
          </button>
          <button
            className="zoom-value"
            title="重置为 100%"
            onClick={() => zoomTo(1)}
          >
            {Math.round(zoom * 100)}%
          </button>
          <button
            className="icon-btn"
            aria-label="放大"
            title="放大（+）"
            onClick={() => zoomTo((surfaceRef.current?.viewport.scale ?? 1) * 1.25)}
          >
            <Icon name="zoom-in" size={16} />
          </button>
          <button className="btn subtle sm" title="适应页面（0）" onClick={fitPage}>
            <Icon name="fit" size={14} />
            适应
          </button>
        </div>

        <span className="spacer" />

        <div className="sync-pill" title="同步状态">
          <span className={`dot ${status}`} />
          <span>{statusLabel(status)}</span>
          {peers.length > 0 ? (
            <span className="peers" title={`${peers.length + 1} 端在线`}>
              <Icon name="users" size={13} />
              {peers.length + 1}
            </span>
          ) : null}
        </div>
      </div>

      <div className="canvas-area">
        <div
          className="toolrail"
          role="toolbar"
          aria-label="书写工具"
          style={{ "--tool-index": TOOLS.findIndex((item) => item.id === tool) } as CSSProperties}
        >
          <span className="tool-indicator" aria-hidden="true" />
          {TOOLS.map((item) => (
            <button
              key={item.id}
              className={tool === item.id ? "tool-btn active" : "tool-btn"}
              aria-pressed={tool === item.id}
              aria-label={item.label}
              title={`${item.label}（${item.shortcut}）`}
              onClick={() => selectTool(item.id)}
            >
              <Icon name={item.icon} size={20} />
              {item.swatch ? <span className="swatch" style={{ background: item.swatch }} /> : null}
            </button>
          ))}
          <div className="brush-anchor">
            <button
              className={brushPanel ? "tool-btn brush-open" : "tool-btn"}
              aria-label="画笔设置"
              aria-expanded={brushPanel}
              title="画笔粗细与颜色（[ / ]）"
              onClick={() => setBrushPanel((open) => !open)}
            >
              <Icon name="sliders" size={20} />
            </button>
            {brushPanel ? (
              <div className="brush-popover" role="dialog" aria-label="画笔设置">
                <div className="brush-head">
                  <strong>{TOOLS.find((item) => item.id === tool)?.label ?? "画笔"}</strong>
                  <button
                    className="brush-reset"
                    onClick={resetCurrentBrush}
                    disabled={tool === "lasso" || tool === "text"}
                  >
                    默认
                  </button>
                </div>
                {tool === "lasso" || tool === "text" ? (
                  <p className="brush-hint">
                    {tool === "text" ? "文本工具固定 14 pt，点击页面放置。" : "套索没有笔刷参数。"}
                  </p>
                ) : (
                  <>
                    <label className="brush-row" htmlFor="brush-width">
                      <span>粗细</span>
                      <span className="brush-value">{currentBrushValue().toFixed(1)} pt</span>
                    </label>
                    <input
                      id="brush-width"
                      className="brush-range"
                      type="range"
                      min={widthRange(tool).min}
                      max={widthRange(tool).max}
                      step={widthRange(tool).step}
                      value={currentBrushValue()}
                      onChange={(event) => setCurrentWidth(Number(event.target.value))}
                    />
                    {activeBrushTool ? (
                      <div className="brush-swatches" role="group" aria-label="颜色">
                        {COLOR_PALETTE.map((entry) => (
                          <button
                            key={entry.value}
                            className={
                              activeColor === entry.value
                                ? "brush-swatch selected"
                                : "brush-swatch"
                            }
                            style={{ background: cssColor(entry.value) }}
                            aria-label={entry.label}
                            aria-pressed={activeColor === entry.value}
                            title={entry.label}
                            onClick={() => setCurrentColor(entry.value)}
                          />
                        ))}
                      </div>
                    ) : null}
                    <p className="brush-hint">
                      {tool === "eraser" ? "只影响擦除命中半径" : "压感仍会调制落笔粗细"}
                    </p>
                  </>
                )}
              </div>
            ) : null}
          </div>
          <span className="rail-sep" />
          <button
            className="tool-btn"
            aria-label="撤销"
            title="撤销（Ctrl/⌘+Z）"
            onClick={() => surfaceRef.current?.undo()}
          >
            <Icon name="undo" size={20} />
          </button>
          <span className="rail-spacer" />
          <button
            className="tool-btn"
            aria-label="键盘快捷键"
            title="键盘快捷键（?）"
            onClick={props.onOpenShortcuts}
          >
            <Icon name="keyboard" size={20} />
          </button>
        </div>

        <div className="stage" ref={stageRef}>
          {!manifest && !loadError ? (
            <div className="veil">
              <InkLoader />
              <span>正在载入文档…</span>
            </div>
          ) : null}
          {loadError ? (
            <div className="banner error" role="alert">
              <Icon name="alert" size={16} />
              <span>{loadError}</span>
              <button className="btn subtle sm" onClick={() => setReloadNonce((value) => value + 1)}>
                重试
              </button>
              <button className="icon-btn sm" aria-label="关闭提示" onClick={() => setLoadError(null)}>
                <Icon name="close" size={14} />
              </button>
            </div>
          ) : null}
          {textDraft ? (
            <div
              className="text-editor"
              style={{ left: textDraft.screen.x, top: textDraft.screen.y }}
            >
              <textarea
                autoFocus
                className="text-editor-input"
                aria-label="插入文本"
                placeholder="输入文本，Ctrl/⌘+Enter 完成"
                rows={3}
                maxLength={4000}
                value={textDraft.text}
                spellCheck={false}
                onChange={(event) =>
                  setTextDraft((current) =>
                    current ? { ...current, text: event.target.value } : current,
                  )
                }
                onKeyDown={(event) => {
                  if (event.key === "Escape") {
                    event.preventDefault();
                    cancelTextDraft();
                  } else if ((event.ctrlKey || event.metaKey) && event.key === "Enter") {
                    event.preventDefault();
                    commitTextDraft();
                  }
                }}
              />
              <div className="text-editor-actions">
                <button className="btn subtle sm" onClick={cancelTextDraft}>
                  取消
                </button>
                <button className="btn primary sm" onClick={commitTextDraft}>
                  完成
                </button>
              </div>
            </div>
          ) : null}
          {selectionCount > 0 ? (
            <div className="selection-bar" role="toolbar" aria-label="选区操作">
              <span className="selection-count">已选 {selectionCount} 笔</span>
              <button
                className="icon-btn"
                aria-label="左移"
                title="左移（←）"
                onClick={() => surfaceRef.current?.nudgeSelection(-2, 0)}
              >
                <Icon name="arrow-left" size={16} />
              </button>
              <button
                className="icon-btn"
                aria-label="右移"
                title="右移（→）"
                onClick={() => surfaceRef.current?.nudgeSelection(2, 0)}
              >
                <Icon name="arrow-right" size={16} />
              </button>
              <span className="bar-sep" />
              <button className="btn subtle sm" onClick={() => void copySelectionLink()}>
                <Icon name="link" size={14} />
                复制双链
              </button>
              <button className="btn danger sm" onClick={() => surfaceRef.current?.deleteSelection()}>
                <Icon name="trash" size={14} />
                删除
              </button>
              <button
                className="icon-btn sm"
                aria-label="取消选区"
                title="取消选区（Esc）"
                onClick={() => surfaceRef.current?.clearSelection()}
              >
                <Icon name="close" size={14} />
              </button>
            </div>
          ) : null}
        </div>
      </div>
    </div>
  );
}
