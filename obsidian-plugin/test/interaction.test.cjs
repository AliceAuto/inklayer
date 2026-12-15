/*
 * Interaction tests for the Obsidian overlay's pointer → ink mapping.
 *
 * The plugin is a single CommonJS file that requires Obsidian's runtime.
 * Stubbing that module is enough to load the class: these tests only touch
 * pure helpers (coordinate mapping, pressure width, colors), never the
 * Obsidian UI.
 */
const assert = require("node:assert/strict");
const Module = require("node:module");
const test = require("node:test");

const originalLoad = Module._load;
Module._load = function load(request, parent, isMain) {
  if (request === "obsidian") {
    return new Proxy(
      {},
      { get: () => class Stub {} },
    );
  }
  return originalLoad.call(this, request, parent, isMain);
};

let VesselPdfSyncPlugin;
try {
  VesselPdfSyncPlugin = require("../main.js");
} finally {
  Module._load = originalLoad;
}

function makePlugin(page = { width: 200, height: 100, rotation: 0 }) {
  const instance = Object.create(VesselPdfSyncPlugin.prototype);
  instance.inkState = {
    pages: new Map([[1, page]]),
    tool: "pen",
  };
  instance.settings = { inkColor: "#112233", inkWidth: 10 };
  return instance;
}

function overlay(rect = { left: 0, top: 0, width: 400, height: 400 }) {
  return {
    pageNo: 1,
    canvas: { getBoundingClientRect: () => rect },
  };
}

test("pointer position maps to canonical PDF points (rotation 0)", () => {
  const plugin = makePlugin();
  const point = plugin.inkPointFromEvent(
    { clientX: 100, clientY: 100, pressure: 0.42 },
    overlay(),
  );
  assert.deepEqual(point, { x: 50, y: 75, pressure: 0.42, t: 0 });
});

test("pointer pressure falls back to the neutral width when absent", () => {
  const plugin = makePlugin();
  for (const pressure of [0, 1, Number.NaN]) {
    const point = plugin.inkPointFromEvent(
      { clientX: 100, clientY: 100, pressure },
      overlay(),
    );
    assert.equal(point.pressure, 0.5, `pressure ${pressure}`);
  }
});

test("rotated pages map the pointer into unrotated canonical space", () => {
  const rect = overlay();
  const at = (rotation, clientX, clientY) => {
    const plugin = makePlugin({ width: 200, height: 100, rotation });
    const point = plugin.inkPointFromEvent(
      { clientX, clientY, pressure: 0.5 },
      rect,
    );
    return [point.x, point.y];
  };

  // rotation 90 swaps the displayed axes: [w - dy, dx].
  assert.deepEqual(at(90, 100, 100), [50, 25]);
  // rotation 180: [w - dx, h - dy].
  assert.deepEqual(at(180, 100, 200), [150, 50]);
  // rotation 270: [dy, h - dx].
  assert.deepEqual(at(270, 100, 100), [150, 75]);
});

test("canonical → canvas is the inverse of the pointer mapping", () => {
  const plugin = makePlugin();
  const raw = plugin.inkPointToCanvas({ x: 50, y: 75 }, overlay());
  assert.deepEqual(raw, [100, 100]);
});

test("pressure scales the glyph width and never collapses to zero", () => {
  const plugin = makePlugin();
  const stroke = { width: 10 };
  const width = (pressure, base = stroke) =>
    plugin.inkWidthForPoint(base, { pressure });
  const near = (actual, expected) =>
    assert.ok(
      Math.abs(actual - expected) < 1e-9,
      `${actual} !== ${expected}`,
    );
  near(width(0), 2);
  near(width(0.5), 6);
  near(width(1), 10);
  near(width("bad"), 10);
  near(width(0, { width: 1 }), 0.5);
});

test("colors reach the overlay in CSS and integer form", () => {
  const plugin = makePlugin();
  assert.equal(plugin.inkCssColor("#112233", 0.5), "rgba(17, 34, 51, 0.5)");
  assert.equal(plugin.inkCssColor("123", 1), "rgba(17, 34, 51, 1)");
  assert.equal(plugin.inkRgbaInt("#112233"), 0x112233ff >>> 0);
});

test("single-user conflicts resolve by modification time", () => {
  const plugin = makePlugin();
  const resolve = (args) => plugin.resolveWriteLww(args);
  assert.equal(
    resolve({ localChanged: true, serverChanged: false, localMtime: 1 }),
    "push",
  );
  assert.equal(
    resolve({ localChanged: false, serverChanged: true }),
    "pull",
  );
  assert.equal(resolve({ localChanged: false, serverChanged: false }), "none");
  assert.equal(
    resolve({
      localChanged: true,
      serverChanged: true,
      localMtime: 5_000,
      serverUpdatedAt: 1_000,
    }),
    "push",
  );
  assert.equal(
    resolve({
      localChanged: true,
      serverChanged: true,
      localMtime: 1_000,
      serverUpdatedAt: 5_000,
    }),
    "pull",
  );
  // Within the clock-skew grace window the local copy still wins.
  assert.equal(
    resolve({
      localChanged: true,
      serverChanged: true,
      localMtime: 3_500,
      serverUpdatedAt: 5_000,
    }),
    "push",
  );
  assert.equal(
    resolve({
      localChanged: true,
      serverChanged: true,
      localMtime: 2_999,
      serverUpdatedAt: 5_000,
    }),
    "pull",
  );
  // Missing timestamps protect the server-baked revision.
  assert.equal(
    resolve({
      localChanged: true,
      serverChanged: true,
      localMtime: undefined,
      serverUpdatedAt: 5_000,
    }),
    "pull",
  );
});
