# syntax=docker/dockerfile:1

# ---------- build ----------
FROM rust:1.100-bookworm AS builder
WORKDIR /src

# Cache dependencies separately from source.
COPY Cargo.toml Cargo.lock ./
COPY server/Cargo.toml server/Cargo.toml
COPY inkcore/Cargo.toml inkcore/Cargo.toml
RUN mkdir -p server/src inkcore/src \
    && printf 'fn main() {}\n' > server/src/main.rs \
    && printf '' > server/src/lib.rs \
    && printf '' > inkcore/src/lib.rs \
    && cargo fetch

COPY server server
COPY inkcore inkcore
RUN cargo build --release -p inklayer-server \
    && strip target/release/inklayer-server

# ---------- runtime ----------
FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl libstdc++6 fonts-noto-cjk \
    && rm -rf /var/lib/apt/lists/*

# Optional: copy a pdfium shared library into the image, e.g.
#   COPY --from=pdfium /lib/libpdfium.so /opt/pdfium/
# Tiles/crops return 503 until one is available. Writing and sync work without it.
RUN mkdir -p /opt/pdfium /data /vault

COPY --from=builder /src/target/release/inklayer-server /usr/local/bin/inklayer-server

RUN useradd --uid 10001 --create-home --shell /usr/sbin/nologin ink \
    && chown -R ink:ink /data /vault

USER ink
ENV INKLAYER_BIND=0.0.0.0:7801 \
    INKLAYER_DATA_DIR=/data \
    INKLAYER_WATCH_ROOTS=/vault \
    INKLAYER_PDFIUM_PATH=/opt/pdfium \
    RUST_LOG=info,inklayer_server=info

EXPOSE 7801

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD curl -fsS http://127.0.0.1:7801/api/v1/health || exit 1

ENTRYPOINT ["/usr/local/bin/inklayer-server"]
