#!/usr/bin/env node
/**
 * Send an exact-page open request to one Vessel PDF client.
 *
 * Obsidian can call this from the Shell commands / Templater plugin:
 *
 *   node scripts/open-remote.mjs --link "notes/paper.pdf#page=3" --target android
 *   node scripts/open-remote.mjs --doc <64-hex-doc-id> --page 3 --target pc
 *
 * Environment:
 *   INKLAYER_SERVER  default http://127.0.0.1:7801
 *   INKLAYER_TOKEN   required (the same token the client uses)
 */

const args = process.argv.slice(2);
function option(name, fallback = "") {
  const index = args.indexOf(`--${name}`);
  return index >= 0 ? (args[index + 1] ?? fallback) : fallback;
}

const server = (
  process.env.INKLAYER_SERVER || option("server", "http://127.0.0.1:7801")
).replace(/\/+$/, "");
const token = process.env.INKLAYER_TOKEN || option("token");
const target = option("target", "all");
const source = option("source", "obsidian");
const link = option("link");
let doc = option("doc");
let path = option("path");
let page = Number.parseInt(option("page", ""), 10);

// Accept Obsidian's PDF link syntax: [[paper.pdf#page=3]] or paper.pdf#page=3.
if (link) {
  const cleaned = link.replace(/^\[\[|\]\]$/g, "");
  const [linkPath, fragment = ""] = cleaned.split("#");
  if (!path) path = linkPath;
  const match = fragment.match(/(?:^|&)page=(\d+)/);
  if (!Number.isFinite(page) && match) page = Number.parseInt(match[1], 10);
}

async function getJson(url) {
  const response = await fetch(url, {
    headers: { Authorization: `Bearer ${token}` },
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`${response.status}: ${text}`);
  return JSON.parse(text);
}

if (!doc && path) {
  const resolved = await getJson(
    `${server}/api/v1/docs/by-path?path=${encodeURIComponent(path)}`,
  );
  doc = resolved.doc_id;
}

if (!token || !doc || !Number.isFinite(page) || page < 1) {
  console.error(
    "usage: INKLAYER_TOKEN=<token> node scripts/open-remote.mjs (--doc <id> --page <n> | --link <file.pdf#page=n>) [--target pc|android|all|device-xxxx]",
  );
  process.exit(2);
}

const response = await fetch(`${server}/api/v1/control/open`, {
  method: "POST",
  headers: {
    Authorization: `Bearer ${token}`,
    "Content-Type": "application/json",
  },
  body: JSON.stringify({ doc_id: doc, page, target, source }),
});
const body = await response.text();
if (!response.ok) {
  console.error(`open failed (${response.status}): ${body}`);
  process.exit(1);
}
console.log(body);
