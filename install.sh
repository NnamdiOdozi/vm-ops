#!/usr/bin/env bash
# Install or update vm-ops on this VM. Idempotent: rerun after every `git pull`.
# The clone is made as your login user (root has no GitHub key); see README "Install".
#   cd /opt/vm-ops && git pull && sudo bash install.sh
set -euo pipefail

INSTALL_DIR="$(cd "$(dirname "$0")" && pwd)"
ETC_DIR=/etc/vm-ops
STATE_DIR=/var/lib/vm-ops
UNITS=(vm-disk-alert.service vm-disk-alert.timer vm-uv-prune.service vm-uv-prune.timer)

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo."; exit 1; }
python3 -c 'import tomllib' || { echo "Needs Python 3.11+ (tomllib)."; exit 1; }

install -d -m 755 "$ETC_DIR"
install -d -m 700 "$STATE_DIR"
# Copy settings on first install only, so edits made on this machine survive updates.
[ -f "$ETC_DIR/config.toml" ] || install -m 644 "$INSTALL_DIR/config.toml" "$ETC_DIR/config.toml"
# A setting added to the repo later is missing here until copied across: show the difference.
if ! diff -u "$ETC_DIR/config.toml" "$INSTALL_DIR/config.toml"; then
    echo "WARNING: $ETC_DIR/config.toml differs from the repo (above). Add any new settings to it,"
    echo "or, if you never edited it: sudo cp $INSTALL_DIR/config.toml $ETC_DIR/config.toml"
fi

# uv as root finds it (setup.sh's installer puts it on root's PATH); the prune runs as root.
UV_BIN="$(command -v uv || echo /usr/local/bin/uv)"
for unit in "${UNITS[@]}"; do
    sed -e "s|__INSTALL_DIR__|$INSTALL_DIR|g" -e "s|__UV_BIN__|$UV_BIN|g" \
        "$INSTALL_DIR/systemd/$unit" > "/etc/systemd/system/$unit"
done
systemctl daemon-reload

# Housekeeping ([housekeeping] in config.toml): a journald drop-in caps the system journal, snap
# keeps fewer old versions, and a monthly timer prunes root's uv cache. None of it sends email,
# so it is set up before the SMTP check below.
setting() { python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb")).get("housekeeping", {}).get(sys.argv[2], ""))' "$ETC_DIR/config.toml" "$1"; }
JOURNAL_MAX="$(setting journal_max_use)"
if [ -n "$JOURNAL_MAX" ]; then
    install -d -m 755 /etc/systemd/journald.conf.d
    printf '# Written by vm-ops install.sh from [housekeeping] journal_max_use.\n[Journal]\nSystemMaxUse=%s\n' \
        "$JOURNAL_MAX" > /etc/systemd/journald.conf.d/vm-ops.conf
    systemctl restart systemd-journald
    echo "journal: capped at $JOURNAL_MAX (now $(journalctl --disk-usage | grep -o '[0-9.]*[KMG]' | head -1))"
else
    echo "WARNING: no [housekeeping] journal_max_use in $ETC_DIR/config.toml (see the difference above)."
fi
SNAP_RETAIN="$(setting snap_retain)"
if [ -n "$SNAP_RETAIN" ] && command -v snap >/dev/null; then
    snap set system refresh.retain="$SNAP_RETAIN" && echo "snap: keeps $SNAP_RETAIN versions"
fi
if [ -x "$UV_BIN" ]; then
    systemctl enable --now vm-uv-prune.timer && echo "uv: monthly cache prune enabled ($UV_BIN)"
else
    echo "uv not found; monthly cache prune not enabled."
fi

# Machine-wide uv setting ([uv] in config.toml). Added only if /etc/uv/uv.toml has no
# exclude-newer line yet, so a value set by hand on this machine is never overwritten.
UV_CONF=/etc/uv/uv.toml
EXCLUDE_NEWER="$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb")).get("uv", {}).get("exclude_newer", ""))' "$ETC_DIR/config.toml")"
if [ -z "$EXCLUDE_NEWER" ]; then
    echo "WARNING: no [uv] exclude_newer in $ETC_DIR/config.toml (see the difference above); uv left unchanged."
elif grep -q '^[[:space:]]*exclude-newer' "$UV_CONF" 2>/dev/null; then
    echo "uv: $UV_CONF already has: $(grep '^[[:space:]]*exclude-newer' "$UV_CONF")"
else
    install -d -m 755 "$(dirname "$UV_CONF")"
    echo "exclude-newer = \"$EXCLUDE_NEWER\"  # added by vm-ops install.sh" >> "$UV_CONF"
    chmod 644 "$UV_CONF"
    echo "uv: added exclude-newer = \"$EXCLUDE_NEWER\" to $UV_CONF"
fi

# Cockpit, tailnet-only ([cockpit] in config.toml). Before the SMTP check: it sends no email.
bash "$INSTALL_DIR/cockpit.sh" "$ETC_DIR/config.toml"

if [ ! -f "$ETC_DIR/smtp.env" ]; then
    echo "Next: create $ETC_DIR/smtp.env with SMTP_USER and SMTP_PASSWORD (see README), then rerun."
    echo "The timer is NOT enabled yet, because without credentials every alert would fail."
    exit 0
fi
chmod 600 "$ETC_DIR/smtp.env"
systemctl enable --now vm-disk-alert.timer
echo "Installed. Check: systemctl list-timers vm-disk-alert.timer; journalctl -u vm-disk-alert -n 20"
