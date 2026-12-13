/**
 * Spatial tools: object eraser, lasso selection, copy-on-write move/scale and
 * Obsidian deep-link generation.
 *
 * Every coordinate here is canonical PDF user space. Screen conversion happens
 * exclusively through `CoordTransformer` before points reach this module.
 */

import { bboxOf, uuidv7, type Stroke } from "../../model";
import { QuadTree, type Bounds } from "./QuadTree";

export interface PointLike {
  x: number;
  y: number;
}

export interface MoveResult {
  deleted: string[];
  created: Stroke[];
}

export function distanceToSegment(p: PointLike, a: PointLike, b: PointLike): number {
  const dx = b.x - a.x;
  const dy = b.y - a.y;
  const lengthSquared = dx * dx + dy * dy;
  if (lengthSquared <= 1e-9) {
    return Math.hypot(p.x - a.x, p.y - a.y);
  }
  const t = Math.max(0, Math.min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared));
  return Math.hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy));
}

export function pointInPolygon(p: PointLike, polygon: readonly PointLike[]): boolean {
  let inside = false;
  for (let i = 0, j = polygon.length - 1; i < polygon.length; j = i, i += 1) {
    const a = polygon[i];
    const b = polygon[j];
    if (!a || !b) continue;
    const intersects =
      a.y > p.y !== b.y > p.y &&
      p.x < ((b.x - a.x) * (p.y - a.y)) / (b.y - a.y || Number.EPSILON) + a.x;
    if (intersects) inside = !inside;
  }
  return inside;
}

export function strokeHit(stroke: Stroke, point: PointLike, tolerance: number): boolean {
  const radius = stroke.width / 2 + tolerance;
  const [minX, minY, maxX, maxY] = stroke.bbox;
  if (point.x < minX - radius || point.x > maxX + radius) return false;
  if (point.y < minY - radius || point.y > maxY + radius) return false;
  const points = stroke.points;
  if (points.length === 1) {
    const only = points[0];
    return only ? Math.hypot(point.x - only.x, point.y - only.y) <= radius : false;
  }
  for (let index = 0; index + 1 < points.length; index += 1) {
    const a = points[index];
    const b = points[index + 1];
    if (a && b && distanceToSegment(point, a, b) <= radius) {
      return true;
    }
  }
  return false;
}

export function buildTree(strokes: readonly Stroke[]): QuadTree<Stroke> {
  let minX = Number.POSITIVE_INFINITY;
  let minY = Number.POSITIVE_INFINITY;
  let maxX = Number.NEGATIVE_INFINITY;
  let maxY = Number.NEGATIVE_INFINITY;
  for (const stroke of strokes) {
    minX = Math.min(minX, stroke.bbox[0]);
    minY = Math.min(minY, stroke.bbox[1]);
    maxX = Math.max(maxX, stroke.bbox[2]);
    maxY = Math.max(maxY, stroke.bbox[3]);
  }
  if (!Number.isFinite(minX)) {
    minX = 0;
    minY = 0;
    maxX = 1;
    maxY = 1;
  }
  const pad = 8;
  const tree = new QuadTree<Stroke>({
    minX: minX - pad,
    minY: minY - pad,
    maxX: maxX + pad,
    maxY: maxY + pad,
  });
  for (const stroke of strokes) tree.insert(stroke);
  return tree;
}

/** Object-level eraser: returns the ids the caller should tombstone. */
export function eraseAt(
  tree: QuadTree<Stroke>,
  point: PointLike,
  radiusPt: number,
): string[] {
  const candidates = tree.queryPoint(point.x, point.y, radiusPt);
  return candidates
    .filter((stroke) => strokeHit(stroke, point, radiusPt))
    .map((stroke) => stroke.id);
}

export function bboxIntersectsPolygon(bbox: readonly [number, number, number, number], polygon: readonly PointLike[]): boolean {
  let minX = Number.POSITIVE_INFINITY;
  let minY = Number.POSITIVE_INFINITY;
  let maxX = Number.NEGATIVE_INFINITY;
  let maxY = Number.NEGATIVE_INFINITY;
  for (const point of polygon) {
    minX = Math.min(minX, point.x);
    minY = Math.min(minY, point.y);
    maxX = Math.max(maxX, point.x);
    maxY = Math.max(maxY, point.y);
  }
  return !(bbox[2] < minX || bbox[0] > maxX || bbox[3] < minY || bbox[1] > maxY);
}

function segmentIntersectsPolygon(a: PointLike, b: PointLike, polygon: readonly PointLike[]): boolean {
  for (let i = 0, j = polygon.length - 1; i < polygon.length; j = i, i += 1) {
    const c = polygon[i];
    const d = polygon[j];
    if (!c || !d) continue;
    if (segmentsIntersect(a, b, c, d)) return true;
  }
  return false;
}

