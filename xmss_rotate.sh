#!/bin/bash
# xmss_rotate.sh - automatic tz6 (XMSS) consensus-key rotation for a Tezos Quantumnet baker.
#
# XMSS keys are STATEFUL one-time-signature keys that die after ~131k signatures (~4 days on
# Quantumnet), and a new consensus key only activates (consensus_rights_delay + 1) cycles after it
# is set. So this keeps a SPARE key permanently loaded in the baker and hands over before exhaustion:
#
#   PREPARE  : no spare loaded (or a retired key still loaded) -> gen the next key in a staging
#              wallet while the baker keeps running, then stop the baker, merge it into the live
#              wallet, set the key list to "<manager> <active> <spare>", start the baker.
#              This is the ONLY restart, once per rotation.
#   REGISTER : active key has < ROTATE_MIN minutes of slots left -> set consensus key to the spare
#              (no restart: the baker already holds it). Registering is signed by the tz5 manager and
#              has burned no XMSS slot in every rotation so far (observed, not documented);
#              the script verifies that around the call.
#   WAIT     : a replacement is pending -> nothing to do; after it activates the old key is
#              "retired" and the next run PREPAREs (drops the old key, loads a fresh spare).
#
# Safety rules (XMSS: a rewound slot counter = signing the same slot twice):
#   - the live wallet is only written while the baker is STOPPED
#   - key aliases only count up (consensus-N) and old keys are never deleted or re-registered
#   - wallet copies taken for a failed-merge rollback are deleted before the baker restarts
#   - key operations are never retried automatically; any failure alerts and PAUSES the
#     script (it creates $PQ/rotate.disabled; rm it to resume after looking). While paused it
#     re-alerts every REMIND_HOURS with the active key's remaining slots.
#   - touch $PQ/rotate.disabled to pause by hand
#   - every run (even paused) compares each key's slot counter with the last run; a counter
#     that went DOWN (restored/copied wallet) STOPS the baker, pauses, and alerts
#   - registering the spare is checked the same way: the active counter must not go down and
#     the spare must still be at slot 0 afterwards (no octez-client call may rewind a key)
#   - every octez-client call has a timeout (CL_TIMEOUT); a hang fails and pauses
#
# Burn rate: ~2 slots per level at round 0, plus one more per extra round. During a network
# stall (rounds 30+) we measured ~14 slots/level. The script measures the real rate between
# runs and uses max(measured, BURN) for its estimates.
#
# Usage: xmss_rotate.sh [run|dry-run|status]   (root; the timer runs "run" every 10 min)
# Config: /etc/default/xmss-rotate (see xmss-rotate.example). DELEGATE is required.
# Written for the octez-pq build used on Quantumnet (wallet files are JSON, slot counters in
# <base-dir>/xmss_slots). Check that layout on your build before trusting the merge step.
# ASCII-only on purpose.
set -u

CONFIG=${XMSS_ROTATE_CONFIG:-/etc/default/xmss-rotate}
[ -f "$CONFIG" ] && . "$CONFIG"

