import * as Y from "yjs";
import {
  decodeStroke,
  toStrokeValue,
  type Stroke,
  type TextAnnotation,
  type TextValue,
} from "../model";

function decodeText(id: string, value: unknown): TextAnnotation | null {
  if (typeof value !== "object" || value === null) return null;
  const record = value as Record<string, unknown>;
  if (typeof record["text"] !== "string") return null;
  const numeric = (key: string): number | null =>
    typeof record[key] === "number" && Number.isFinite(record[key]) ? (record[key] as number) : null;
  const page = numeric("page");
  const x = numeric("x");
  const y = numeric("y");
  const width = numeric("width");
  const font = numeric("font");
  const color = numeric("color");
  const created = numeric("created");
  if (page === null || x === null || y === null || width === null || font === null || color === null) {
    return null;
  }
  return {
    id,
    page,
    x,
    y,
    width,
    fontSize: font,
    color,
    text: record["text"],
    created: created ?? 0,
    author: typeof record["author"] === "string" ? record["author"] : "",
  };
}

function toTextValue(text: TextAnnotation): TextValue {
  return {
    page: text.page,
    x: text.x,
    y: text.y,
    width: text.width,
    font: text.fontSize,
    color: text.color,
    text: text.text,
    created: text.created,
    author: text.author,
  };
}

/** CRDT view of the stroke/text maps + tombstone map (server schema v1). */
export class StrokeStore {
  readonly strokes: Y.Map<unknown>;

  readonly texts: Y.Map<unknown>;

  readonly tombstones: Y.Map<unknown>;

  private allCache: Stroke[] | null = null;

  private allTextsCache: TextAnnotation[] | null = null;

  private readonly pageCache = new Map<number, Stroke[]>();

  private readonly textPageCache = new Map<number, TextAnnotation[]>();

  constructor(private readonly doc: Y.Doc) {
    this.strokes = doc.getMap("strokes");
    this.texts = doc.getMap("texts");
    this.tombstones = doc.getMap("tombstones");
    // Values are immutable and only ever replaced as a whole, so a shallow
    // invalidation is enough. This avoids re-decoding every stroke whenever
    // the eraser, lasso or a repaint asks for the current page.
    const invalidate = (): void => {
      this.allCache = null;
      this.allTextsCache = null;
      this.pageCache.clear();
      this.textPageCache.clear();
    };
    this.strokes.observe(invalidate);
    this.texts.observe(invalidate);
    this.tombstones.observe(invalidate);
  }

  list(page?: number): Stroke[] {
    const all = this.allStrokes();
    if (page === undefined) return [...all];
    const cached = this.pageCache.get(page);
    if (cached) return [...cached];
    const filtered = all.filter((stroke) => stroke.page === page);
    this.pageCache.set(page, filtered);
    return [...filtered];
  }

  private allStrokes(): Stroke[] {
    if (this.allCache) return this.allCache;
    const out: Stroke[] = [];
    for (const [id, value] of this.strokes.entries()) {
      if (this.tombstones.has(id)) continue;
      const stroke = decodeStroke(id, value);
      if (stroke) out.push(stroke);
    }
    out.sort((a, b) => a.created - b.created || a.id.localeCompare(b.id));
    this.allCache = out;
    return out;
  }

  get(id: string): Stroke | null {
    if (this.tombstones.has(id)) return null;
    return decodeStroke(id, this.strokes.get(id));
  }

  listTexts(page?: number): TextAnnotation[] {
    const all = this.allTexts();
    if (page === undefined) return [...all];
    const cached = this.textPageCache.get(page);
    if (cached) return [...cached];
    const filtered = all.filter((text) => text.page === page);
    this.textPageCache.set(page, filtered);
    return [...filtered];
  }

  private allTexts(): TextAnnotation[] {
    if (this.allTextsCache) return this.allTextsCache;
    const out: TextAnnotation[] = [];
    for (const [id, value] of this.texts.entries()) {
      if (this.tombstones.has(id)) continue;
      const text = decodeText(id, value);
      if (text) out.push(text);
    }
    out.sort((a, b) => a.created - b.created || a.id.localeCompare(b.id));
    this.allTextsCache = out;
    return out;
  }

  getText(id: string): TextAnnotation | null {
    if (this.tombstones.has(id)) return null;
    return decodeText(id, this.texts.get(id));
  }

  addText(text: TextAnnotation): void {
    this.doc.transact(() => {
      this.texts.set(text.id, toTextValue(text));
      this.tombstones.delete(text.id);
    });
  }

  add(stroke: Stroke): void {
    this.doc.transact(() => {
      this.strokes.set(stroke.id, toStrokeValue(stroke));
      this.tombstones.delete(stroke.id);
    });
  }

  delete(ids: readonly string[]): void {
    if (ids.length === 0) return;
    this.doc.transact(() => {
      for (const id of ids) this.tombstones.set(id, true);
    });
  }

  restore(ids: readonly string[]): void {
    if (ids.length === 0) return;
    this.doc.transact(() => {
      for (const id of ids) this.tombstones.delete(id);
    });
  }

  transaction(mutate: () => void): void {
    this.doc.transact(mutate);
  }

  /** Subscribe to stroke/tombstone changes; returns an unsubscribe function. */
  observe(callback: () => void): () => void {
    const strokeObserver = () => callback();
    const textObserver = () => callback();
    const tombstoneObserver = () => callback();
    this.strokes.observe(strokeObserver);
    this.texts.observe(textObserver);
    this.tombstones.observe(tombstoneObserver);
    return () => {
      this.strokes.unobserve(strokeObserver);
      this.texts.unobserve(textObserver);
      this.tombstones.unobserve(tombstoneObserver);
    };
  }
}
