#!/usr/bin/env node
/**
 * Validates contracts/protocol.json, the generated TypeScript projection, and
 * the invariants that ARCHITECTURE.md promises.
 *
 * Exit code 0 = contract is consistent; non-zero = drift (CI must block).
 *
 * Usage:
 *   node scripts/contracts-check.mjs
 */
import { readFileSync, existsSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { loadProtocol, renderProtocolModule } from "./gen-protocol.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, "..");
const GENERATED_PATH = resolve(ROOT, "packages/protocol/src/index.ts");
const ARCH_PATH = resolve(ROOT, "ARCHITECTURE.md");

/** @type {string[]} */
const failures = [];

/**
 * @param {boolean} cond
 * @param {string} message
 */
function assert(cond, message) {
  if (!cond) failures.push(message);
}

/**
 * @param {unknown} a
 * @param {unknown} b
 * @returns {boolean}
 */
function deepEqual(a, b) {
  return JSON.stringify(a) === JSON.stringify(b);
}

const protocol = loadProtocol();

// ---------------------------------------------------------------- meta
assert(protocol.meta?.wireProtocol === "inklayer.v1", 'meta.wireProtocol must be "inklayer.v1"');
assert(protocol.meta?.wireVersion === 1, "meta.wireVersion must be 1");
assert(protocol.meta?.crdtSchemaVersion === 1, "meta.crdtSchemaVersion must be 1");
assert(protocol.meta?.appearanceSchema === "inklayer_v1", 'meta.appearanceSchema must be "inklayer_v1"');

// ---------------------------------------------------------------- wire header
const wire = protocol.wire;
assert(wire?.headerSize === 16, "wire.headerSize must be 16");
assert(deepEqual(wire?.magic, [73, 75]), "wire.magic must be [0x49, 0x4B]");
assert(wire?.byteOrder === "big-endian", "wire.byteOrder must be big-endian");
assert(wire?.maxPayloadBytes === 8 * 1024 * 1024, "wire.maxPayloadBytes must be 8 MiB");
assert(wire?.subprotocol === "inklayer.v1", 'wire.subprotocol must be "inklayer.v1"');

let cursor = 0;
for (const [field, spec] of Object.entries(wire?.headerLayout ?? {})) {
  assert(spec.offset === cursor, `headerLayout.${field}.offset must be ${cursor} (contiguous)`);
  assert(Number.isInteger(spec.size) && spec.size > 0, `headerLayout.${field}.size must be a positive integer`);
  cursor += spec.size;
}
assert(cursor === wire?.headerSize, `headerLayout total size must equal headerSize (got ${cursor})`);

// ---------------------------------------------------------------- frame types
const frameTypes = Object.entries(wire?.frameTypes ?? {});
assert(frameTypes.length === 13, `expected 13 frame types, got ${frameTypes.length}`);
const frameValues = frameTypes.map(([, value]) => value);
assert(new Set(frameValues).size === frameValues.length, "frame type values must be unique");
assert(
  frameValues.every((value, index) => value === index + 1),
  "frame type values must be contiguous starting at 1"
);

// ---------------------------------------------------------------- flags / event kinds
const flagValues = Object.values(wire?.flags ?? {});
assert(flagValues.length === 4, `expected 4 flag bits, got ${flagValues.length}`);
assert(
  flagValues.every((value) => Number.isInteger(value) && value > 0 && (value & (value - 1)) === 0),
  "each flag must be a distinct power of two"
);
assert(new Set(flagValues).size === flagValues.length, "flag values must be unique");

const eventKinds = Object.values(wire?.docEventKinds ?? {});
assert(eventKinds.length === 10, `expected 10 doc event kinds, got ${eventKinds.length}`);
assert(new Set(eventKinds).size === eventKinds.length, "doc event kind values must be unique");

// ---------------------------------------------------------------- error codes
const errorCodes = Object.entries(wire?.errorCodes ?? {});
assert(errorCodes.length === 10, `expected 10 error codes, got ${errorCodes.length}`);
for (const [name, code] of errorCodes) {
  assert(Number.isInteger(code) && code > 0, `errorCodes.${name} must be a positive integer`);
}
const errorValues = errorCodes.map(([, code]) => code);
assert(new Set(errorValues).size === errorValues.length, "error code values must be unique");

// ---------------------------------------------------------------- crdt
const crdt = protocol.crdt;
assert(crdt?.schemaVersion === 1, "crdt.schemaVersion must be 1");
assert(deepEqual(crdt?.maps, { meta: "meta", pages: "pages", strokes: "strokes", texts: "texts", tombstones: "tombstones", presence: "presence" }), "crdt.maps must be stable");
assert(deepEqual(crdt?.tools, ["pen", "highlighter", "marker"]), "crdt.tools must be stable");
assert(deepEqual(crdt?.textFields, ["page", "x", "y", "width", "font", "color", "text", "created", "author", "rot"]), "crdt.textFields must be stable");
assert(crdt?.pointEncoding?.bytesPerPoint === 12, "crdt.pointEncoding.bytesPerPoint must be 12");
assert(crdt?.pointEncoding?.coordinateSpace === "canonical-pdf-user-space", "points must be canonical PDF user space");
assert(crdt?.strokeIdFormat === "uuidv7", "stroke ids must be uuidv7");

// ---------------------------------------------------------------- geometry
const geometry = protocol.geometry;
assert(deepEqual(geometry?.rotations, [0, 90, 180, 270]), "geometry.rotations must be [0,90,180,270]");
const matrixKeys = Object.keys(geometry?.matrices ?? {}).sort();
assert(deepEqual(matrixKeys, ["0", "180", "270", "90"]), "geometry.matrices must cover all four rotations");
for (const [rotation, matrix] of Object.entries(geometry?.matrices ?? {})) {
  assert(Array.isArray(matrix.abcd) && matrix.abcd.length === 4, `matrix ${rotation}.abcd must have 4 entries`);
  assert(Array.isArray(matrix.ef) && matrix.ef.length === 2, `matrix ${rotation}.ef must have 2 symbolic entries`);
  assert(
    matrix.ef.every((entry) => entry === 0 || entry === "0" || entry === "W" || entry === "H"),
    `matrix ${rotation}.ef entries must be 0/"0"/"W"/"H"`
  );
}
assert(geometry?.quantumPt === undefined, "quantum lives in crdt.pointEncoding, not geometry");
assert(geometry?.bboxPaddingPt === 1, "geometry.bboxPaddingPt must be 1");
assert(geometry?.inkGeom?.version === "INK_GEOM_V2", "ink geometry parameters must be versioned INK_GEOM_V2");
assert(geometry?.inkGeom?.simplifyTolerancePt === 0.15, "simplify tolerance must be 0.15 pt");
assert(geometry?.inkGeom?.maxVerticesPerAnnotation === 192, "annotation vertices cap must be 192");

// ---------------------------------------------------------------- bake
const bake = protocol.bake;
assert(bake?.softDebounceMs === 3000, "bake.softDebounceMs must be 3000");
assert(bake?.hardCapMs === 10000, "bake.hardCapMs must be 10000");
assert(bake.softDebounceMs < bake.hardCapMs, "soft debounce must be shorter than the hard cap");
assert(bake?.maxRetryBackoffMs === 5000, "bake.maxRetryBackoffMs must be 5000");
assert(bake?.compactionMinGrowthBytes < 16 * 1024 * 1024, "compaction floor must stay below 16 MiB");

// ---------------------------------------------------------------- tiles / crop
assert(protocol.tiles?.tilePx === 512, "tiles.tilePx must be 512");
assert(protocol.tiles?.zMin === 0 && protocol.tiles?.zMax === 10, "tile zoom range must be 0..=10");
assert(protocol.tiles?.scaleBase === 0.5, "tiles.scaleBase must be 0.5");
assert(protocol.crop?.defaultScale === 2 && protocol.crop?.maxScale === 6, "crop scale defaults are frozen");
assert(protocol.crop?.defaultPadRatio === 0.04, "crop.defaultPadRatio must be 0.04");
assert(protocol.crop?.maxPadPt === 24, "crop.maxPadPt must be 24");
assert(protocol.crop?.defaultBackground === "transparent", "crop background defaults to transparent");
assert(protocol.crop?.waitForBakeMs === 2000, "crop bake wait must be 2000 ms");

// ---------------------------------------------------------------- identity
const identity = protocol.identity;
assert(identity?.hash === "blake3", "identity.hash must be blake3");
assert(identity?.headBytes === 65536 && identity?.tailBytes === 65536, "identity window must be 64 KiB head/tail");
assert(identity?.docIdHexLength === 64, "doc id must be 32-byte hex");
assert(identity?.infoKey === "InkLayerDocId", "identity.infoKey must be InkLayerDocId");
assert(identity?.nmPrefix === "inklayer_v1_", 'identity.nmPrefix must be "inklayer_v1_"');

// ---------------------------------------------------------------- limits
for (const [name, value] of Object.entries(protocol.limits ?? {})) {
  assert(Number.isInteger(value) && value > 0, `limits.${name} must be a positive integer`);
}
assert(protocol.limits?.maxPointsPerStroke === 16384, "maxPointsPerStroke must be 16384");
assert(protocol.limits?.maxStrokesPerUpdate === 1024, "maxStrokesPerUpdate must be 1024");
assert(protocol.limits?.maxActiveDocs === 256, "maxActiveDocs must be 256");

// ---------------------------------------------------------------- deeplink
assert(protocol.deeplink?.scheme === "vesselpdf", 'deeplink.scheme must be "vesselpdf"');
assert(protocol.deeplink?.legacyScheme === "inklayer", 'deeplink.legacyScheme must be "inklayer"');
assert(protocol.deeplink?.host === "open", 'deeplink.host must be "open"');
assert(protocol.deeplink?.highlightMs === 1800, "deeplink.highlightMs must be 1800");
assert(protocol.deeplink?.paddingRatio === 0.15, "deeplink.paddingRatio must be 0.15");
assert(protocol.deeplink?.webRoute === "/open", 'deeplink.webRoute must be "/open"');

// ---------------------------------------------------------------- api
assert(protocol.api?.basePath === "/api/v1", 'api.basePath must be "/api/v1"');

// ---------------------------------------------------------------- generated TS
if (!existsSync(GENERATED_PATH)) {
  failures.push(`missing generated file: ${GENERATED_PATH} (run node scripts/gen-protocol.mjs)`);
} else {
  const expected = renderProtocolModule(protocol);
  const actual = readFileSync(GENERATED_PATH, "utf8");
  assert(
    actual === expected,
    "packages/protocol/src/index.ts is stale — run node scripts/gen-protocol.mjs"
  );
}

// ---------------------------------------------------------------- doc tokens
if (!existsSync(ARCH_PATH)) {
  failures.push(`missing ARCHITECTURE.md at ${ARCH_PATH}`);
} else {
  const arch = readFileSync(ARCH_PATH, "utf8");
  const required = [
    "inklayer_v1_",
    "/InkLayerDocId",
    "1.8 s",
    "15%",
    "16 字节",
    "8 MiB",
    "4401",
    "4409",
    "3 s",
    "10 s",
  ];
  for (const token of required) {
    assert(arch.includes(token), `ARCHITECTURE.md lost required token: "${token}"`);
  }
}

// ---------------------------------------------------------------- report
if (failures.length > 0) {
  console.error(`[contracts-check] FAILED (${failures.length} issue${failures.length === 1 ? "" : "s"}):`);
  for (const failure of failures) console.error(`  - ${failure}`);
  process.exit(1);
}

console.log("[contracts-check] OK");
console.log(
  `  frames=${frameTypes.length} errors=${errorCodes.length} events=${eventKinds.length} ` +
    `limits=${Object.keys(protocol.limits).length} generatedTS=in-sync archTokens=ok`
);
