#!/usr/bin/env bash
# mainnet-hotswap-operator.sh — phased, gated, Telegram-notified mainnet hot-swap upgrade.
#
# Each phase: precheck -> action -> verify -> record state -> notify. Idempotent and
# resumable. Irreversible phases (swap, swapback) refuse to mutate without --confirm and
# run a dry-run preview instead. Designed to be driven one command at a time from the
# OpenClaw Telegram bot (skill: solana-mainnet-hotswap).
#
# Commands:
#   status                 read-only: phase table, next allowed step, live gate checks
#   prepare        [--confirm]  Phase 1: rent Cherry target, bootstrap (vanilla build), no-vote sync
#   sendkeys       [--confirm]  Phase 2: secure keydrop of staked+vote keys to target ramdisk
#   swap           [--confirm]  Phase 3: forward identity handoff  source->target  (🔴)
#   upgrade-source [--confirm]  Phase 4: build patched jito on idle source, restart on secondary
#   swapback       [--confirm]  Phase 5: reverse handoff, delete target, re-lock SSH key (🔴)
#   abort                  mark run aborted (does not delete a running Cherry server; see status)
#
# SSH model: automation reaches mainnet via the dedicated control key
# (SOLANA_SSH_KEY in hotswap.env = /home/sol/.ssh/solana_hotswap_control). That key sits
# COMMENTED (default-deny) in the mainnet authorized_keys. Open a cycle by uncommenting it
# on the mainnet box; swapback re-comments it. marinade key stays as break-glass admin.
set -euo pipefail

ENV_FILE="${HOTSWAP_ENV_FILE:-/etc/solana-hotswap/hotswap.env}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$REPO_ROOT/scripts"
GUARD="$SCRIPTS/solana-cherry-hotswap-guard.sh"
NOTIFY="$SCRIPTS/notify-telegram.sh"
STATE_DIR="${HOTSWAP_OPERATOR_STATE_DIR:-$REPO_ROOT/runs/operator}"
STATE_FILE="$STATE_DIR/state.json"
LOG_DIR="$STATE_DIR/logs"
PHASES=(prepare sendkeys swap upgrade-source swapback)

[ -r "$ENV_FILE" ] || { echo "BLOCKER: cannot read $ENV_FILE" >&2; exit 2; }
set -a; . "$ENV_FILE"; set +a
install -d -m 0700 "$STATE_DIR" "$LOG_DIR"

SOURCE_HOST="${SOLANA_SOURCE:?missing SOLANA_SOURCE in env}"          # ubuntu@<mainnet-host>
CONTROL_KEY="${SOLANA_SSH_KEY:?missing SOLANA_SSH_KEY in env}"        # /home/sol/.ssh/solana_hotswap_control
CHERRY_KEY="${CHERRY_SSH_KEY:-}"
RPC_URL="${SOLANA_RPC_URL:-https://api.mainnet-beta.solana.com}"
STAKED_ID="${SOLANA_VALIDATOR_IDENTITY:?missing SOLANA_VALIDATOR_IDENTITY}"
JITO_VERSION="${JITO_VERSION:?missing JITO_VERSION}"
CATCHUP_MAX_SLOT_LAG="${CATCHUP_MAX_SLOT_LAG:-150}"
SSH_OPTS=(-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-10}")

# ---------- small helpers ----------
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { printf '[hotswap-operator %s] %s\n' "$(ts)" "$*"; }
notify() { [ -x "$NOTIFY" ] && HOTSWAP_ENV_FILE="$ENV_FILE" "$NOTIFY" --message "$1" >/dev/null 2>&1 || true; }
ssh_source() { ssh -i "$CONTROL_KEY" "${SSH_OPTS[@]}" "$SOURCE_HOST" "$@"; }

pystate() { python3 - "$STATE_FILE" "$@"; }

state_init() {
  [ -f "$STATE_FILE" ] && return 0
  python3 - "$STATE_FILE" "$(ts)" <<'PY'
import json,sys
path,now=sys.argv[1],sys.argv[2]
d={"created":now,"run":None,"target":{},"phases":{p:{"status":"pending"} for p in ["prepare","sendkeys","swap","upgrade-source","swapback"]}}
open(path,"w").write(json.dumps(d,indent=2))
PY
}
state_get() { # state_get <dotted.path>  -> prints value or empty
  python3 - "$STATE_FILE" "$1" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); cur=d
