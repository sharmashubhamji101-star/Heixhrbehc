#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# build.sh — compiles the Shopify checker into a stripped, static Linux binary
# tuned for the 24GB Namecheap Supernova VPS.
#
# Run on the VPS as root:
#   cd /root/api
#   bash build.sh
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Install Go 1.24 if missing ───────────────────────────────────────────────
if ! command -v go >/dev/null 2>&1; then
    echo "[build] Go not found — installing Go 1.24.4..."
    cd /tmp
    curl -sSL https://go.dev/dl/go1.24.4.linux-amd64.tar.gz -o go.tar.gz
    tar -C /usr/local -xzf go.tar.gz
    rm go.tar.gz
    export PATH=$PATH:/usr/local/go/bin
    echo 'export PATH=$PATH:/usr/local/go/bin' >> /root/.bashrc
fi

cd /root/api

echo "[build] Go version: $(go version)"
echo "[build] downloading dependencies..."
go mod download

echo "[build] compiling..."
# -trimpath      → reproducible binary, strips local paths
# -s -w          → strip debug symbols (smaller binary, ~30% smaller)
# CGO_ENABLED=0  → fully static, no glibc dependency, runs on any Linux
# GOGC=off       → don't waste CPU on GC during build
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -ldflags="-s -w" -trimpath -o checker .

echo "[build] binary size: $(du -h checker | cut -f1)"
echo "[build] done. Start with:  systemctl start shopify-api"
