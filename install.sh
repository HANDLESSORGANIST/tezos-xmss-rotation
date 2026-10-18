#!/bin/bash
# install.sh - install xmss_rotate.sh + a 10-minute systemd timer. Run as root.
# Before running: create /etc/default/xmss-rotate (see xmss-rotate.example) and $KEYS_FILE.
# Needs: jq, curl, flock, systemd.
set -e
. /etc/default/xmss-rotate
BAKER_UNIT=${BAKER_UNIT:-pqnet-baker}
KEYS_FILE=${KEYS_FILE:-/opt/pqnet/baker_keys}
[ -f "$KEYS_FILE" ] || { echo "create $KEYS_FILE first, e.g.: BAKER_KEYS=\"mykey consensus-1\""; exit 1; }

# script lives root-owned, outside the directory the baker user can write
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
/usr/local/sbin/xmss_rotate.sh dry-run
echo
echo "Looks right? The baker must read its keys from $KEYS_FILE (see README, step 2). Then:"
echo "  systemctl enable --now xmss-rotate.timer"
