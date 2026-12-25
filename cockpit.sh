#!/usr/bin/env bash
# Cockpit web console (start/stop/restart services, their logs, updates, a terminal), reachable
# ONLY over Tailscale. Called by install.sh with the settings file; [cockpit] in config.toml.
#   - Cockpit listens on 127.0.0.1 only (a systemd drop-in replaces its default "port 9090 on
#     every address"), so the public internet can never reach it.
#   - `tailscale serve` publishes it on the tailnet with HTTPS at https://<this host>:<port>,
#     beside the existing routes (443, 8443), which are left untouched.
#   - Login is an Ubuntu user's password (PAM); Cockpit has no accounts of its own.
set -euo pipefail
CONF="$1"
setting() { python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb")).get("cockpit", {}).get(sys.argv[2], ""))' "$CONF" "$1"; }

if [ "$(setting enabled)" != "True" ]; then
    echo "cockpit: not enabled ([cockpit] enabled = true in $CONF to install it)"; exit 0
fi
LOCAL_PORT="$(setting local_port)"; HTTPS_PORT="$(setting tailnet_https_port)"
command -v tailscale >/dev/null || { echo "cockpit: Tailscale is not installed; skipped"; exit 0; }
HOST="$(tailscale status --json | python3 -c 'import json, sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
ORIGIN="https://$HOST:$HTTPS_PORT"

# Refuse, before changing anything, if the tailnet port already serves something else.
tailscale serve status --json 2>/dev/null | python3 -c '
import json, sys
host, port, ours = sys.argv[1], sys.argv[2], sys.argv[3]
config = json.loads(sys.stdin.read() or "{}")
route = (config.get("Web") or {}).get(f"{host}:{port}")
if route is None and str(port) in (config.get("TCP") or {}):
    sys.exit(f"cockpit: tailnet port {port} is already used by another Tailscale route; pick another tailnet_https_port")
if route is not None and route != {"Handlers": {"/": {"Proxy": ours}}}:
    sys.exit(f"cockpit: tailnet port {port} already serves {route}; pick another tailnet_https_port")
' "$HOST" "$HTTPS_PORT" "http://127.0.0.1:$LOCAL_PORT"

# Refuse if another program already listens on the local port (2026-12-25: Prometheus held 9090,
# Cockpit's default, and the socket failed after installing). Cockpit itself may hold it on a rerun.
holder="$(ss -ltnpH "sport = :$LOCAL_PORT" | grep -o 'users:(("[^"]*' | cut -d'"' -f2 | sort -u | grep -vx -e systemd -e cockpit-ws || true)"
if [ -n "$holder" ]; then
    echo "cockpit: port $LOCAL_PORT is already used by $holder; set another local_port in $CONF"; exit 1
fi

dpkg -s cockpit >/dev/null 2>&1 || apt-get install -y --no-install-recommends cockpit

# Listen on this machine only. "ListenStream=" first clears Cockpit's default (all addresses).
install -d -m 755 /etc/systemd/system/cockpit.socket.d
printf '# Written by vm-ops cockpit.sh: local only; Tailscale publishes it.\n[Socket]\nListenStream=\nListenStream=127.0.0.1:%s\n' \
    "$LOCAL_PORT" > /etc/systemd/system/cockpit.socket.d/vm-ops.conf

# Cockpit must accept the HTTPS address Tailscale serves it under (its only allowed origin).
# A cockpit.conf someone wrote by hand is left alone.
CONF_FILE=/etc/cockpit/cockpit.conf
if [ -f "$CONF_FILE" ] && ! head -1 "$CONF_FILE" | grep -q "vm-ops"; then
    echo "cockpit: WARNING $CONF_FILE was not written by vm-ops; left unchanged. It needs: Origins = $ORIGIN"
else
    install -d -m 755 /etc/cockpit
    printf '# Written by vm-ops cockpit.sh.\n[WebService]\nOrigins = %s\nProtocolHeader = X-Forwarded-Proto\nAllowUnencrypted = true\n' \
        "$ORIGIN" > "$CONF_FILE"
fi

systemctl daemon-reload
systemctl enable --quiet cockpit.socket
systemctl restart cockpit.socket
tailscale serve --bg --https="$HTTPS_PORT" "http://127.0.0.1:$LOCAL_PORT" >/dev/null

# Check: listening locally, NOT on any public address, and answering.
if ss -ltnH "sport = :$LOCAL_PORT" | awk '{print $4}' | grep -vq "^127.0.0.1:"; then
    echo "cockpit: ERROR port $LOCAL_PORT is listening beyond 127.0.0.1:"; ss -ltn "sport = :$LOCAL_PORT"; exit 1
fi
code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$LOCAL_PORT/" || true)"
echo "cockpit: local only on 127.0.0.1:$LOCAL_PORT (HTTP $code); on the tailnet at $ORIGIN"
