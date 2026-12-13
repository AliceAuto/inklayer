#!/usr/bin/env node
/**
 * Verify that every user-visible version string and release manifest agrees
 * with pubspec.yaml. Run as part of `npm run verify`.
 */
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(fileURLToPath(new URL("..", import.meta.url)));
const pubspec = readFileSync(
  join(root, "client_flutter", "pubspec.yaml"),
  "utf8",
);
const versionMatch = pubspec.match(/^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$/m);
if (!versionMatch) {
  fail("client_flutter/pubspec.yaml has no version: x.y.z+build");
}
const [, version, build] = versionMatch;

const updates = readFileSync(
  join(root, "client_flutter", "lib", "src", "platform", "updates.dart"),
  "utf8",
);
const appVersion = updates.match(/defaultValue:\s*'([^']+)'/)?.[1];

const readme = readFileSync(join(root, "README.md"), "utf8");
const readmeVersion = readme.match(/MVP (\d+\.\d+\.\d+)/)?.[1];

const manifestPath = join(root, "releases", "latest-flutter.json");
let manifest;
if (existsSync(manifestPath)) {
  manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
}

const problems = [];
if (appVersion !== version) {
  problems.push(`updates.dart appVersion=${appVersion} != pubspec ${version}`);
}
if (readmeVersion !== version) {
  problems.push(`README MVP=${readmeVersion} != pubspec ${version}`);
}
if (manifest && manifest.version !== version) {
  problems.push(`latest-flutter.json=${manifest.version} != pubspec ${version}`);
}
if (manifest?.files?.some((file) => file.kind === "portable")) {
  problems.push("latest-flutter.json still advertises a portable zip");
}
if (!/^\d+$/.test(build) || Number(build) < 1) {
  problems.push(`invalid Android build number ${build}`);
}

if (problems.length > 0) {
  fail(problems.join("\n"));
}
console.log(
  `[version-check] OK version=${version} build=${build} ` +
    `flutter=${appVersion} readme=${readmeVersion} ` +
    `channel=${manifest?.version ?? "none"}`,
);

function fail(message) {
  console.error(`[version-check] ${message}`);
  process.exit(1);
}
