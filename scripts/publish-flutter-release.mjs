#!/usr/bin/env node
/**
 * Publish a Flutter client release to `latest-flutter.json`.
 *
 *   node scripts/publish-flutter-release.mjs 0.3.0 --notes "PDF tile fix"
 */

import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(fileURLToPath(new URL("..", import.meta.url)));
const artifacts = join(root, "artifacts");
const releases = join(root, "releases");
const version = process.argv[2];
if (!version || !/^\d+\.\d+\.\d+(?:[-+].+)?$/.test(version)) {
  console.error("usage: node scripts/publish-flutter-release.mjs <semver> [--notes <text>]");
  process.exit(1);
}
const notesIndex = process.argv.indexOf("--notes");
const notes = notesIndex >= 0 ? process.argv[notesIndex + 1] ?? "" : "";

function newest(matches) {
  if (!existsSync(artifacts)) return null;
  return readdirSync(artifacts)
    .filter((name) => matches(name.toLowerCase()))
    .map((name) => ({ name, path: join(artifacts, name), mtime: statSync(join(artifacts, name)).mtimeMs }))
    .sort((a, b) => b.mtime - a.mtime)[0]?.path ?? null;
}

// Match the requested version exactly. Picking "the newest file that looks
// like an installer" silently published the previous version's installer under
// the new version's name.
const windowsName = `VesselPDF_${version}_x64-setup.exe`.toLowerCase();
const androidName = `vessel-pdf-${version}-arm64.apk`.toLowerCase();
const sources = [
  {
    platform: "windows-x64",
    kind: "installer",
    source: newest((name) => name === windowsName),
    name: `VesselPDF_${version}_x64-setup.exe`,
  },
  {
    platform: "android-arm64",
    kind: "apk",
    source: newest((name) => name === androidName),
    name: `vessel-pdf-${version}-arm64.apk`,
  },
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
  files.push({
    platform: entry.platform,
    kind: entry.kind,
    name: entry.name,
    size: bytes.length,
    sha256: createHash("sha256").update(bytes).digest("hex"),
  });
  console.log(entry.name, `${(bytes.length / 1024 / 1024).toFixed(1)} MB`, files.at(-1).sha256.slice(0, 12));
}

if (files.length === 0) {
  console.error("no Flutter artifacts found");
  process.exit(1);
}

const manifest = {
  client: "flutter",
  version,
  notes,
  published: new Date().toISOString(),
  files,
};
writeFileSync(join(releases, "latest-flutter.json"), `${JSON.stringify(manifest, null, 2)}\n`);
console.log(`wrote ${join(releases, "latest-flutter.json")}`);