DELEGATE=${DELEGATE:-}               # your tz5 manager / delegate address (required)
MANAGER=${MANAGER:-mykey}            # wallet alias of that manager key
PQ=${PQ:-/opt/pqnet}                 # install dir (binaries in $PQ/bin, wallet in $PQ/client)
CLIENT=${CLIENT:-$PQ/client}
BIN=${BIN:-$PQ/bin}
RPC=${RPC:-http://127.0.0.1:18732}
RUN_AS=${RUN_AS:-pqnet}              # user the baker runs as (owns the wallet)
BAKER_UNIT=${BAKER_UNIT:-pqnet-baker}
KEYS_FILE=${KEYS_FILE:-$PQ/baker_keys}   # EnvironmentFile of the baker unit: BAKER_KEYS="..."
WEBHOOK_URL=${WEBHOOK_URL:-}         # optional Discord webhook for alerts
HOSTLABEL=${HOSTLABEL:-$(hostname) quantumnet}
# Docker mode: set BAKER_CONTAINER and the baker runs as a container instead of a systemd unit.
# The container must read its key list from KEYS_FILE (see docs/DOCKER.md); octez-client then runs
# in a throwaway container of DOCKER_IMAGE with only the wallet dir it needs mounted.
BAKER_CONTAINER=${BAKER_CONTAINER:-}
DOCKER_IMAGE=${DOCKER_IMAGE:-}
DOCKER_NET=${DOCKER_NET:-}
CLIENT_RPC=${CLIENT_RPC:-$RPC}       # node RPC as seen from inside the client container
CLIENT_CPUS=${CLIENT_CPUS:-1}        # caps for that client container
CLIENT_MEM=${CLIENT_MEM:-1g}
SLOT_END=${SLOT_END:-131071}         # range for newly generated keys
ROTATE_MIN=${ROTATE_MIN:-1440}       # register the spare when the active key has less than this left (24h)
BURN=${BURN:-2.5}                    # slots/level floor for the ETA estimate (we measure ~2.2 at round 0)
START_WAIT=${START_WAIT:-180}        # seconds to wait for the restarted baker to inject (loading tz6 keys is slow)
CL_TIMEOUT=${CL_TIMEOUT:-300}        # seconds before an octez-client call is killed (fail + pause)
REMIND_HOURS=${REMIND_HOURS:-4}      # while paused, re-alert this often
CURL="curl -sf --max-time 20"        # every RPC call; a hung node must not hold the lock

[ -n "$DELEGATE" ] || { echo "[rotate] set DELEGATE in $CONFIG"; exit 1; }
if [ -n "$BAKER_CONTAINER" ]; then
  [ -n "$DOCKER_IMAGE" ] || { echo "[rotate] BAKER_CONTAINER is set: set DOCKER_IMAGE too"; exit 1; }
  BAKER_NAME="container $BAKER_CONTAINER"
else
  BAKER_NAME=$BAKER_UNIT
fi
ENDS=$PQ/xmss_ends
STAGE=$PQ/rotate-stage
DISABLE=$PQ/rotate.disabled
STATE_DIR=${XMSS_STATE_DIR:-/var/lib/xmss-rotate}   # env overrides are for testing only
REGISTERED=$STATE_DIR/registered   # every alias ever set as consensus key - never offered as a spare again
SLOTS=$STATE_DIR/slots             # "alias slot" per XMSS key at the last run (rewind check)
REMINDED=$STATE_DIR/paused_reminder   # mtime = last "still paused" alert
MAINT=${XMSS_MAINT:-/run/xmss-rotate.maint}       # a watcher can stay quiet while this is fresh
LOCK=${XMSS_LOCK:-/run/xmss-rotate.lock}
WALLET_FILES="secret_keys public_keys public_key_hashs xmss_slots"

MODE=${1:-run}
# status is read-only (it takes no lock, so it must not write state a timer run could be using)
[ "$MODE" = status ] || { mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"; }

log() { echo "[rotate] $*"; }
post() { # title color description -> 0 only when Discord accepted it (or there is no webhook)
  log "$1 - $3"
  [ "$MODE" = run ] || return 0
  [ -z "$WEBHOOK_URL" ] && return 0
  jq -n --arg t "$1" --argjson c "$2" --arg d "$3" --arg f "$HOSTLABEL" \
    '{embeds:[{title:$t,color:$c,description:$d[:4000],footer:{text:$f}}]}' |
    curl -sf --max-time 20 -o /dev/null -H "Content-Type: application/json" -d @- "$WEBHOOK_URL" ||
    { log "Discord post FAILED: $1"; return 1; }
}
fail() { # alert, PAUSE (so the timer does not retry a broken step every 10 min), exit
  [ "$MODE" = run ] && pause_flag
  # the reminder clock starts only if this alert got through; otherwise the next run re-alerts
  post "XMSS key rotation FAILED - PAUSED" 15158332 "$1
Rotation is paused until someone looks: fix the cause, then rm $DISABLE to resume. Reminders every ${REMIND_HOURS} h until then." &&
    [ "$MODE" = run ] && touch "$REMINDED"
  exit 1; }

cl() { # base_dir args... -> octez-client as $RUN_AS, network banner stripped, exit status kept
  local dir=$1; shift
  local out rc cname
  if [ -n "$BAKER_CONTAINER" ]; then
    # only the one wallet dir is mounted, and the container is capped so it cannot starve
    # the baker (or anything else on the host)
    cname=xmss-rotate-cl-$$-$RANDOM
    out=$(timeout "$CL_TIMEOUT" docker run --rm --name "$cname" ${DOCKER_NET:+--network "$DOCKER_NET"} \
          --cpus "$CLIENT_CPUS" --memory "$CLIENT_MEM" --pids-limit 256 \
          -v "$dir:/xmss-wallet" -w /xmss-wallet "$DOCKER_IMAGE" \
          octez-client --base-dir /xmss-wallet --endpoint "$CLIENT_RPC" "$@" 2>&1); rc=$?
    # killing the docker CLI does not stop the container: remove it so it cannot finish later
    [ $rc = 124 ] && docker rm -f "$cname" >/dev/null 2>&1
  else
    out=$(timeout "$CL_TIMEOUT" sudo -u "$RUN_AS" "$BIN/octez-client" --base-dir "$dir" --endpoint "$RPC" "$@" 2>&1); rc=$?
  fi
  [ $rc = 124 ] && out="$out
octez-client TIMED OUT after ${CL_TIMEOUT}s and was killed"
  printf '%s\n' "$out" | grep -v -e 'NOT the Tezos Mainnet' -e 'fundraiser keys' -e '^ *Warning: *$' -e '^ *$'
  return $rc
}

# --- baker control: systemd unit, or a docker container in docker mode ---
baker_up() {
  if [ -n "$BAKER_CONTAINER" ]; then [ "$(docker inspect -f '{{.State.Running}}' "$BAKER_CONTAINER" 2>/dev/null)" = true ]
  else systemctl is-active -q "$BAKER_UNIT"; fi
}
baker_stop() {
  if [ -n "$BAKER_CONTAINER" ]; then docker stop -t 30 "$BAKER_CONTAINER" >/dev/null
  else systemctl stop "$BAKER_UNIT"; fi
}
baker_start() {
  if [ -n "$BAKER_CONTAINER" ]; then docker start "$BAKER_CONTAINER" >/dev/null
  else systemctl start "$BAKER_UNIT"; fi
}
baker_log_since() { # epoch -> baker log lines since then
  if [ -n "$BAKER_CONTAINER" ]; then docker logs --since "$1" "$BAKER_CONTAINER" 2>&1
  else journalctl -u "$BAKER_UNIT" --since "@$1" -o cat --no-pager; fi
}

# --- wallet lookups (read-only) ---
pkh_of()   { jq -r --arg a "$1" '.[] | select(.name==$a) | .value' "${2:-$CLIENT}/public_key_hashs"; }
alias_of() { jq -r --arg p "$1" '.[] | select(.value==$p) | .name' "$CLIENT/public_key_hashs"; }
slot_of()  { # alias [dir]
  local dir=${2:-$CLIENT} uri
  uri=$(jq -r --arg a "$1" '.[] | select(.name==$a) | .value' "$dir/secret_keys")
  [ -n "$uri" ] && jq -r --arg u "$uri" '.[] | select(.uri==$u) | .slot' "$dir/xmss_slots"
}
end_known() { awk -v a="$1" '$1==a {f=1} END{exit !f}' "$ENDS" 2>/dev/null; }
end_of()   { local e; e=$(awk -v a="$1" '$1==a {print $2}' "$ENDS" 2>/dev/null); echo "${e:-131071}"; }
all_slots() { # "alias slot" for every key in the wallet that has an XMSS counter
  jq -rn --slurpfile s "$CLIENT/secret_keys" --slurpfile x "$CLIENT/xmss_slots" \
    '($x[0] | map({(.uri): .slot}) | add // {}) as $m | $s[0][] | select($m[.value] != null) | "\(.name) \($m[.value])"' 2>/dev/null
}
baker_keys() { grep -oP '^BAKER_KEYS="\K[^"]*' "$KEYS_FILE"; }
in_list()  { case " $2 " in *" $1 "*) return 0;; esac; return 1; }

# --- writing into $PQ as root ---
# $PQ belongs to the baker user, so root never writes through a path there that could be a
# symlink: every file is built under a fresh mktemp name in the same dir, flushed to disk,
# then renamed over the target (rename replaces a symlink instead of following it).
put_file() { # path content -> atomic, owned by RUN_AS, keeps the old mode (600 if new)
  local p=$1 m t
  m=$(stat -c %a "$p" 2>/dev/null); [ -L "$p" ] || [ -z "$m" ] && m=600
  t=$(mktemp "$p.XXXXXX") || return 1
  if printf '%s\n' "$2" > "$t" && chown "$RUN_AS:$RUN_AS" "$t" && chmod "$m" "$t" && sync "$t" &&
     mv -f "$t" "$p"; then sync "$(dirname "$p")"; return 0; fi
  rm -f "$t"; return 1
}
pause_flag() { [ -L "$DISABLE" ] && rm -f "$DISABLE"; touch "$DISABLE"; }

rewind() { # message -> a slot counter went backwards: stop signing NOW, pause, alert, exit
  local why=$1
  baker_stop; pause_flag
  [ -f "$SLOTS" ] && mv -f "$SLOTS" "$SLOTS.rewind-$(date -u +%Y%m%dT%H%M%SZ)"   # evidence; next comparison starts fresh
  post "XMSS SLOT COUNTER WENT BACKWARDS - BAKER STOPPED" 15158332 "$why
A lower counter means the key would sign slots it has already used (forgery risk). $BAKER_NAME is STOPPED and rotation is paused.
Do NOT start the baker until each listed key's counter in $CLIENT/xmss_slots is back at or above its old value (edit it while the baker is stopped), or that key is retired. Old values are in $SLOTS.rewind-*. Then rm $DISABLE and start the baker." &&
    touch "$REMINDED"
  exit 1
}
check_slots() { # run mode only: compare every XMSS counter with the previous run
  local now bad
  now=$(all_slots); [ -n "$now" ] || return 0
  if [ -f "$SLOTS" ]; then
    bad=$(awk 'NR==FNR {old[$1]=$2; next} ($1 in old) && $2+0 < old[$1]+0 {printf "%s: %s -> %s\n", $1, old[$1], $2}' "$SLOTS" - <<<"$now")
    [ -n "$bad" ] && rewind "Slot counter(s) LOWER than at the last run (10 min ago):
$bad"
  fi
  printf '%s\n' "$now" > "$SLOTS.tmp" && mv -f "$SLOTS.tmp" "$SLOTS"
}
paused_reminder() { # run mode, paused: re-alert every REMIND_HOURS with what is at stake
  local ck a s e d info=""
  [ -f "$REMINDED" ] && [ $(( $(date +%s) - $(stat -c %Y "$REMINDED") )) -lt $(( REMIND_HOURS * 3600 )) ] && return 0
  if ck=$($CURL "$RPC/chains/main/blocks/head/context/delegates/$DELEGATE/consensus_key"); then
    a=$(alias_of "$(jq -r .active.pkh <<<"$ck")"); s=$(slot_of "$a" 2>/dev/null)
    if [ -n "$a" ] && [ -n "$s" ]; then
      e=$(end_of "$a")
      d=$($CURL "$RPC/chains/main/blocks/head/context/constants" | jq -r '.minimal_block_delay|tonumber' 2>/dev/null); d=${d:-6}
      info="Active key **$a**: $(( e - s + 1 )) slots left, about $(awk -v r=$(( e - s + 1 )) -v b=$BURN -v d=$d 'BEGIN{printf "%.1f", r/b*d/3600}') h at ${BURN}/level. It will NOT be replaced while paused."
      [ -n "$(jq -r '.pendings[]?.pkh' <<<"$ck")" ] && info="$info A replacement is already pending on-chain."
    fi
  fi
  post "XMSS key rotation STILL PAUSED" 15158332 "Paused since $(date -u -d "@$(stat -c %Y "$DISABLE")" '+%Y-%m-%d %H:%M UTC'). ${info:-Could not read the active key from the node.}
Fix the cause, then rm $DISABLE to resume." && touch "$REMINDED"
}

# --- preconditions ---
if [ "$MODE" != status ]; then
  exec 9>"$LOCK"; flock -n 9 || { log "another run holds the lock"; exit 0; }
fi
[ "$MODE" = run ] && check_slots      # before anything else, even while paused
if [ -f "$DISABLE" ]; then
  if [ "$MODE" = run ]; then paused_reminder; log "disabled ($DISABLE)"; exit 0; fi
elif [ "$MODE" = run ]; then
  rm -f "$REMINDED"
fi
[ -d "$STATE_DIR/pre-merge" ] && fail "found $STATE_DIR/pre-merge: a previous PREPARE stopped the baker and did not finish (crash or power loss mid-merge). Compare the wallet files in $CLIENT ($WALLET_FILES) with that copy by hand. NEVER copy it back if the baker has run since (its slot counters are stale). When the wallet is right: rm -rf $STATE_DIR/pre-merge and start the baker."
[ "$($CURL $RPC/chains/main/is_bootstrapped | jq -r .sync_state)" = synced ] || { log "node not synced - skip"; exit 0; }
baker_up || { log "$BAKER_NAME not active - skip (watcher alerts on this)"; exit 0; }

# seed the registered list once: every consensus key in the wallet that has ever signed
# (slot > 0) counts as used; an unused key (slot 0) is kept as a candidate spare.
# Only a locked "run" writes the file; status / dry-run use the same list in memory.
if [ -f "$REGISTERED" ]; then
  REG=$(tr '\n' ' ' < "$REGISTERED")
else
  REG=""
  for k in $(jq -r '.[].name' "$CLIENT/public_key_hashs" | grep -v "^$MANAGER\$"); do
    sl=$(slot_of "$k"); [ -n "$sl" ] && [ "$sl" != 0 ] && REG="$REG$k "
  done
  if [ "$MODE" = run ]; then
    printf '%s' "$REG" | tr ' ' '\n' > "$REGISTERED"
    log "seeded $REGISTERED: $REG"
  fi
fi

# --- read chain + wallet ---
CK=$($CURL $RPC/chains/main/blocks/head/context/delegates/$DELEGATE/consensus_key) || { log "consensus_key RPC failed"; exit 0; }
CONST=$($CURL $RPC/chains/main/blocks/head/context/constants); [ -n "$CONST" ] || { log "constants RPC failed"; exit 0; }
HEAD=$($CURL $RPC/chains/main/blocks/head/header); [ -n "$HEAD" ] || { log "head RPC failed"; exit 0; }
HEAD_LEVEL=$(jq -r .level <<<"$HEAD")
ACTIVE_PKH=$(jq -r '.active.pkh' <<<"$CK")
ACTIVE=$(alias_of "$ACTIVE_PKH")
[ -n "$ACTIVE" ] || fail "active consensus key $ACTIVE_PKH is not in the wallet."
PENDING=""; for p in $(jq -r '.pendings[]?.pkh' <<<"$CK"); do PENDING="$PENDING $(alias_of "$p"):$p"; done
PENDING=${PENDING# }
BK=$(baker_keys)

SLOT=$(slot_of "$ACTIVE"); END=$(end_of "$ACTIVE")
END_NOTE=""; end_known "$ACTIVE" || END_NOTE=" (ASSUMED - $ACTIVE is not in $ENDS; add \"$ACTIVE <last slot>\" if it was generated with a different --xmss-slot-end)"
[ -n "$SLOT" ] || fail "no XMSS slot counter found for active key $ACTIVE."
REMAIN=$(( END - SLOT + 1 )); [ "$REMAIN" -lt 0 ] && REMAIN=0
DELAY=$(jq -r '.minimal_block_delay|tonumber' <<<"$CONST")
LEAD_MIN=$(jq -r '((.consensus_rights_delay + 1) * .blocks_per_cycle * (.minimal_block_delay|tonumber)) / 60 | floor' <<<"$CONST")
LEAD_LEVELS=$(jq -r '(.consensus_rights_delay + 1) * .blocks_per_cycle' <<<"$CONST")
# real burn since the last run (slots per level), never below BURN; high rounds cost extra slots
BURN_EFF=$BURN
L_ALIAS=""
if [ -f "$STATE_DIR/last" ]; then
  read -r L_ALIAS L_SLOT L_LEVEL < "$STATE_DIR/last"
  if [ "$L_ALIAS" = "$ACTIVE" ] && [ "$HEAD_LEVEL" -gt "$L_LEVEL" ] && [ "$SLOT" -ge "$L_SLOT" ]; then
    BURN_EFF=$(awk -v a=$BURN -v s=$(( SLOT - L_SLOT )) -v l=$(( HEAD_LEVEL - L_LEVEL )) 'BEGIN{m=s/l; printf "%.1f", (m>a)?m:a}')
  fi
fi
# handover check: the active key changed since the last run -> confirm the new key is signing.
# Until it has signed (slot > 0) the old alias stays in "last" so the next run checks again;
# still unsigned on the following run = one warning (the baker is probably not using it).
KEEP_LAST=0
if [ "$MODE" = run ] && [ -n "$L_ALIAS" ] && [ "$L_ALIAS" != "$ACTIVE" ]; then
  if [ "$SLOT" -gt 0 ]; then
    rm -f "$STATE_DIR/unsigned"
    post "XMSS key rotation complete: $ACTIVE is signing" 5763719 "**$ACTIVE** ($ACTIVE_PKH) took over from $L_ALIAS and is signing (slot $SLOT at level $HEAD_LEVEL). $L_ALIAS retired at slot $(slot_of "$L_ALIAS")."
  else
    KEEP_LAST=1
    if [ ! -f "$STATE_DIR/unsigned" ]; then
      echo pending > "$STATE_DIR/unsigned"
    elif [ "$(cat "$STATE_DIR/unsigned")" != warned ]; then
      echo warned > "$STATE_DIR/unsigned"
      post "XMSS key rotation: $ACTIVE active but NOT signing" 15105570 "**$ACTIVE** ($ACTIVE_PKH) replaced $L_ALIAS on-chain but its slot counter is still 0 after 10+ minutes. Check that $ACTIVE is in $KEYS_FILE and that $BAKER_NAME was restarted with it."
    fi
  fi
fi
[ "$MODE" = run ] && [ $KEEP_LAST = 0 ] && echo "$ACTIVE $SLOT $HEAD_LEVEL" > "$STATE_DIR/last"
ETA_MIN=$(awk -v r=$REMAIN -v b=$BURN_EFF -v d=$DELAY 'BEGIN{printf "%d", r/b*d/60}')
THRESH=$ROTATE_MIN; [ "$THRESH" -lt $(( LEAD_MIN * 4 )) ] && THRESH=$(( LEAD_MIN * 4 ))
# slot floor: always keep 4x the activation lead in SLOTS at the measured burn (wall-clock
# estimates lie when blocks are slow, but every level still costs signatures)
MIN_SLOTS=$(awk -v l=$LEAD_LEVELS -v b=$BURN_EFF 'BEGIN{printf "%d", l*4*b}')

# spare = a loaded key that is not active/manager, never registered, and unused (slot 0)
SPARE=""; STALE=""
for k in $BK; do
  [ "$k" = "$MANAGER" ] || [ "$k" = "$ACTIVE" ] && continue
  in_list "$k" "$(tr ':' ' ' <<<"$PENDING")" && continue
  if [ -z "$SPARE" ] && ! in_list "$k" "$REG" && [ "$(slot_of "$k")" = 0 ]; then SPARE=$k; else STALE="$STALE $k"; fi
done
STALE=${STALE# }

SUMMARY="Before this run - active **$ACTIVE**: slot $SLOT of $END$END_NOTE, $REMAIN left (~${ETA_MIN} min at ${BURN_EFF}/level; rotate below ${THRESH} min or ${MIN_SLOTS} slots; activation lead ${LEAD_MIN} min = ${LEAD_LEVELS} levels).
Spare: ${SPARE:-none}. Pending: ${PENDING:-none}. Retired still loaded: ${STALE:-none}. baker_keys: $BK"

# --- decide ---
if [ -n "$PENDING" ]; then
  ACTION=WAIT
  for pa in $PENDING; do
    a=${pa%%:*}
    in_list "$a" "$BK" || fail "pending consensus key ${pa} is NOT loaded in the baker - it will stop signing when that key activates. Add it to $KEYS_FILE and restart $BAKER_NAME.
$SUMMARY"
  done
elif [ -z "$SPARE" ] || [ -n "$STALE" ] || ! in_list "$ACTIVE" "$BK"; then
  ACTION=PREPARE
elif [ "$ETA_MIN" -lt "$THRESH" ] || [ "$REMAIN" -lt "$MIN_SLOTS" ]; then
  ACTION=REGISTER
else
  ACTION=IDLE
fi

if [ "$MODE" != run ]; then echo "action=$ACTION"; echo "$SUMMARY"; exit 0; fi
log "action=$ACTION | $(tr '\n' ' ' <<<"$SUMMARY")"

# --- act ---
wait_injecting() { # since_epoch -> 0 when the baker injects again within START_WAIT seconds
  local i age now_head ts
  for i in $(seq 1 $(( START_WAIT / 5 ))); do
    sleep 5
    baker_up || continue
    [ "$(baker_log_since "$1" | grep -c injected)" -gt 2 ] && return 0
  done
  # slow chain (blocks minutes apart): accept "unit up, no errors" so a stall is not reported as a broken baker.
  # The head is read again HERE: the $HEAD from the start of the run is always 3+ minutes old by now,
  # which made this exception pass on a healthy chain too (a baker that was up but not signing got through).
  now_head=$($CURL $RPC/chains/main/blocks/head/header) || return 1
  ts=$(jq -r '.timestamp // empty' <<<"$now_head"); [ -n "$ts" ] || return 1
  age=$(( $(date +%s) - $(date -u -d "$ts" +%s) ))
  if [ "$age" -gt 120 ] && baker_up &&
     [ "$(baker_log_since "$1" | grep -ciE 'error|exhausted')" = 0 ]; then
    log "chain head is ${age}s old; baker active with no errors - accepting without an injection"
    return 0
  fi
  return 1
}

case $ACTION in
IDLE|WAIT) exit 0 ;;

REGISTER)
  SPARE_PKH=$(pkh_of "$SPARE")
  echo "$SPARE" >> "$REGISTERED"   # record first: never offer this alias as a spare again
  # octez-client runs on the LIVE wallet here while the baker signs. That must never move a
  # counter backwards (active) or burn a slot of the spare; check both around the call.
  A0=$(slot_of "$ACTIVE"); S0=$(slot_of "$SPARE")
  OUT=$(cl "$CLIENT" set consensus key for "$MANAGER" to "$SPARE"); RC=$?
  A1=$(slot_of "$ACTIVE"); S1=$(slot_of "$SPARE")
  if [ -z "$A1" ] || [ "$A1" -lt "$A0" ] || [ "$S1" != "$S0" ]; then
    rewind "Registering $SPARE changed XMSS counters it must not touch: active $ACTIVE $A0 -> ${A1:-missing}, spare $SPARE $S0 -> ${S1:-missing} (octez-client exit $RC)."
  fi
  [ $RC = 0 ] || fail "set consensus key for $MANAGER to $SPARE returned an error (exit $RC; 124 = timed out, the operation MAY still be included - check the delegate's pending consensus key before resuming):
\`\`\`$(tail -c 1200 <<<"$OUT")\`\`\`
$SUMMARY"
  sleep 12
  CYC=$($CURL $RPC/chains/main/blocks/head/context/delegates/$DELEGATE/consensus_key |
        jq -r --arg p "$SPARE_PKH" '.pendings[]? | select(.pkh==$p) | .cycle')
  [ -n "$CYC" ] || fail "set consensus key for $SPARE ran, but it is not showing as pending on-chain.
$(tail -c 800 <<<"$OUT")"
  post "XMSS key rotation: $SPARE registered" 3447003 "Replacement consensus key **$SPARE** ($SPARE_PKH) is pending, activates at cycle $CYC. The baker already holds it - no restart needed.
$SUMMARY"
  ;;

PREPARE)
  NEW=""
  if [ -z "$SPARE" ]; then
    N=$(jq -r '.[].name' "$CLIENT/public_key_hashs" | grep -oP '^consensus-\K[0-9]+' | sort -n | tail -1)
    NEW=consensus-$(( ${N:-0} + 1 ))
    [ -n "$(pkh_of "$NEW")" ] && fail "alias $NEW already exists in the wallet."
    # 1) generate in a staging wallet while the baker keeps running (~30s)
    rm -rf "$STAGE" "$STAGE".*   # leftovers of an earlier failed run
    STAGE=$(mktemp -d "$STAGE.XXXXXX") || fail "could not create a staging dir under $PQ."
    chown "$RUN_AS:$RUN_AS" "$STAGE"
    OUT=$(cl "$STAGE" gen keys "$NEW" --sig xmss --xmss-slot-start 0 --xmss-slot-end "$SLOT_END") ||
      { rm -rf "$STAGE"; fail "gen keys $NEW failed: $(tail -c 800 <<<"$OUT")"; }
    NEW_PKH=$(pkh_of "$NEW" "$STAGE")
    case $NEW_PKH in tz6*) ;; *) rm -rf "$STAGE"; fail "generated $NEW but got pkh '$NEW_PKH' (expected tz6).";; esac
    [ "$(slot_of "$NEW" "$STAGE")" = 0 ] || { rm -rf "$STAGE"; fail "staged $NEW does not start at slot 0."; }
    SPARE=$NEW
  fi
  NEWKEYS="$MANAGER $ACTIVE $SPARE"

  # 2) stop the baker - the live wallet is only touched while it is down
  touch "$MAINT"
  trap 'rm -f "$MAINT"' EXIT   # however this run ends, the watcher must not stay muted
  T0=$(date +%s)
  baker_stop
  baker_up && fail "$BAKER_NAME did not stop."
  # the signing check reads the baker log from here on: injections the old process logged
  # while it was shutting down must not count as the restarted baker working
  T1=$(( $(date +%s) + 1 ))

  if [ -n "$NEW" ]; then
    # 3) merge the staged key into the live wallet; keep a rollback copy only until the baker restarts
    BAK=$STATE_DIR/pre-merge; rm -rf "$BAK"; install -d -m 700 "$BAK"
    for f in $WALLET_FILES; do cp -p "$CLIENT/$f" "$BAK/$f"; done
    ok=1; declare -A TMP=()
    for f in $WALLET_FILES; do
      TMP[$f]=$(mktemp "$CLIENT/.$f.XXXXXX") || { ok=0; break; }
      jq -s '.[0] + .[1]' "$CLIENT/$f" "$STAGE/$f" > "${TMP[$f]}" || { ok=0; break; }
      chown "$RUN_AS:$RUN_AS" "${TMP[$f]}"; chmod 600 "${TMP[$f]}"
    done
    if [ $ok = 1 ]; then
      sync "${TMP[@]}"   # on disk before the renames: a power cut leaves old or new, never empty
      for f in $WALLET_FILES; do mv -f "${TMP[$f]}" "$CLIENT/$f"; done
      sync "$CLIENT"
    fi
    for t in "${TMP[@]}"; do rm -f "$t"; done   # only leftovers of a failed build remain
    # verify: new key present at slot 0, every existing slot counter unchanged
    [ "$(pkh_of "$NEW")" = "$NEW_PKH" ] || ok=0
    [ "$(slot_of "$NEW")" = 0 ] || ok=0
    [ "$(jq -c '[.[] | {uri,slot}]' "$BAK/xmss_slots")" = "$(jq -c --argjson n "$(jq length "$BAK/xmss_slots")" '[.[:$n][] | {uri,slot}]' "$CLIENT/xmss_slots")" ] || ok=0
    if [ $ok != 1 ]; then
      # baker was down: counters cannot have moved since the copy
      for f in $WALLET_FILES; do
        t=$(mktemp "$CLIENT/.$f.XXXXXX") && cp -p "$BAK/$f" "$t" && sync "$t" && mv -f "$t" "$CLIENT/$f" ||
          fail "rolling back $f after a failed merge did not complete. The baker is STOPPED; the good copy is in $BAK. Restore it by hand (baker still stopped), then rm -rf $BAK and start the baker."
      done
      sync "$CLIENT"
      rm -rf "$BAK"; baker_start
      fail "merging $NEW into the live wallet failed verification - rolled the wallet back and restarted the baker on the old key set. Staged key left in $STAGE."
    fi
    rm -rf "$BAK" "$STAGE"
    grep -q "^$NEW " "$ENDS" 2>/dev/null ||
      put_file "$ENDS" "$( [ -f "$ENDS" ] && cat "$ENDS"; echo "$NEW $SLOT_END")" ||
      log "could not add $NEW to $ENDS (status will mark its end ASSUMED)"
  fi

  # 4) new key set, start, confirm it signs again
  put_file "$KEYS_FILE" "BAKER_KEYS=\"$NEWKEYS\"" ||
    fail "could not write $KEYS_FILE. $BAKER_NAME is STOPPED. Wallet is fine; set BAKER_KEYS=\"$NEWKEYS\" in $KEYS_FILE by hand and start the baker."
  while [ "$(date +%s)" -lt "$T1" ]; do sleep 0.2; done
  baker_start
  if wait_injecting "$T1"; then
    DOWN=$(( $(date +%s) - T0 ))
    post "XMSS key rotation: spare ready" 3066993 "${NEW:+Generated **$NEW** ($NEW_PKH). }Baker restarted with \`$NEWKEYS\` and is injecting again (~${DOWN}s down)${STALE:+; dropped retired key(s) $STALE}.
$SUMMARY"
  else
    fail "restarted $BAKER_NAME with \`$NEWKEYS\` but it has not injected anything for ${START_WAIT}s."
  fi
  rm -f "$MAINT"
  ;;
esac