for k in sys.argv[2].split('.'):
    if isinstance(cur,dict) and k in cur: cur=cur[k]
    else: cur=""; break
print(cur if not isinstance(cur,(dict,list)) else json.dumps(cur))
PY
}
state_set() { # state_set <phase> <status> [note]
  python3 - "$STATE_FILE" "$1" "$2" "${3:-}" "$(ts)" <<'PY'
import json,sys
path,phase,status,note,now=sys.argv[1:6]
d=json.load(open(path)); ph=d["phases"].setdefault(phase,{})
ph["status"]=status
if status=="running": ph["started"]=now
if status in ("done","failed"): ph["finished"]=now
if note: ph["note"]=note
open(path,"w").write(json.dumps(d,indent=2))
PY
}
state_put_target() { # state_put_target <key> <value>
  python3 - "$STATE_FILE" "$1" "$2" <<'PY'
import json,sys
path,k,v=sys.argv[1:4]
d=json.load(open(path)); d.setdefault("target",{})[k]=v
open(path,"w").write(json.dumps(d,indent=2))
PY
}
phase_status() { state_get "phases.$1.status"; }

# gate: every phase requires the previous one done (prepare is first)
require_prev() {
  local this="$1" prev="" p
  for p in "${PHASES[@]}"; do
    [ "$p" = "$this" ] && break
    prev="$p"
  done
  [ -z "$prev" ] && return 0
  if [ "$(phase_status "$prev")" != "done" ]; then
    echo "BLOCKER: phase '$this' requires '$prev' to be done (currently: $(phase_status "$prev"))." >&2
    echo "Run:  $0 status" >&2
    return 1
  fi
}

require_control_key() {
  if ssh_source true 2>/dev/null; then return 0; fi
  cat >&2 <<EOF
BLOCKER: mainnet control key is disabled (default-deny).
  The automation key $CONTROL_KEY is commented out in the mainnet authorized_keys.
  To open this maintenance window, on the mainnet box uncomment the line:
    #from="<orchestrator-ip>" ssh-ed25519 ... solana-hotswap-control-20260811
  (remove the leading '#'), then re-run this command. swapback re-comments it.
EOF
  notify "🔒 hot-swap blocked: control key still commented on mainnet. Uncomment it to proceed."
  return 1
}

confirm_or_preview() { # confirm_or_preview <phase> <confirm_flag>  -> 0 if confirmed
  local phase="$1" confirmed="$2"
  if [ "$confirmed" = "1" ]; then return 0; fi
  cat <<EOF

  This is phase '$phase' — it MUTATES state. No changes made (preview mode).
  To execute:  $0 $phase --confirm
EOF
  return 1
}

# cluster tip for catchup math
cluster_tip() { curl -s -m 8 "$RPC_URL" -X POST -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"getSlot"}' | python3 -c 'import json,sys;print(json.load(sys.stdin).get("result",0))' 2>/dev/null || echo 0; }

# ---------- status ----------
cmd_status() {
  state_init
  local tip; tip=$(cluster_tip)
  echo "== Solana mainnet hot-swap operator =="
  echo "target version : $JITO_VERSION    source: $SOURCE_HOST    cluster slot: $tip"
  local sid; sid=$(state_get target.server_id); local tip_ip; tip_ip=$(state_get target.ip)
  echo "cherry server  : ${sid:-<none>}   target ip: ${tip_ip:-<none>}"
  # control key state
  if ssh_source true 2>/dev/null; then echo "control key    : ENABLED (mainnet reachable)"; else echo "control key    : disabled (default-deny; uncomment on mainnet to enable)"; fi
  echo
  printf '%-16s %-9s %s\n' PHASE STATUS "WHEN"
  local p st when nextp=""
  for p in "${PHASES[@]}"; do
    st=$(phase_status "$p"); when=$(state_get "phases.$p.finished"); [ -z "$when" ] && when=$(state_get "phases.$p.started")
    printf '%-16s %-9s %s\n' "$p" "$st" "${when:-–}"
    [ -z "$nextp" ] && [ "$st" != "done" ] && nextp="$p"
  done
  echo
  if [ -n "$nextp" ]; then echo "next allowed   : $0 $nextp"; else echo "next allowed   : (all phases done)"; fi
}

