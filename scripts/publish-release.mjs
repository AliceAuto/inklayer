#!/usr/bin/env node
/**
 * Publish a self-hosted client release.
 *
 *   node scripts/publish-release.mjs 0.2.0 --notes "Fix zoom flashing"
 *
 * Copies the current artifacts into `releases/`, hashes them and writes
 * `releases/latest.json`. Point the server at that directory:
 *
 *   INKLAYER_RELEASES_DIR=./releases
 *
 * The server exposes `/api/v1/releases/latest` and authenticated downloads.
 */

import { createHash } from "node:crypto";
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(fileURLToPath(new URL("..", import.meta.url)));
const artifacts = join(root, "artifacts");
const releases = join(root, "releases");

const version = process.argv[2];
if (!version || !/^\d+\.\d+\.\d+(?:[-+].+)?$/.test(version)) {
  console.error("usage: node scripts/publish-release.mjs <semver> [--notes <text>]");
  process.exit(1);
}
const notesIndex = process.argv.indexOf("--notes");
const notes = notesIndex >= 0 ? process.argv[notesIndex + 1] ?? "" : "";

function newest(pattern) {
  if (!existsSync(artifacts)) return null;
  const matches = readdirSync(artifacts)
    .filter((name) => pattern.test(name))
    .map((name) => ({ name, path: join(artifacts, name), mtime: statSync(join(artifacts, name)).mtimeMs }))
    .sort((a, b) => b.mtime - a.mtime);
  return matches[0]?.path ?? null;
}

const sources = [
  {
    platform: "windows-x64",
    kind: "installer",
    source: newest(/^inklayer-desktop.*-x64-setup\.exe$/i),
    name: `InkLayer_${version}_x64-setup.exe`,
  },
  {
    platform: "windows-x64",
    kind: "portable",
    source: newest(/^inklayer-desktop-release\.exe$/i),
    name: `inklayer-desktop-${version}-x64.exe`,
  },
  {
    platform: "android-arm64",
    kind: "apk",
    source: newest(/^inklayer-android-release-arm64\.apk$/i),
    name: `inklayer-android-${version}-arm64.apk`,
  },
  ...(process.argv.includes("--debug")
    ? [{
        platform: "android-debug",
        kind: "apk",
        source: newest(/^inklayer-android-debug-universal\.apk$/i),
        name: `inklayer-android-${version}-debug-universal.apk`,
      }]
    : []),
];

mkdirSync(releases, { recursive: true });
const files = [];
for (const entry of sources) {
  if (!entry.source) {
    console.warn(`skip ${entry.platform}/${entry.kind}: source artifact missing`);
    continue;
  }
  const target = join(releases, entry.name);
  copyFileSync(entry.source, target);
  const bytes = readFileSync(target);
  const sha256 = createHash("sha256").update(bytes).digest("hex");
  files.push({
    platform: entry.platform,
    kind: entry.kind,
    name: basename(target),
    size: bytes.length,
    sha256,
  });
  console.log(`${entry.name}  ${(bytes.length / 1024 / 1024).toFixed(1)} MB  ${sha256.slice(0, 12)}…`);
}

if (files.length === 0) {
  console.error("no artifacts found; build the clients first");
  process.exit(1);
}

const manifest = {
  version,
  notes,
  published: new Date().toISOString(),
  files,
};
writeFileSync(join(releases, "latest.json"), JSON.stringify(manifest, null, 2) + "\n", "utf8");
console.log(`wrote ${join(releases, "latest.json")}`);
console.log("start the server with INKLAYER_RELEASES_DIR=" + releases);
