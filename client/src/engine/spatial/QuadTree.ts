/** Quadtree for stroke-level hit testing and range queries. */

export interface SpatialItem {
  id: string;
  bbox: readonly [number, number, number, number];
}

export interface Bounds {
  minX: number;
  minY: number;
  maxX: number;
  maxY: number;
}

interface Node<T> {
  bounds: Bounds;
  depth: number;
  items: T[];
  children: Node<T>[] | null;
}

const MAX_ITEMS = 8;
const MAX_DEPTH = 8;

function boundsOf(item: SpatialItem): Bounds {
  return { minX: item.bbox[0], minY: item.bbox[1], maxX: item.bbox[2], maxY: item.bbox[3] };
}

function intersects(a: Bounds, b: Bounds): boolean {
  return !(a.maxX < b.minX || a.minX > b.maxX || a.maxY < b.minY || a.minY > b.maxY);
}

function contains(outer: Bounds, inner: Bounds): boolean {
  return (
    inner.minX >= outer.minX &&
    inner.maxX <= outer.maxX &&
    inner.minY >= outer.minY &&
    inner.maxY <= outer.maxY
  );
}

export class QuadTree<T extends SpatialItem> {
  private root: Node<T>;

  private itemCount = 0;

  constructor(bounds: Bounds) {
    this.root = { bounds, depth: 0, items: [], children: null };
  }

  get size(): number {
    return this.itemCount;
  }

  clear(): void {
    this.root = { bounds: this.root.bounds, depth: 0, items: [], children: null };
    this.itemCount = 0;
  }

  insert(item: T): void {
    if (this.insertInto(this.root, item)) {
      this.itemCount += 1;
    }
  }

  query(bounds: Bounds): T[] {
    const out: T[] = [];
    this.collect(this.root, bounds, out);
    return out;
  }

  queryPoint(x: number, y: number, radius: number): T[] {
    return this.query({ minX: x - radius, minY: y - radius, maxX: x + radius, maxY: y + radius });
  }

  private insertInto(node: Node<T>, item: T): boolean {
    const itemBounds = boundsOf(item);
    if (!intersects(node.bounds, itemBounds)) {
      return false;
    }
    if (node.children === null) {
      node.items.push(item);
      if (node.items.length > MAX_ITEMS && node.depth < MAX_DEPTH) {
        this.subdivide(node);
      }
      return true;
    }
    for (const child of node.children) {
      if (contains(child.bounds, itemBounds)) {
        return this.insertInto(child, item);
      }
    }
    // Items straddling a cell boundary live in the parent to avoid duplication.
    node.items.push(item);
    return true;
  }

  private subdivide(node: Node<T>): void {
    const { minX, minY, maxX, maxY } = node.bounds;
    const midX = (minX + maxX) / 2;
    const midY = (minY + maxY) / 2;
    const depth = node.depth + 1;
    node.children = [
      { bounds: { minX, minY, maxX: midX, maxY: midY }, depth, items: [], children: null },
      { bounds: { minX: midX, minY, maxX, maxY: midY }, depth, items: [], children: null },
      { bounds: { minX, minY: midY, maxX: midX, maxY }, depth, items: [], children: null },
      { bounds: { minX: midX, minY: midY, maxX, maxY }, depth, items: [], children: null },
    ];
    const overflow = node.items;
    node.items = [];
    for (const item of overflow) {
      const itemBounds = boundsOf(item);
      const child = node.children.find((candidate) => contains(candidate.bounds, itemBounds));
      if (child) {
        this.insertInto(child, item);
      } else {
        node.items.push(item);
      }
    }
    if (node.items.length > MAX_ITEMS && node.depth < MAX_DEPTH) {
      // Re-subdivide only the parent bucket if it is still over capacity.
      // (Children have their own capacity checks on insert.)
    }
  }

  private collect(node: Node<T>, bounds: Bounds, out: T[]): void {
    if (!intersects(node.bounds, bounds)) {
      return;
    }
    for (const item of node.items) {
      if (intersects(boundsOf(item), bounds)) {
        out.push(item);
      }
    }
    if (node.children) {
      for (const child of node.children) {
        this.collect(child, bounds, out);
      }
    }
  }
}
