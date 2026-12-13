# inklayer-server

Rust single-writer sync server for Vessel PDF.

Deployment, TLS and backup guidance: [../docs/self-hosting.md](../docs/self-hosting.md).
Full environment reference: [../docs/configuration.md](../docs/configuration.md).

## What it does

- Indexes PDFs under `INKLAYER_WATCH_ROOTS` and assigns a stable `doc_id`
  (`BLAKE3(head64K ‖ tail64K ‖ size)`, anchored in `/Info /InkLayerDocId`).
- Hosts one `yrs` CRDT replica per document and fans out binary frames over
  `/api/v1/docs/{doc_id}/ws`.
- Debounces strokes (3 s soft, 10 s hard) and appends native `/Polygon`
  annotations with `/AP` appearance streams; the original bytes are never
  rewritten.
- Detects external writes with `WatcherGuard` and re-bakes anything an external
  editor dropped.
- Serves 512 px WebP tiles and transparent PNG/WebP crops (requires pdfium).

## Run

```bash
export INKLAYER_TOKEN="$(openssl rand -hex 32)"
export INKLAYER_WATCH_ROOTS="$HOME/vault"
export INKLAYER_DATA_DIR="$HOME/.inklayer"
cargo run -p inklayer-server
```

Tiles/crops need a pdfium shared library; point `INKLAYER_PDFIUM_PATH` at the
directory containing `pdfium.dll` / `libpdfium.so`. Without it the server still
syncs and bakes, and render endpoints return `503`.

## Test

```bash
cargo test -p inklayer-server
```

The suite covers coordinate round-trips, frame codecs, CRDT convergence, PDF
incremental append, erase-by-`/NM`, external-overwrite self-healing and
watcher self-write suppression.

## Environment

| Variable | Default | Notes |
| --- | --- | --- |
| `INKLAYER_BIND` | `127.0.0.1:7801` | bind address |
| `INKLAYER_DATA_DIR` | `./data` | SQLite + snapshots |
| `INKLAYER_WATCH_ROOTS` | cwd | OS path list (`;` on Windows, `:` on Unix); auto-scan + watcher only |
| `INKLAYER_RESTRICT_TO_WATCH_ROOTS` | false | refuse `by-path` for PDFs outside `watch_roots` |
| `INKLAYER_TOKEN` | `dev-token-change-me` | **always set in production** |
| `INKLAYER_RENDER_CACHE_MB` | `256` | render cache, clamped to 16–2048 MiB |
| `INKLAYER_RELEASES_DIR` | none | client update manifests and installers |
| `INKLAYER_TEXT_FONT` | auto-detect | TTF/OTF/TTC used for `/FreeText` baking |
| `INKLAYER_TEXT_FONT_INDEX` | `0` | TTC face index |
| `INKLAYER_ALLOWED_ORIGINS` | empty | comma-separated CORS origins |
| `INKLAYER_MAX_FILE_BYTES` | 2 GiB | larger PDFs are skipped |
| `INKLAYER_MAX_ACTIVE_DOCS` | 256 | in-memory doc cap |
| `INKLAYER_RENDER_THREADS` | 2–4 | pdfium workers |
| `INKLAYER_PDFIUM_PATH` | cwd | pdfium library directory |
| `INKLAYER_ALLOW_SIGNED_PDF` | false | incremental writes invalidate signatures |
| `INKLAYER_LOG_PATHS` | false | log full paths instead of basenames |