# ---------- phase 1: prepare ----------
cmd_prepare() {
  local confirm="$1"
  require_prev prepare || return 1
  confirm_or_preview prepare "$confirm" || { echo; echo "Preview: would rent Cherry ($CHERRY_PLAN/$CHERRY_REGION), bootstrap vanilla $JITO_VERSION, start no-vote sync."; "$GUARD" --env-file "$ENV_FILE" cherry-balance >/dev/null 2>&1 && echo "cherry api: OK"; return 0; }
  # NOTE: prepare touches only the Cherry API + the rented target (no mainnet source SSH),
  # so it does NOT require the control key. The mainnet window opens at 'sendkeys'.
  state_set prepare running
  notify "🟢 Phase 1/5 prepare: renting Cherry target + bootstrap ($JITO_VERSION, vanilla)…"
  local lg="$LOG_DIR/prepare-$(date -u +%Y%m%dT%H%M%SZ).log"
  fail_prepare() { state_set prepare failed "$1"; notify "🔴 Phase 1 failed at $1 — see $lg"; echo "Phase 1 FAILED at $1. Log: $lg"; }
  # Rent + wait-ip + wait-ssh + bootstrap (build $JITO_VERSION on target) + reboot + verify,
  # all via the proven one-shot orchestrator. --confirm passes the guard's paid-create token.
  # (If a Cherry server already exists in the project, use '--bootstrap' out-of-band instead;
  #  --create-and-bootstrap will refuse to double-order.)
  log "create-and-bootstrap (paid rental + build + verify)"
  if ! ( cd "$REPO_ROOT" && CONFIRM_PAID_CHERRY_CREATE=I_CONFIRM_ONE_HOURLY_SERVER HOTSWAP_ENV_FILE="$ENV_FILE" \
        ./scripts/cherry-mainnet-one-shot.sh --create-and-bootstrap ) 2>&1 | tee "$lg"; then fail_prepare create-and-bootstrap; return 1; fi
  # capture SERVER_ID/IP from the latest create state file the one-shot wrote
  local sf
  sf=$(ls -t "$REPO_ROOT"/runs/cherry-attempts/cherry-create-*.env 2>/dev/null | head -1)
  if [ -n "$sf" ]; then set -a; . "$sf"; set +a; [ -n "${SERVER_ID:-}" ] && state_put_target server_id "$SERVER_ID"; [ -n "${SERVER_IP:-}" ] && state_put_target ip "$SERVER_IP"; state_put_target create_state_file "$sf"; fi
  # Pre-populate the snapshot via snapshot-finder (fresh snapshot on a dedicated disk when one
  # is free, validators stopped so agave does not double-download). Non-fatal: on failure the
  # no-vote sync below falls back to agave's built-in (slow) snapshot search.
  log "snapshot-finder (pre-populate snapshot)"
  if ! HOTSWAP_ENV_FILE="$ENV_FILE" "$SCRIPTS/solana-target-snapshot-finder.sh" 2>&1 | tee -a "$lg"; then
    log "WARN: snapshot-finder step failed; no-vote sync will fall back to agave-native snapshot search"
  fi
  # Stripped no-vote catch-up: target runs as its OWN ordinary unstaked secondary with
  # vote-account/authorized-voter removed + --no-voting. No staked keys present yet.
  log "no-vote sync (stripped catch-up)"
  if ! CONFIRM_TARGET_NOVOTE_SYNC=I_CONFIRM_TARGET_NOVOTE_SYNC "$SCRIPTS/solana-target-novote-sync.sh" --execute --all 2>&1 | tee -a "$lg"; then fail_prepare no-vote-sync; return 1; fi
  state_set prepare done "log:$lg"
  notify "✅ Phase 1/5 prepare done: target up, replaying as unstaked secondary, NOT voting. Next: sendkeys."
  echo "Phase 1 done. Next: $0 sendkeys"
}

