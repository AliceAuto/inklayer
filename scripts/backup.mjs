#!/usr/bin/env node
/**
 * Copy the PDF vault and server data directory into a timestamped backup,
 * then write a SHA-256 manifest for restore verification.
 *
 *   node scripts/backup.mjs --vault ./vault --data ./data --out ./backups
 *
 * Stop the server (or flush all documents) before running so SQLite and the
 * incremental PDF xref are not captured mid-write.
 */
import { createHash } from "node:crypto";
import {
  cpSync,
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { join, relative, resolve, sep } from "node:path";

function option(name, fallback) {
  const index = process.argv.indexOf(`--${name}`);
  return index >= 0 ? process.argv[index + 1] ?? fallback : fallback;
}

const vault = resolve(option("vault", process.env.INKLAYER_VAULT || "./vault"));
const data = resolve(option("data", process.env.INKLAYER_DATA_DIR || "./data"));
const out = resolve(option("out", "./backups"));

for (const [label, path] of [["vault", vault], ["data", data]]) {
  if (!existsSync(path) || !statSync(path).isDirectory()) {
    console.error(`[backup] ${label} directory not found: ${path}`);
    process.exit(2);
  }
}

for (const [label, path] of [["vault", vault], ["data", data]]) {
  if (out === path || out.startsWith(path + sep)) {
    console.error(`[backup] --out must not be inside ${label}: ${out}`);
    process.exit(2);
  }
}

const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19);
mkdirSync(out, { recursive: true });
const target = join(out, `vessel-pdf-${stamp}`);
mkdirSync(target, { recursive: false });

const copied = [];
for (const [label, source] of [["vault", vault], ["data", data]]) {
  const destination = join(target, label);
  cpSync(source, destination, { recursive: true });
  copied.push({ label, source, destination });
}

function walk(directory) {
  const files = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const path = join(directory, entry.name);
    if (entry.isSymbolicLink()) continue;
    if (entry.isDirectory()) files.push(...walk(path));
    else if (entry.isFile()) files.push(path);
  }
  return files;
}

const files = [];
let total = 0;
for (const entry of copied) {
  for (const path of walk(entry.destination)) {
    const bytes = readFileSync(path);
    total += bytes.length;
    files.push({
      root: entry.label,
      path: relative(target, path).split(sep).join("/"),
      size: bytes.length,
      sha256: createHash("sha256").update(bytes).digest("hex"),
    });
  }
}

const manifest = {
  format: "vessel-pdf-backup-v1",
  createdAt: new Date().toISOString(),
  sources: { vault, data },
  files,
  totalBytes: total,
};
writeFileSync(
  join(target, "manifest.json"),
  `${JSON.stringify(manifest, null, 2)}\n`,
  "utf8",
);

console.log(`[backup] wrote ${target}`);
console.log(`[backup] files=${files.length} bytes=${total}`);
console.log("[backup] verify: node scripts/backup-verify.mjs <backup-dir>");
