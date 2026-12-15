#!/usr/bin/env node
/**
 * One-command engineering gate.
 *
 *   npm run verify
 *   VERIFY_FAST=1 npm run verify   # Dart only, skip Rust/tests
 */
import { existsSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const root = resolve(fileURLToPath(new URL("..", import.meta.url)));
const isWindows = process.platform === "win32";
const flutterRoot = process.env.FLUTTER_ROOT || "D:/flutter";
const localFlutter = isWindows
  ? join(flutterRoot, "bin", "flutter.bat")
  : join(flutterRoot, "bin", "flutter");
const localDart = isWindows
  ? join(flutterRoot, "bin", "dart.bat")
  : join(flutterRoot, "bin", "dart");
const flutter =
  process.env.FLUTTER_BIN || (existsSync(localFlutter) ? localFlutter : "flutter");
const dart =
  process.env.DART_BIN || (existsSync(localDart) ? localDart : "dart");
const client = join(root, "client_flutter");
const fast = process.env.VERIFY_FAST === "1" || process.argv.includes("--fast");

function run(label, command, args, cwd = root) {
  console.log(`\n=== ${label} ===`);
  const result = spawnSync(command, args, {
    cwd,
    stdio: "inherit",
    shell: isWindows && /\.(bat|cmd)$/i.test(command),
  });
  if (result.status !== 0) {
    console.error(`\n[verify] FAILED: ${label}`);
    process.exit(result.status ?? 1);
  }
}

if (!existsSync(flutter) && !process.env.FLUTTER_BIN) {
  console.error(`[verify] Flutter not found at ${flutter}`);
  process.exit(1);
}

run("versions", process.execPath, [join(root, "scripts", "check-version.mjs")]);
run(
  "dart format",
  dart,
  [
    "format",
    "--output=none",
    "--set-exit-if-changed",
    "lib",
    "test",
    "integration_test",
    "tool",
  ],
  client,
);

if (!fast) {
  run("cargo fmt", "cargo", ["fmt", "--all", "--", "--check"]);
  run("cargo test", "cargo", ["test", "--workspace"]);
  run("contracts", process.execPath, [join(root, "scripts", "contracts-check.mjs")]);
}

run(
  "obsidian interaction tests",
  process.execPath,
  [join(root, "obsidian-plugin", "test", "interaction.test.cjs")],
);

run("flutter analyze", flutter, ["analyze"], client);
run("flutter test", flutter, ["test"], client);
console.log("\n[verify] OK");
