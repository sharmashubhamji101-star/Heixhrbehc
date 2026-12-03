#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# multi-instance.sh — run N parallel API instances on different ports, all
# behind nginx round-robin. Scales linearly with CPU cores on the 24GB VPS.
#
# Architecture:
#   nginx :80  ─┬─→ instance-1 :8081  (8000 workers, 4GB GOMEMLIMIT)
#                ├─→ instance-2 :8082  (8000 workers, 4GB GOMEMLIMIT)
#                ├─→ instance-3 :8083  (8000 workers, 4GB GOMEMLIMIT)
#                └─→ instance-4 :8084  (8000 workers, 4GB GOMEMLIMIT)
#
# Total: 32 000 concurrent workers, ~16GB Go heap budget, 8GB free for OS+nginx.
#
# Usage:
#   bash multi-instance.sh install   # create 4 systemd services + nginx config
#   bash multi-instance.sh start     # start all instances
#   bash multi-instance.sh stop      # stop all instances
#   bash multi-instance.sh status    # show all instance statuses
#   bash multi-instance.sh logs      # tail logs from all instances
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

INSTANCE_COUNT="${INSTANCE_COUNT:-4}"
BASE_PORT=8081
MEMORY_PER_INSTANCE="${MEMORY_PER_INSTANCE:-4GiB}"

cmd="${1:-status}"

gen_service() {
    local idx=$1 port=$2
    cat > /etc/systemd/system/shopify-api-${idx}.service <<EOF
[Unit]
Description=Shopify API instance ${idx} (port ${port})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/root/api
ExecStart=/root/api/checker
Environment=PORT=${port}
Environment=GOMEMLIMIT=${MEMORY_PER_INSTANCE}
Environment=GOGC=400
LimitNOFILE=1048576
LimitNPROC=65535
Restart=always
RestartSec=2
StartLimitIntervalSec=0
StartLimitBurst=0
TimeoutStopSec=95
StandardOutput=journal
StandardError=journal
SyslogIdentifier=shopify-api-${idx}

[Install]
WantedBy=multi-user.target
EOF
}

gen_nginx() {
    local upstream=""
    for i in $(seq 1 $INSTANCE_COUNT); do
        port=$((BASE_PORT + i - 1))
        upstream="${upstream}    server 127.0.0.1:${port};\n"
    done

    cat > /etc/nginx/sites-available/shopify-api <<EOF
upstream shopify_api_backend {
$(echo -e "$upstream")
    keepalive 1024;
    keepalive_requests 10000;
    keepalive_timeout 300s;
    least_conn;
}

server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name 104.207.74.15 _;

    client_max_body_size 128m;
    client_body_buffer_size 1m;
    client_body_timeout 120s;
    client_header_timeout 30s;
    send_timeout 120s;
    keepalive_timeout 65s;
    keepalive_requests 1000;

    access_log off;
    error_log  /var/log/nginx/shopify-api.error.log warn;

    proxy_http_version 1.1;
    proxy_set_header   Connection "";
    proxy_set_header   Host              \$host;
    proxy_set_header   X-Real-IP         \$remote_addr;
    proxy_set_header   X-Forwarded-For   \$proxy_add_x_forwarded_for;
    proxy_set_header   X-Forwarded-Proto \$scheme;

    proxy_connect_timeout   10s;
    proxy_send_timeout      900s;
    proxy_read_timeout      900s;
    proxy_buffering         off;
    proxy_request_buffering off;

    location = /health { proxy_pass http://shopify_api_backend; access_log off; }
    location = /stats  { proxy_pass http://shopify_api_backend; access_log off; }
    location = /batch  { proxy_pass http://shopify_api_backend; chunked_transfer_encoding on; }
    location /         { proxy_pass http://shopify_api_backend; }
}
EOF
}

case "$cmd" in
    install)
        # Remove single-instance service if present
        systemctl stop shopify-api 2>/dev/null || true
        systemctl disable shopify-api 2>/dev/null || true
        rm -f /etc/systemd/system/shopify-api.service

        for i in $(seq 1 $INSTANCE_COUNT); do
            port=$((BASE_PORT + i - 1))
            echo "[install] instance $i on port $port ($MEMORY_PER_INSTANCE each)"
            gen_service $i $port
        done
        gen_nginx
        ln -sf /etc/nginx/sites-available/shopify-api /etc/nginx/sites-enabled/shopify-api
        rm -f /etc/nginx/sites-enabled/default
        nginx -t
        systemctl daemon-reload
        systemctl enable shopify-api-{1..$INSTANCE_COUNT} >/dev/null 2>&1 || true
        systemctl reload nginx
        echo "[install] done. Run: bash multi-instance.sh start"
        ;;

    start)
        for i in $(seq 1 $INSTANCE_COUNT); do systemctl start shopify-api-$i; done
        sleep 2
        bash "$0" status
        ;;

    stop)
        for i in $(seq 1 $INSTANCE_COUNT); do systemctl stop shopify-api-$i; done
        echo "[stop] all instances stopped"
        ;;

    restart)
        for i in $(seq 1 $INSTANCE_COUNT); do systemctl restart shopify-api-$i; done
        sleep 2
        bash "$0" status
        ;;

    status)
        for i in $(seq 1 $INSTANCE_COUNT); do
            port=$((BASE_PORT + i - 1))
            s=$(systemctl is-active shopify-api-$i 2>/dev/null || echo "unknown")
            echo "  instance-$i  port $port  →  $s"
        done
        ;;

    logs)
        # Tail all instance logs interleaved
        journalctl -t shopify-api-{1..$INSTANCE_COUNT} -f
        ;;

    *)
        echo "Usage: $0 {install|start|stop|restart|status|logs}"
        echo "       INSTANCE_COUNT=8 bash $0 install   # scale to 8 instances"
        exit 1
        ;;
esac
