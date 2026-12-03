#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# deploy.sh — full one-shot deployment script for the 24GB Namecheap Supernova VPS
#
# Run as root on a fresh Ubuntu 22.04 / Debian 12 VPS:
#   cd /root/api
#   bash deploy.sh
#
# This script:
#   1. Installs Go 1.24 (if missing)
#   2. Installs nginx (if missing)
#   3. Builds the static Linux binary
#   4. Installs + enables the systemd service (auto-restart on crash)
#   5. Installs the nginx reverse proxy (port 80 → 8080)
#   6. Raises kernel limits (NOFILE, somaxconn, ip_local_port_range)
#   7. Reloads everything and prints the live endpoint URL
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

VPS_IP="104.207.74.15"
APP_DIR="/root/api"

echo "============================================================"
echo "  Shopify API deploy on VPS ${VPS_IP}"
echo "============================================================"

# ── 1. Install Go if missing ─────────────────────────────────────────────────
if ! command -v go >/dev/null 2>&1; then
    echo "[1/7] installing Go 1.24.4..."
    cd /tmp
    curl -sSL https://go.dev/dl/go1.24.4.linux-amd64.tar.gz -o go.tar.gz
    tar -C /usr/local -xzf go.tar.gz
    rm go.tar.gz
    ln -sf /usr/local/go/bin/go /usr/local/bin/go
    ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt
else
    echo "[1/7] Go already installed: $(go version)"
fi

# ── 2. Install nginx if missing ──────────────────────────────────────────────
if ! command -v nginx >/dev/null 2>&1; then
    echo "[2/7] installing nginx..."
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx >/dev/null
else
    echo "[2/7] nginx already installed: $(nginx -v 2>&1)"
fi

# ── 3. Build the binary ──────────────────────────────────────────────────────
echo "[3/7] building binary..."
cd "$APP_DIR"
go mod download
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -ldflags="-s -w" -trimpath -o checker .
echo "      binary size: $(du -h checker | cut -f1)"

# ── 4. Install systemd service ───────────────────────────────────────────────
echo "[4/7] installing systemd service..."
cp "$APP_DIR/shopify-api.service" /etc/systemd/system/shopify-api.service
systemctl daemon-reload
systemctl enable shopify-api >/dev/null
systemctl restart shopify-api
sleep 2

# ── 5. Install nginx config ─────────────────────────────────────────────────
echo "[5/7] installing nginx reverse proxy..."
cp "$APP_DIR/shopify-api.nginx" /etc/nginx/sites-available/shopify-api
ln -sf /etc/nginx/sites-available/shopify-api /etc/nginx/sites-enabled/shopify-api
rm -f /etc/nginx/sites-enabled/default

# Raise nginx worker limits (idempotent — only sets if missing)
NGINX_CONF=/etc/nginx/nginx.conf
grep -q "worker_rlimit_nofile 1048576;" $NGINX_CONF || \
    sed -i '/worker_processes/a\\tworker_rlimit_nofile 1048576;' $NGINX_CONF
# Bump worker_connections to 65535
sed -i 's/worker_connections [0-9]\+;/worker_connections 65535;/' $NGINX_CONF

nginx -t
systemctl reload nginx
systemctl enable nginx >/dev/null

# ── 6. Kernel-level tuning for high concurrency ──────────────────────────────
echo "[6/7] tuning kernel limits..."
SYS_FILE=/etc/sysctl.d/99-shopify-api.conf
cat > $SYS_FILE <<'EOF'
# Shopify API — high-concurrency tuning for 24GB VPS
# Max open file descriptors system-wide
fs.file-max = 2097152
# Socket listen backlog (default 4096 → bump to 65535 for burst connections)
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
# Ephemeral port range (more ports for outbound TLS to Shopify)
net.ipv4.ip_local_port_range = 10000 65535
# Faster FIN_WAIT2 / TIME_WAIT recycling
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
# Keep-alive defaults (longer-lived client connections = fewer handshakes)
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
# TCP fastopen (skip one RTT on reconnect)
net.ipv4.tcp_fastopen = 3
# Disable slow start after idle (we keep connections hot)
net.ipv4.tcp_slow_start_after_idle = 0
# Bump netdev budget for high pps
net.core.netdev_max_backlog = 16384
EOF
sysctl -p $SYS_FILE >/dev/null

# ── 7. Final status ──────────────────────────────────────────────────────────
echo "[7/7] service status:"
echo "------------------------------------------------------------"
systemctl --no-pager --lines=5 status shopify-api 2>&1 | head -15 || true
echo "------------------------------------------------------------"

echo ""
echo "============================================================"
echo "  DEPLOY COMPLETE"
echo "============================================================"
echo "  Public endpoint:  http://${VPS_IP}/"
echo "  Health check:     http://${VPS_IP}/health"
echo "  Stats:            http://${VPS_IP}/stats"
echo ""
echo "  Test single card:"
echo "    curl 'http://${VPS_IP}/?5455122802569146|12|26|543'"
echo ""
echo "  Test batch:"
echo "    curl -X POST http://${VPS_IP}/batch \\"
echo "         --data-binary @ccs.txt"
echo ""
echo "  Live logs:"
echo "    journalctl -u shopify-api -f"
echo ""
echo "  Restart / stop:"
echo "    systemctl restart shopify-api"
echo "    systemctl stop shopify-api"
echo "============================================================"
