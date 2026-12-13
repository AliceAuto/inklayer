/** Viewport-driven tile streaming (Zero-Bloat invariant). */

import type { CoordTransformer, PageBox } from "../engine/coord/CoordTransformer";
import { resolveServerBase } from "../platform/base";

export interface ManifestPage {
  index: number;
  width: number;
  height: number;
  display_width: number;
  display_height: number;
  cropbox: [number, number, number, number];
  rotation: number;
  object_id: number;
}

export interface Manifest {
  doc_id: string;
  path: string;
  page_count: number;
  pages: ManifestPage[];
  page_box_sig: string;
  content_hash: string;
  epoch: number;
  ink_rev: number;
  pdf_size: number;
  status: string;
}

interface TileKey {
  page: number;
  z: number;
  x: number;
  y: number;
  epoch: number;
}

interface InflightTile {
  controller: AbortController;
  waiters: number;
  promise: Promise<ImageBitmap | null>;
}

export const TILE_PX = 512;
/** ~96 MiB of decoded tiles on desktop; tighter budget for Android WebView. */
const TILE_CACHE_LIMIT =
  typeof navigator !== "undefined" && /Android/i.test(navigator.userAgent) ? 64 : 96;

export class TileSource {
  private readonly cache = new Map<string, ImageBitmap>();

  private readonly inflight = new Map<string, InflightTile>();

  private manifestValue: Manifest | null = null;

  private contentTag = "";

  private readonly baseUrl: string;

  constructor(
    baseUrl: string,
    private readonly docId: string,
    private readonly token: string,
  ) {
    this.baseUrl = resolveServerBase(baseUrl);
  }

  async manifest(): Promise<Manifest> {
    if (this.manifestValue) return this.manifestValue;
    const response = await fetch(`${this.baseUrl}/api/v1/docs/${this.docId}/manifest`, {
      headers: { Authorization: `Bearer ${this.token}` },
    });
    if (!response.ok) {
      throw new Error(`manifest failed: ${response.status}`);
    }
    const manifest = (await response.json()) as Manifest;
    this.contentTag =
      typeof manifest.content_hash === "string" ? manifest.content_hash.slice(0, 16) : "";
    this.manifestValue = manifest;
    return manifest;
  }

  async refreshManifest(): Promise<Manifest> {
    this.manifestValue = null;
    return this.manifest();
  }

  static pageBox(page: ManifestPage): PageBox {
    return {
      index: page.index,
      crop: page.cropbox,
      rotation: page.rotation === 90 || page.rotation === 180 || page.rotation === 270 ? page.rotation : 0,
    };
  }

  private key(input: TileKey): string {
    // Tiles exclude baked annotations, so ink revisions do not participate:
    // otherwise every committed stroke would evict every visible tile. The
    // content tag pins immutable URLs to the page content they were made from.
    return `${this.contentTag}:${input.epoch}:${input.page}:${input.z}:${input.x}:${input.y}`;
  }

  private async fetchTile(key: TileKey, signal: AbortSignal): Promise<ImageBitmap | null> {
    const cacheKey = this.key(key);
    const cached = this.cache.get(cacheKey);
    if (cached) return cached;
    const response = await fetch(
      `${this.baseUrl}/api/v1/docs/${this.docId}/pages/${key.page}/tile?z=${key.z}&x=${key.x}&y=${key.y}&e=${key.epoch}&c=${encodeURIComponent(this.contentTag)}`,
      { headers: { Authorization: `Bearer ${this.token}` }, signal },
    );
    if (!response.ok) return null;
    const bitmap = await createImageBitmap(await response.blob());
    if (signal.aborted) {
      bitmap.close();
      return null;
    }
    this.cache.set(cacheKey, bitmap);
    // Bound cache: drop oldest entries beyond the tile budget.
    while (this.cache.size > TILE_CACHE_LIMIT) {
      const first = this.cache.keys().next();
      if (first.done) break;
      const value = this.cache.get(first.value);
      value?.close();
      this.cache.delete(first.value);
    }
    return bitmap;
  }

