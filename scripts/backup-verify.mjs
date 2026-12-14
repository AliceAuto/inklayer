#!/usr/bin/env node
/** Verify a backup produced by scripts/backup.mjs against its manifest. */
import { createHash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";

const directory = resolve(process.argv[2] || "");
const manifestPath = join(directory, "manifest.json");
if (!directory || !existsSync(manifestPath)) {
  console.error("usage: node scripts/backup-verify.mjs <backup-dir>");
  process.exit(2);
}
const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
if (manifest.format !== "vessel-pdf-backup-v1" || !Array.isArray(manifest.files)) {
  console.error("unsupported backup manifest");
  process.exit(1);
}
let failed = 0;
for (const file of manifest.files) {
  const path = join(directory, file.path);
  if (!existsSync(path)) {
    console.error(`missing: ${file.path}`);
    failed += 1;
    continue;
  }
  const bytes = readFileSync(path);
  const digest = createHash("sha256").update(bytes).digest("hex");
  if (digest !== file.sha256 || bytes.length !== file.size) {
    console.error(`mismatch: ${file.path}`);
    failed += 1;
  }
}
if (failed > 0) {
  console.error(`[backup-verify] FAILED files=${failed}`);
  process.exit(1);
}
console.log(`[backup-verify] OK files=${manifest.files.length}`);
