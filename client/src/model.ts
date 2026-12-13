/** Shared stroke model. Wire/CRDT encoding mirrors `server/src/crdt/schema.rs`. */

export type ToolName = "pen" | "highlighter" | "marker";

export const TOOL_CODE: Readonly<Record<ToolName, number>> = {
  pen: 0,
  highlighter: 1,
  marker: 2,
};

export const TOOL_ALPHA: Readonly<Record<ToolName, number>> = {
  pen: 1,
  highlighter: 0.32,
  marker: 0.85,
};

export const TOOL_COLOR: Readonly<Record<ToolName, number>> = {
  pen: 0x111827ff,
  highlighter: 0xffd400ff,
  marker: 0x2563ebff,
};

export const TOOL_WIDTH: Readonly<Record<ToolName, number>> = {
  pen: 2.2,
  highlighter: 14,
  marker: 4.5,
};

export interface InkPoint {
  /** Canonical PDF user-space x (pt), origin CropBox lower-left. */
  x: number;
  /** Canonical PDF user-space y (pt). */
  y: number;
  /** Normalized pressure 0..1. */
  pressure: number;
  /** Milliseconds since stroke start, 0..65535. */
  t: number;
}

export type Bbox = readonly [number, number, number, number];

export interface Stroke {
  id: string;
  page: number;
  tool: ToolName;
  color: number;
  width: number;
  points: InkPoint[];
  bbox: Bbox;
  created: number;
  author: string;
}

/** A text annotation; `x`/`y` are the canonical top-left corner. */
export interface TextAnnotation {
  id: string;
  page: number;
  x: number;
  y: number;
  width: number;
  fontSize: number;
  color: number;
  text: string;
  created: number;
  author: string;
}

export interface TextValue {
  page: number;
  x: number;
  y: number;
  width: number;
  font: number;
  color: number;
  text: string;
  created: number;
  author: string;
}

/** Shape stored in the Yjs `strokes` map (plain JSON-compatible value). */
export interface StrokeValue {
  page: number;
  tool: number;
  color: number;
  width: number;
  points: Uint8Array;
  bbox: number[];
  created: number;
  author: string;
}

const POINT_BYTES = 12;

export function encodePoints(points: readonly InkPoint[]): Uint8Array {
  const buffer = new ArrayBuffer(points.length * POINT_BYTES);
  const view = new DataView(buffer);
  for (let index = 0; index < points.length; index += 1) {
    const point = points[index]!;
    const offset = index * POINT_BYTES;
    view.setFloat32(offset, point.x, true);
    view.setFloat32(offset + 4, point.y, true);
    view.setUint16(
      offset + 8,
      Math.max(0, Math.min(65535, Math.round(point.pressure * 65535))),
      true,
    );
    view.setUint16(
      offset + 10,
      Math.max(0, Math.min(65535, Math.round(point.t))),
      true,
    );
  }
  return new Uint8Array(buffer);
}

export function decodePoints(bytes: Uint8Array): InkPoint[] {
  const points: InkPoint[] = [];
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const count = Math.floor(bytes.byteLength / POINT_BYTES);
  for (let index = 0; index < count; index += 1) {
    const offset = index * POINT_BYTES;
    points.push({
      x: view.getFloat32(offset, true),
      y: view.getFloat32(offset + 4, true),
      pressure: view.getUint16(offset + 8, true) / 65535,
      t: view.getUint16(offset + 10, true),
    });
  }
  return points;
}

export function bboxOf(
  points: readonly InkPoint[],
  widthPt: number,
): [number, number, number, number] {
  let minX = Number.POSITIVE_INFINITY;
  let minY = Number.POSITIVE_INFINITY;
  let maxX = Number.NEGATIVE_INFINITY;
  let maxY = Number.NEGATIVE_INFINITY;
  for (const point of points) {
    minX = Math.min(minX, point.x);
    minY = Math.min(minY, point.y);
    maxX = Math.max(maxX, point.x);
    maxY = Math.max(maxY, point.y);
  }
  if (!Number.isFinite(minX)) {
    return [0, 0, 0, 0];
  }
  const pad = widthPt / 2 + 1;
  return [minX - pad, minY - pad, maxX + pad, maxY + pad];
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

export function isStrokeValue(value: unknown): value is StrokeValue {
  if (!isRecord(value)) return false;
  return (
    typeof value["page"] === "number" &&
    typeof value["tool"] === "number" &&
    typeof value["color"] === "number" &&
    typeof value["width"] === "number" &&
    value["points"] instanceof Uint8Array &&
    Array.isArray(value["bbox"]) &&
    typeof value["created"] === "number" &&
    typeof value["author"] === "string"
  );
}

export function toolFromCode(code: number): ToolName {
  if (code === TOOL_CODE.highlighter) return "highlighter";
  if (code === TOOL_CODE.marker) return "marker";
  return "pen";
}

export function decodeStroke(id: string, value: unknown): Stroke | null {
  if (!isStrokeValue(value)) return null;
  const bbox = value.bbox;
  if (bbox.length < 4) return null;
  const b0 = bbox[0];
  const b1 = bbox[1];
  const b2 = bbox[2];
  const b3 = bbox[3];
  if (
    typeof b0 !== "number" ||
    typeof b1 !== "number" ||
    typeof b2 !== "number" ||
    typeof b3 !== "number"
  ) {
    return null;
  }
  return {
    id,
    page: value.page,
    tool: toolFromCode(value.tool),
    color: value.color,
    width: value.width,
    points: decodePoints(value.points),
    bbox: [b0, b1, b2, b3],
    created: value.created,
    author: value.author,
  };
}

export function toStrokeValue(stroke: Stroke): StrokeValue {
  return {
    page: stroke.page,
    tool: TOOL_CODE[stroke.tool],
    color: stroke.color,
    width: stroke.width,
    points: encodePoints(stroke.points),
    bbox: [...stroke.bbox],
    created: stroke.created,
    author: stroke.author,
  };
}

/** RFC 9562 UUIDv7, sortable by time. */
export function uuidv7(): string {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  const now = Date.now();
  // 48-bit big-endian timestamp.
  bytes[0] = Math.floor(now / 2 ** 40) & 0xff;
  bytes[1] = Math.floor(now / 2 ** 32) & 0xff;
  bytes[2] = Math.floor(now / 2 ** 24) & 0xff;
  bytes[3] = Math.floor(now / 2 ** 16) & 0xff;
  bytes[4] = Math.floor(now / 2 ** 8) & 0xff;
  bytes[5] = now & 0xff;
  bytes[6] = (bytes[6]! & 0x0f) | 0x70;
  bytes[8] = (bytes[8]! & 0x3f) | 0x80;
  const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

export function colorToCss(color: number, alpha = 1): string {
  const r = (color >>> 24) & 0xff;
  const g = (color >>> 16) & 0xff;
  const b = (color >>> 8) & 0xff;
  return `rgba(${r}, ${g}, ${b}, ${alpha})`;
}
