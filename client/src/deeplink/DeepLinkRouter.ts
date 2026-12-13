/** `inklayer://open` parser + dispatcher (cold start and warm wake). */

export type DeepLinkRect = readonly [number, number, number, number];

export interface DeepLink {
  doc: string;
  page: number;
  rect: DeepLinkRect | null;
  strokes: string[];
  raw: string;
}

const DOC_ID = /^[0-9a-f]{64}$/i;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function parseDeepLink(input: string): DeepLink | null {
  let url: URL;
  try {
    url = new URL(input);
  } catch {
    return null;
  }
  // Chromium's URL parser treats custom schemes inconsistently: on desktop
  // `inklayer://open?...` yields host="open", while Android WebView yields
  // host="" and pathname="//open". Accept both forms.
  const nativeAction = url.host || url.pathname.replace(/^\/+/, "").split("/")[0];
  const isNative =
    (url.protocol === "vesselpdf:" || url.protocol === "inklayer:") &&
    nativeAction === "open";
  const isWeb = url.pathname === "/open" && (url.protocol === "http:" || url.protocol === "https:");
  if (!isNative && !isWeb) {
    return null;
  }
  const doc = url.searchParams.get("doc") ?? "";
  if (!DOC_ID.test(doc)) {
    return null;
  }
  const pageRaw = Number(url.searchParams.get("page") ?? "1");
  const page = Number.isFinite(pageRaw) && pageRaw >= 1 ? Math.floor(pageRaw) : 1;

  let rect: DeepLinkRect | null = null;
  const rectRaw = url.searchParams.get("rect");
  if (rectRaw) {
    const parts = rectRaw.split(",").map((value) => Number(value.trim()));
    if (
      parts.length === 4 &&
      parts.every((value) => Number.isFinite(value)) &&
      (parts[2] ?? 0) > 0 &&
      (parts[3] ?? 0) > 0
    ) {
      rect = [parts[0] ?? 0, parts[1] ?? 0, parts[2] ?? 0, parts[3] ?? 0];
    }
  }

  const strokes = (url.searchParams.get("strokes") ?? "")
    .split(",")
    .map((value) => value.trim())
    .filter((value) => UUID.test(value));

  return { doc: doc.toLowerCase(), page, rect, strokes, raw: input };
}

export class DeepLinkRouter {
  private pending: DeepLink | null = null;

  private listener: ((link: DeepLink) => void) | null = null;

  constructor() {
    if (typeof window !== "undefined") {
      const initial = window.__INKLAYER_INITIAL_URL__;
      if (typeof initial === "string") {
        this.pending = parseDeepLink(initial);
        delete window.__INKLAYER_INITIAL_URL__;
      }
    }
  }

  onLink(listener: (link: DeepLink) => void): () => void {
    this.listener = listener;
    if (this.pending) {
      const link = this.pending;
      this.pending = null;
      queueMicrotask(() => listener(link));
    }
    return () => {
      if (this.listener === listener) this.listener = null;
    };
  }

  handle(input: string): boolean {
    const link = parseDeepLink(input);
    if (!link) return false;
    if (this.listener) this.listener(link);
    else this.pending = link;
    return true;
  }

  /** Subscribe to Tauri's forwarded URL event and browser `/open` routes. */
  start(): () => void {
    if (typeof window === "undefined") return () => undefined;
    const onBridge = (event: Event) => {
      const detail = (event as CustomEvent<{ url?: string }>).detail;
      if (detail?.url) this.handle(detail.url);
    };
    window.addEventListener("inklayer:deep-link", onBridge);
    const web = parseDeepLink(window.location.href);
    if (web) this.handle(web.raw);
    return () => window.removeEventListener("inklayer:deep-link", onBridge);
  }
}

declare global {
  interface Window {
    __INKLAYER_INITIAL_URL__?: string;
  }
}