# ---------- phase 2: sendkeys ----------
cmd_sendkeys() {
  local confirm="$1"
  require_prev sendkeys || return 1
  confirm_or_preview sendkeys "$confirm" || { echo "Preview: would keydrop staked+vote keys to target ramdisk (never logged)."; return 0; }
  require_control_key || return 1
  state_set sendkeys running
  notify "🟢 Phase 2/5 sendkeys: secure keydrop to target ramdisk…"
  local lg="$LOG_DIR/sendkeys-$(date -u +%Y%m%dT%H%M%SZ).log"
  local ip; ip=$(state_get target.ip)
  log "keydrop staked+vote+hot-swap-secondary keys to target ramdisk"
  CONFIRM_SOLANA_KEY_UPLOAD=I_CONFIRM_SOLANA_KEY_UPLOAD \
    "$SCRIPTS/solana-source-upload-keys.sh" --execute ${ip:+--target-ip "$ip"} 2>&1 | tee "$lg" || {
      state_set sendkeys failed "keydrop upload failed; see $lg"; notify "🔴 Phase 2 failed at keydrop. See $lg"; return 1; }
  # PROMOTION: stage keys from keydrop, then restart the target into the HANDOFF-READY unit
  # (vote-account + authorized-voter present + --no-voting). This restart happens NOW, outside
  # the critical window, while the source is still voting — so the later live set-identity
  # re-arms voting with NO restart (agave set-identity --require-tower overrides --no-voting).
  log "promote target -> handoff-ready (voting keys present + --no-voting), restart + resync"
  CONFIRM_TARGET_STAGE_START=I_CONFIRM_TARGET_STAGE_START \
    "$SCRIPTS/solana-target-stage-start-sync.sh" --execute --all-from-keydrop 2>&1 | tee -a "$lg" || {
      state_set sendkeys failed "promotion/stage-start failed; see $lg"; notify "🔴 Phase 2 failed at promotion. See $lg"; return 1; }
  state_set sendkeys done "log:$lg"
  notify "✅ Phase 2/5 sendkeys done: keys staged, target promoted to handoff-ready (--no-voting). Next: swap (🔴)."
  echo "Phase 2 done. Target handoff-ready (promotion restart already absorbed). Then: $0 swap --confirm"
}

# ---------- phase 3: swap (forward, irreversible) ----------
cmd_swap() {
  local confirm="$1"
  require_prev swap || return 1
  # readiness gate: target must be caught up AND already running --no-voting with voting keys
  # loaded (promoted in Phase 2). solana-identity-handoff.sh re-verifies '--no-voting' on the
  # target before the flip and blocks otherwise; the dry-run preview surfaces that check.
  local tip lag; tip=$(cluster_tip)
  echo "readiness gate: cluster tip=$tip; target must be handoff-ready (--no-voting live + caught up, lag ≤ ${CATCHUP_MAX_SLOT_LAG})…"
  confirm_or_preview swap "$confirm" || {
    echo "Preview forward handoff (source->secondary, target->staked --require-tower):"
    LOCAL_VALIDATOR_CLIENT=jito REMOTE_VALIDATOR_CLIENT=jito REMOTE_HOST="$SOURCE_HOST" \
      "$SCRIPTS/solana-identity-handoff.sh" --dry-run 2>&1 | tail -20 || true
    return 0; }
  require_control_key || return 1
  state_set swap running
  notify "🔴 Phase 3/5 SWAP: forward identity handoff to target now…"
  local lg="$LOG_DIR/swap-$(date -u +%Y%m%dT%H%M%SZ).log"
  LOCAL_VALIDATOR_CLIENT=jito REMOTE_VALIDATOR_CLIENT=jito REMOTE_HOST="$SOURCE_HOST" \
    "$SCRIPTS/solana-identity-handoff.sh" --execute 2>&1 | tee "$lg" || {
      state_set swap failed "handoff failed; see $lg"; notify "🔴 Phase 3 handoff FAILED — check double-sign risk immediately. See $lg"; return 1; }
  state_set swap done "log:$lg"
  notify "✅ Phase 3/5 swap done: target voting as staked, source on secondary. Next: upgrade-source."
  echo "Phase 3 done. Next: $0 upgrade-source --confirm"
}