function orientation(a: PointLike, b: PointLike, c: PointLike): number {
  return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
}

function segmentsIntersect(a: PointLike, b: PointLike, c: PointLike, d: PointLike): boolean {
  const o1 = orientation(a, b, c);
  const o2 = orientation(a, b, d);
  const o3 = orientation(c, d, a);
  const o4 = orientation(c, d, b);
  return o1 * o2 <= 0 && o3 * o4 <= 0;
}

/** Lasso selection in canonical space. */
export function strokesInLasso(
  strokes: readonly Stroke[],
  polygon: readonly PointLike[],
): Stroke[] {
  if (polygon.length < 3) return [];
  return strokes.filter((stroke) => {
    if (!bboxIntersectsPolygon(stroke.bbox, polygon)) return false;
    if (stroke.points.some((point) => pointInPolygon(point, polygon))) return true;
    for (let index = 0; index + 1 < stroke.points.length; index += 1) {
      const a = stroke.points[index];
      const b = stroke.points[index + 1];
      if (a && b && segmentIntersectsPolygon(a, b, polygon)) return true;
    }
    return false;
  });
}

export function lassoBbox(polygon: readonly PointLike[]): [number, number, number, number] {
  let minX = Number.POSITIVE_INFINITY;
  let minY = Number.POSITIVE_INFINITY;
  let maxX = Number.NEGATIVE_INFINITY;
  let maxY = Number.NEGATIVE_INFINITY;
  for (const point of polygon) {
    minX = Math.min(minX, point.x);
    minY = Math.min(minY, point.y);
    maxX = Math.max(maxX, point.x);
    maxY = Math.max(maxY, point.y);
  }
  return [minX, minY, maxX, maxY];
}

/**
 * Copy-on-write translation: new stroke ids, old ids tombstoned.
 * The caller commits both lists in a single Yjs transaction.
 */
export function translateStrokes(
  strokes: readonly Stroke[],
  dx: number,
  dy: number,
  author: string,
): MoveResult {
  const created: Stroke[] = [];
  const now = Date.now();
  for (const stroke of strokes) {
    const points = stroke.points.map((point) => ({ ...point, x: point.x + dx, y: point.y + dy }));
    created.push({
      ...stroke,
      id: uuidv7(),
      points,
      bbox: bboxOf(points, stroke.width),
      created: now,
      author,
    });
  }
  return { deleted: strokes.map((stroke) => stroke.id), created };
}

export function unionBbox(strokes: readonly Stroke[]): [number, number, number, number] {
  let minX = Number.POSITIVE_INFINITY;
  let minY = Number.POSITIVE_INFINITY;
  let maxX = Number.NEGATIVE_INFINITY;
  let maxY = Number.NEGATIVE_INFINITY;
  for (const stroke of strokes) {
    minX = Math.min(minX, stroke.bbox[0]);
    minY = Math.min(minY, stroke.bbox[1]);
    maxX = Math.max(maxX, stroke.bbox[2]);
    maxY = Math.max(maxY, stroke.bbox[3]);
  }
  if (!Number.isFinite(minX)) return [0, 0, 0, 0];
  return [minX, minY, maxX, maxY];
}

export interface ObsidianLinkInput {
  serverUrl: string;
  docId: string;
  page: number;
  rect: readonly [number, number, number, number];
  strokes?: readonly string[];
}

/** Markdown image link + `inklayer://` deep link, ready to paste in Obsidian. */
export function buildObsidianLink(input: ObsidianLinkInput): string {
  const x = input.rect[0].toFixed(2);
  const y = input.rect[1].toFixed(2);
  const w = input.rect[2].toFixed(2);
  const h = input.rect[3].toFixed(2);
  const rect = `${x},${y},${w},${h}`;
  const base = input.serverUrl.replace(/\/+$/, "");
  const image = `${base}/api/v1/docs/${input.docId}/crop?page=${input.page}&rect=${rect}`;
  const strokes = input.strokes?.length ? `&strokes=${input.strokes.join(",")}` : "";
  const deepLink = `vesselpdf://open?doc=${input.docId}&page=${input.page}&rect=${rect}${strokes}`;
  return `[![手写批注 P.${input.page}](${image})](${deepLink})`;
}

export function treeBounds(tree: QuadTree<Stroke>): Bounds {
  return tree.query({ minX: -1e9, minY: -1e9, maxX: 1e9, maxY: 1e9 }).length > 0
    ? { minX: -1e9, minY: -1e9, maxX: 1e9, maxY: 1e9 }
    : { minX: 0, minY: 0, maxX: 0, maxY: 0 };
}
