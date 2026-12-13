#!/usr/bin/env node
/**
 * Generates packages/protocol/src/index.ts from contracts/protocol.json.
 *
 * Usage:
 *   node scripts/gen-protocol.mjs
 *
 * The output is deterministic: same JSON in, byte-identical TS out.
 * Never hand-edit the generated file; change the JSON and regenerate.
 */
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, "..");
const CONTRACT_PATH = resolve(ROOT, "contracts/protocol.json");
const OUTPUT_PATH = resolve(ROOT, "packages/protocol/src/index.ts");

/**
 * @param {unknown} protocol
 * @returns {string}
 */
export function renderProtocolModule(protocol) {
  const json = JSON.stringify(protocol, null, 2);

  const frameTypes = protocol.wire.frameTypes;
  const errorCodes = protocol.wire.errorCodes;

  const reverseLines = (record) =>
    Object.entries(record)
      .sort((a, b) => Number(a[1]) - Number(b[1]))
      .map(([name, value]) => `  ${String(value)}: "${name}",`)
      .join("\n");

  return `// AUTO-GENERATED FILE — DO NOT EDIT BY HAND.
// Source:    contracts/protocol.json
// Generator: scripts/gen-protocol.mjs
// Verify:    node scripts/contracts-check.mjs
//
// This module is the TypeScript projection of the Vessel PDF wire/CRDT contract.
// Import constants from here; never duplicate numeric literals in feature code.

export const PROTOCOL = ${json} as const;

export const META = PROTOCOL.meta;
export const WIRE = PROTOCOL.wire;
export const CRDT = PROTOCOL.crdt;
export const GEOMETRY = PROTOCOL.geometry;
export const BAKE = PROTOCOL.bake;
export const TILES = PROTOCOL.tiles;
export const CROP = PROTOCOL.crop;
export const IDENTITY = PROTOCOL.identity;
export const LIMITS = PROTOCOL.limits;
export const DEEPLINK = PROTOCOL.deeplink;
export const API = PROTOCOL.api;

export const FRAME_TYPES = PROTOCOL.wire.frameTypes;
export const FLAGS = PROTOCOL.wire.flags;
export const DOC_EVENT_KINDS = PROTOCOL.wire.docEventKinds;
export const ERROR_CODES = PROTOCOL.wire.errorCodes;
export const CLOSE_CODES = PROTOCOL.wire.closeCodes;
export const DEVICE_KINDS = PROTOCOL.wire.deviceKinds;
export const CAPABILITIES = PROTOCOL.wire.capabilities;
export const FRAME_HEADER = PROTOCOL.wire.headerLayout;
export const FRAME_HEADER_SIZE = PROTOCOL.wire.headerSize;
export const MAX_PAYLOAD_BYTES = PROTOCOL.wire.maxPayloadBytes;
export const MAGIC = PROTOCOL.wire.magic;
export const SUBPROTOCOL = PROTOCOL.wire.subprotocol;

export const FRAME_TYPE_NAMES = {
${reverseLines(frameTypes)}
} as const;

export const ERROR_CODE_NAMES = {
${reverseLines(errorCodes)}
} as const;

export type FrameTypeName = keyof typeof FRAME_TYPES;
export type FrameTypeValue = (typeof FRAME_TYPES)[FrameTypeName];
export type ErrorCodeName = keyof typeof ERROR_CODES;
export type ErrorCodeValue = (typeof ERROR_CODES)[ErrorCodeName];
export type DocEventKindName = keyof typeof DOC_EVENT_KINDS;
export type DocEventKindValue = (typeof DOC_EVENT_KINDS)[DocEventKindName];
export type StrokeTool = (typeof CRDT.tools)[number];
export type Rotation = (typeof GEOMETRY.rotations)[number];
export type DeviceKindName = keyof typeof DEVICE_KINDS;
export type CapabilityName = keyof typeof CAPABILITIES;
`;
}

/**
 * @param {string} path
 * @returns {unknown}
 */
export function loadProtocol(path = CONTRACT_PATH) {
  return JSON.parse(readFileSync(path, "utf8"));
}

const isMain =
  process.argv[1] !== undefined &&
  resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMain) {
  const protocol = loadProtocol();
  const output = renderProtocolModule(protocol);
  mkdirSync(dirname(OUTPUT_PATH), { recursive: true });
  writeFileSync(OUTPUT_PATH, output, "utf8");
  console.log(`[gen-protocol] wrote ${OUTPUT_PATH} (${Buffer.byteLength(output)} bytes)`);
}
