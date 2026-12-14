#!/usr/bin/env node
/**
 * Create a short-lived HTTPS edit link:
 *   INKLAYER_TOKEN=... node scripts/create-edit-link.mjs \
 *     --doc <64hex> --page 3 --target android --intent edit
 *
 * The link can be pasted into notes/chat; the server verifies the signature
 * and wakes the target without putting the bearer token in the URL.
 */
const args = process.argv.slice(2);
function option(name, fallback = "") {
  const index = args.indexOf(`--${name}`);
  return index >= 0 ? args[index + 1] ?? fallback : fallback;
}
const server = (
  process.env.INKLAYER_SERVER || option("server", "http://127.0.0.1:7801")
).replace(/\/+$/, "");
const token = process.env.INKLAYER_TOKEN || option("token");
const doc = option("doc");
const page = Number.parseInt(option("page", "1"), 10);
const target = option("target", "all");
const intent = option("intent", "edit");
const ttl = Number.parseInt(option("ttl", "3600"), 10);

if (!token || !/^[0-9a-f]{64}$/i.test(doc) || !Number.isFinite(page) || page < 1) {
  console.error(
    "usage: INKLAYER_TOKEN=<token> node scripts/create-edit-link.mjs --doc <64hex> [--page 1] [--target all|pc|android|device-xxx] [--intent edit|view] [--ttl 3600]",
  );
  process.exit(2);
}

const response = await fetch(`${server}/api/v1/control/links`, {
  method: "POST",
  headers: {
    Authorization: `Bearer ${token}`,
    "Content-Type": "application/json",
  },
  body: JSON.stringify({
    doc_id: doc,
    page,
    target,
    intent,
    ttl_seconds: ttl,
    base_url: server,
  }),
});
const text = await response.text();
if (!response.ok) {
  console.error(`create link failed (${response.status}): ${text}`);
  process.exit(1);
}
const body = JSON.parse(text);
if (body.vesselpdf_url) console.log(body.vesselpdf_url);
console.log(`${server}${body.path}`);
console.error(`expires_at=${body.expires_at}`);