  /**
   * Load one tile, sharing an in-flight HTTP request between render passes.
   * An aborted caller stops waiting; the request is cancelled only once every
   * waiter has gone away.
   */
  private loadTile(key: TileKey, signal?: AbortSignal): Promise<ImageBitmap | null> {
    const cacheKey = this.key(key);
    const cached = this.cache.get(cacheKey);
    if (cached) return Promise.resolve(cached);
    if (signal?.aborted) return Promise.resolve(null);

    let shared = this.inflight.get(cacheKey);
    if (!shared) {
      const controller = new AbortController();
      const created: InflightTile = {
        controller,
        waiters: 0,
        promise: this.fetchTile(key, controller.signal).finally(() => {
          if (this.inflight.get(cacheKey) === created) this.inflight.delete(cacheKey);
        }),
      };
      shared = created;
      this.inflight.set(cacheKey, shared);
    }
    shared.waiters += 1;

    return new Promise((resolve) => {
      let settled = false;
      const finish = (value: ImageBitmap | null): void => {
        if (settled) return;
        settled = true;
        signal?.removeEventListener("abort", onAbort);
        shared.waiters -= 1;
        if (shared.waiters <= 0) {
          shared.controller.abort();
          if (this.inflight.get(cacheKey) === shared) this.inflight.delete(cacheKey);
        }
        resolve(signal?.aborted ? null : value);
      };
      const onAbort = (): void => finish(null);
      signal?.addEventListener("abort", onAbort, { once: true });
      shared.promise.then(finish, () => finish(null));
    });
  }

  /**
   * Render the page's visible tiles into the base layer.
   * `onTile` is called after each successful tile so the caller can composite.
   */
  async renderBase(
    ctx: CanvasRenderingContext2D | OffscreenCanvasRenderingContext2D,
    transformer: CoordTransformer,
    viewportWidth: number,
    viewportHeight: number,
    epoch: number,
    onTile: () => void,
    signal?: AbortSignal,
  ): Promise<void> {
    const page = transformer.page;
    const scale = transformer.scale;
    const display = transformer.displaySize;
    const z = Math.max(0, Math.min(10, Math.round(2 * Math.log2(Math.max(0.5, scale) / 0.5))));
    const tileScale = 0.5 * 2 ** (z / 2);
    const tilePts = TILE_PX / tileScale;
    const pixelWidth = Math.ceil(display.width * tileScale);
    const pixelHeight = Math.ceil(display.height * tileScale);
    const cols = Math.ceil(pixelWidth / TILE_PX);
    const rows = Math.ceil(pixelHeight / TILE_PX);

    // Visible tile range in display space (top-left origin, like the tile grid).
    const minDx = (0 - transformer.pan.x) / scale;
    const maxDx = (viewportWidth - transformer.pan.x) / scale;
    const minDyTop = (0 - transformer.pan.y) / scale;
    const maxDyBottom = (viewportHeight - transformer.pan.y) / scale;

    const firstCol = Math.max(0, Math.floor((minDx * tileScale) / TILE_PX));
    const lastCol = Math.min(cols - 1, Math.floor((maxDx * tileScale) / TILE_PX));
    const firstRow = Math.max(0, Math.floor((minDyTop * tileScale) / TILE_PX));
    const lastRow = Math.min(rows - 1, Math.floor((maxDyBottom * tileScale) / TILE_PX));

    const jobs: Promise<void>[] = [];
    for (let row = firstRow; row <= lastRow; row += 1) {
      for (let col = firstCol; col <= lastCol; col += 1) {
        jobs.push(
          this.loadTile(
            {
              page: page.index,
              z,
              x: col,
              y: row,
              epoch,
            },
            signal,
          ).then((bitmap) => {
            if (!bitmap || signal?.aborted) return;
            const left = (col * TILE_PX * scale) / tileScale + transformer.pan.x;
            const top = (row * TILE_PX * scale) / tileScale + transformer.pan.y;
            const size = tilePts * scale;
            ctx.drawImage(bitmap, left, top, size, size);
            onTile();
          }),
        );
      }
    }
    await Promise.allSettled(jobs);
  }

  clearCache(): void {
    for (const entry of this.inflight.values()) entry.controller.abort();
    this.inflight.clear();
    for (const bitmap of this.cache.values()) bitmap.close();
    this.cache.clear();
  }
}
