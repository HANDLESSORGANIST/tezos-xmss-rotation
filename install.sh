#!/bin/bash
# install.sh - install xmss_rotate.sh + a 10-minute systemd timer. Run as root.
# Before running: create /etc/default/xmss-rotate (see xmss-rotate.example) and the keys file.
# Needs: bash, jq, curl, flock (util-linux), GNU grep + coreutils (timeout, stat, date), sudo,
# systemd (systemctl + journalctl); docker too in docker mode.
set -e
CONFIG=/etc/default/xmss-rotate
[ -f "$CONFIG" ] || { echo "missing $CONFIG - copy xmss-rotate.example there and set DELEGATE first"; exit 1; }
. "$CONFIG"
[ -n "${DELEGATE:-}" ] || { echo "DELEGATE is not set in $CONFIG"; exit 1; }
PQ=${PQ:-/opt/pqnet}
KEYS_FILE=${KEYS_FILE:-$PQ/baker_keys}
[ "$(stat -c %a "$CONFIG")" = 600 ] || echo "note: chmod 600 $CONFIG (it can hold your webhook URL)"
[ -f "$KEYS_FILE" ] || { echo "create $KEYS_FILE first (see README step 1), e.g.: BAKER_KEYS=\"mykey consensus-1\""; exit 1; }
for t in jq curl flock timeout stat awk systemctl journalctl sudo ${BAKER_CONTAINER:+docker}; do command -v "$t" >/dev/null || { echo "missing: $t"; exit 1; }; done

# the script lives root-owned, outside the directory the baker user can write
install -o root -g root -m 700 "$(dirname "$0")/xmss_rotate.sh" /usr/local/sbin/xmss_rotate.sh

cat > /etc/systemd/system/xmss-rotate.service <<'U'
[Unit]
Description=tz6 (XMSS) consensus-key auto-rotation
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/xmss_rotate.sh run
TimeoutStartSec=15min
U
cat > /etc/systemd/system/xmss-rotate.timer <<'U'
[Unit]
Description=Run XMSS key rotation check every 10 minutes
[Timer]
OnBootSec=5min
OnUnitActiveSec=10min
[Install]
WantedBy=timers.target
U
systemctl daemon-reload

echo "== status (read-only; it writes nothing but the state dir /var/lib/xmss-rotate)"
/usr/local/sbin/xmss_rotate.sh status || true
echo
echo "If the status above shows your active key, its slot count and 'action=IDLE' (or PREPARE"
echo "on a first install with no spare loaded), and the baker unit reads its keys from"
echo "$KEYS_FILE (README step 1), enable the timer:"
echo "  systemctl enable --now xmss-rotate.timer"
echo "The first run will generate a spare key and restart the baker once."