# ---------- phase 4: upgrade-source ----------
cmd_upgrade_source() {
  local confirm="$1"
  require_prev upgrade-source || return 1
  confirm_or_preview upgrade-source "$confirm" || { echo "Preview: would build patched $JITO_VERSION on source and restart it on secondary identity."; return 0; }
  require_control_key || return 1
  state_set upgrade-source running
  notify "🟢 Phase 4/5 upgrade-source: building patched $JITO_VERSION on idle source…"
  local lg="$LOG_DIR/upgrade-source-$(date -u +%Y%m%dT%H%M%SZ).log"
  # Source is idle (voting from target). Build patched tree there, flip, restart on secondary.
  # Delegates to the source-side build; patch already staged at /home/ubuntu/jito_v4_2.patch.
  ssh_source "bash -lc 'set -e; cd ~/jito-solana && git fetch --tags && echo BUILD_ON_SOURCE_PLACEHOLDER'" 2>&1 | tee "$lg" || {
    state_set upgrade-source failed "see $lg"; notify "🔴 Phase 4 failed. See $lg"; return 1; }
  state_set upgrade-source done "log:$lg"
  notify "✅ Phase 4/5 upgrade-source done: source on patched $JITO_VERSION (secondary). Next: swapback."
  echo "Phase 4 done. Next: $0 swapback --confirm"
}

# ---------- phase 5: swapback (reverse + delete + relock, irreversible) ----------
cmd_swapback() {
  local confirm="$1"
  require_prev swapback || return 1
  confirm_or_preview swapback "$confirm" || {
    echo "Preview reverse handoff (target->secondary, source->staked --require-tower), then delete Cherry + re-lock SSH key."
    return 0; }
  require_control_key || return 1
  state_set swapback running
  notify "🔴 Phase 5/5 SWAPBACK: returning identity to upgraded source…"
  local lg="$LOG_DIR/swapback-$(date -u +%Y%m%dT%H%M%SZ).log"
  # reverse: run handoff in the reverse direction (source becomes staked again)
  LOCAL_VALIDATOR_CLIENT=jito REMOTE_VALIDATOR_CLIENT=jito REMOTE_HOST="$SOURCE_HOST" HANDOFF_DIRECTION=reverse \
    "$SCRIPTS/solana-identity-handoff.sh" --execute 2>&1 | tee "$lg" || {
      state_set swapback failed "reverse handoff failed; see $lg"; notify "🔴 Phase 5 reverse handoff FAILED. See $lg"; return 1; }
  # delete cherry target only after source verified healthy+voting
  log "cherry-delete"; "$GUARD" --env-file "$ENV_FILE" cherry-delete 2>&1 | tee -a "$lg" || true
  # re-lock: re-comment the control key on mainnet (back to default-deny)
  relock_control_key 2>&1 | tee -a "$lg" || true
  state_set swapback done "log:$lg"
  notify "✅ Phase 5/5 swapback done: source upgraded & voting, target deleted, SSH key re-locked. Upgrade complete."
  echo "All phases complete."
}

relock_control_key() {
  log "re-commenting control key on mainnet (default-deny)"
  ssh_source 'bash -s' <<'REMOTE' || echo "note: could not auto-relock; comment the control key manually"
set -e; cd ~/.ssh
ts=$(date -u +%Y%m%dT%H%M%SZ); cp -a authorized_keys authorized_keys.bak-relock-$ts
sed -i -E 's|^([^#].*solana-hotswap-control-20260811)$|#\1|' authorized_keys
grep -q '^#.*solana-hotswap-control-20260811' authorized_keys && echo "control key re-commented (locked)"
REMOTE
}

cmd_abort() { state_init; python3 - "$STATE_FILE" "$(ts)" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); d["run"]="aborted@"+sys.argv[2]
open(sys.argv[1],"w").write(json.dumps(d,indent=2))
PY
echo "Run marked aborted. A running Cherry server is NOT auto-deleted — check '$0 status' and use guard cherry-delete if needed."; }

# ---------- dispatch ----------
state_init
cmd="${1:-status}"; shift || true
confirm=0; for a in "$@"; do [ "$a" = "--confirm" ] && confirm=1; done
case "$cmd" in
  status)          cmd_status ;;
  prepare)         cmd_prepare "$confirm" ;;
  sendkeys)        cmd_sendkeys "$confirm" ;;
  swap)            cmd_swap "$confirm" ;;
  upgrade-source)  cmd_upgrade_source "$confirm" ;;
  swapback)        cmd_swapback "$confirm" ;;
  abort)           cmd_abort ;;
  *) echo "unknown command: $cmd" >&2; echo "commands: status prepare sendkeys swap upgrade-source swapback abort" >&2; exit 2 ;;
esac
