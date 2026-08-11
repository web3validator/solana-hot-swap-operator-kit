#!/usr/bin/env bash
set -euo pipefail

mode="preflight"

# NOTE (2026-07-19): mainnet moved from the decommissioned <decommissioned-source> to <mainnet-host>.
# Live now defaults to <mainnet-host>; STANDBY_* below is the NEXT target (set per run).
# Always verify identities/target with --dry-run before any --execute.
LIVE_EXPECTED_IP="${LIVE_EXPECTED_IP:-}"
LIVE_EXPECTED_IDENTITY="${LIVE_EXPECTED_IDENTITY:-7MTjmteQHhthwwTZhUzsc2dP4NBvGNRqj8jzdqNxHFGE}"
STANDBY_HOST="${STANDBY_HOST:-}"
STANDBY_EXPECTED_IP="${STANDBY_EXPECTED_IP:-}"
STANDBY_EXPECTED_HOSTNAME="${STANDBY_EXPECTED_HOSTNAME:-}"
MAINNET_GENESIS="${MAINNET_GENESIS:-5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d}"

LOCAL_FDCTL="${LOCAL_FDCTL:-/home/ubuntu/firedancer/build/native/gcc/bin/fdctl}"
LOCAL_CONFIG="${LOCAL_CONFIG:-/home/ubuntu/solana/config.toml}"
LOCAL_SECONDARY_IDENTITY="${LOCAL_SECONDARY_IDENTITY:-/mnt/ramdisk/secondary-unstaked-identity.json}"
LOCAL_LEDGER_DIR="${LOCAL_LEDGER_DIR:-/mnt/ledger}"

REMOTE_FDCTL="${REMOTE_FDCTL:-/home/ubuntu/firedancer/build/native/gcc/bin/fdctl}"
REMOTE_CONFIG="${REMOTE_CONFIG:-/home/ubuntu/solana/config.toml}"
REMOTE_STAKED_IDENTITY="${REMOTE_STAKED_IDENTITY:-/mnt/ramdisk/staked-identity.json}"
REMOTE_VOTE_ACCOUNT="${REMOTE_VOTE_ACCOUNT:-/mnt/ramdisk/vote-account-keypair.json}"
REMOTE_LEDGER_DIR="${REMOTE_LEDGER_DIR:-/mnt/ledger}"
REMOTE_PERSISTENT_KEYS_DIR="${REMOTE_PERSISTENT_KEYS_DIR:-/home/ubuntu/keys}"
LOCAL_LOG="${LOCAL_LOG:-/home/ubuntu/solana/fire.log}"
REMOTE_LOG="${REMOTE_LOG:-/home/ubuntu/solana/fire.log}"
HOTSWAP_MAX_SLOT_LAG="${HOTSWAP_MAX_SLOT_LAG:-1}"

SSH_CONTROL_PATH="${SSH_CONTROL_PATH:-/tmp/hotswap-mainnet-%r@%h:%p}"
confirm_src="${LIVE_EXPECTED_IP//./_}"
confirm_dst="${STANDBY_EXPECTED_IP//./_}"
HOTSWAP_CONFIRM_TOKEN="${HOTSWAP_CONFIRM_TOKEN:-I_CONFIRM_${confirm_src}_TO_${confirm_dst}_HOTSWAP}"
SSH_OPTS=(
  -o BatchMode=yes
  -o ConnectTimeout=3
  -o StrictHostKeyChecking=accept-new
  -o ControlMaster=auto
  -o "ControlPath=${SSH_CONTROL_PATH}"
  -o ControlPersist=600
)

usage() {
  cat <<'USAGE'
Usage: mainnet-hotswap-live-to-target.sh [--preflight|--dry-run|--warm-ssh|--sync-tower|--execute]

Run this on the current live/staked mainnet validator host (default <mainnet-host>).
Set STANDBY_HOST/STANDBY_EXPECTED_IP/STANDBY_EXPECTED_HOSTNAME to this swap's target.

Modes:
  --preflight   Read-only readiness check. Default.
  --dry-run     Read-only readiness check plus planned handoff commands.
  --warm-ssh    Open/reuse SSH master connection from live -> target.
  --sync-tower  Copy current live tower to target without changing identities.
  --execute     Switch live to secondary, copy tower, switch target to staked.

Execute gate:
  CONFIRM_MAINNET_HOTSWAP=<token printed by --dry-run> ./mainnet-hotswap-live-to-target.sh --execute

This script never prints key contents.
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --preflight|--dry-run|--warm-ssh|--sync-tower|--execute)
      mode="${1#--}"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

ok() { printf 'OK: %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*"; }
block() { printf 'BLOCKER: %s\n' "$*" >&2; blockers=$((blockers + 1)); }

remote() {
  ssh "${SSH_OPTS[@]}" "$STANDBY_HOST" "$@"
}

remote_quote() {
  printf '%q' "$1"
}

get_identity() {
  "$LOCAL_FDCTL" get-identity --config "$LOCAL_CONFIG" 2>/dev/null | tail -n 1
}

get_remote_identity() {
  remote "$(remote_quote "$REMOTE_FDCTL") get-identity --config $(remote_quote "$REMOTE_CONFIG") 2>/dev/null | tail -n 1"
}

latest_log_slot() {
  [ -r "$LOCAL_LOG" ] || return 1
  tail -n "${HOTSWAP_LOG_TAIL_LINES:-5000}" "$LOCAL_LOG" \
    | grep -Eo 'replay-slot-stats slot=[0-9]+i|tower-vote latest=[0-9]+i|processing ledger: slot=[0-9]+|bank-forks_set_root .*slot=[0-9]+i' \
    | tail -n 1 \
    | grep -Eo '[0-9]+' \
    | tail -n 1
}

remote_latest_log_slot() {
  remote "test -r $(remote_quote "$REMOTE_LOG") && tail -n ${HOTSWAP_LOG_TAIL_LINES:-5000} $(remote_quote "$REMOTE_LOG") | grep -Eo 'replay-slot-stats slot=[0-9]+i|tower-vote latest=[0-9]+i|processing ledger: slot=[0-9]+|bank-forks_set_root .*slot=[0-9]+i' | tail -n 1 | grep -Eo '[0-9]+' | tail -n 1"
}

current_tower_path() {
  local identity="$1"
  printf '%s/tower-1_9-%s.bin' "$LOCAL_LEDGER_DIR" "$identity"
}

warm_ssh() {
  ssh -MNf "${SSH_OPTS[@]}" "$STANDBY_HOST" 2>/dev/null || true
  remote 'hostname >/dev/null'
  ok "SSH 45 -> ${STANDBY_HOST} is ready"
}

preflight() {
  blockers=0
  echo "== local live host =="
  local host ips local_identity tower
  host="$(hostname)"
  ips="$(hostname -I 2>/dev/null || true)"
  printf 'hostname=%s\nips=%s\n' "$host" "$ips"
  [[ " $ips " == *" $LIVE_EXPECTED_IP "* ]] && ok "running on expected live IP $LIVE_EXPECTED_IP" || block "not running on expected live IP $LIVE_EXPECTED_IP"
  [ -x "$LOCAL_FDCTL" ] && ok "local fdctl exists" || block "local fdctl missing: $LOCAL_FDCTL"
  [ -r "$LOCAL_CONFIG" ] && ok "local config readable" || block "local config unreadable: $LOCAL_CONFIG"
  grep -q "$MAINNET_GENESIS" "$LOCAL_CONFIG" && ok "local config is mainnet genesis" || block "local config does not contain mainnet genesis"
  systemctl is-active --quiet fire.service && ok "local fire.service active" || block "local fire.service is not active"
  [ -s "$LOCAL_SECONDARY_IDENTITY" ] && ok "local secondary identity file exists" || block "local secondary identity missing: $LOCAL_SECONDARY_IDENTITY"
  local_identity="$(get_identity || true)"
  printf 'local_active_identity=%s\n' "$local_identity"
  [ "$local_identity" = "$LIVE_EXPECTED_IDENTITY" ] && ok "local active identity is expected staked identity" || warn "local active identity differs from expected $LIVE_EXPECTED_IDENTITY"
  tower="$(current_tower_path "$local_identity")"
  [ -s "$tower" ] && ok "tower exists: $tower" || block "tower missing for active identity: $tower"

  echo "== remote standby host =="
  if ! remote 'hostname >/dev/null'; then
    block "cannot SSH to $STANDBY_HOST"
    return "$blockers"
  fi
  local rhost rips ridentity
  rhost="$(remote 'hostname')"
  rips="$(remote 'hostname -I 2>/dev/null || true')"
  printf 'remote_hostname=%s\nremote_ips=%s\n' "$rhost" "$rips"
  [ "$rhost" = "$STANDBY_EXPECTED_HOSTNAME" ] && ok "remote hostname matches $STANDBY_EXPECTED_HOSTNAME" || block "remote hostname mismatch: expected $STANDBY_EXPECTED_HOSTNAME"
  [[ " $rips " == *" $STANDBY_EXPECTED_IP "* ]] && ok "remote IP includes $STANDBY_EXPECTED_IP" || block "remote IP mismatch: expected $STANDBY_EXPECTED_IP"
  remote "test -x $(remote_quote "$REMOTE_FDCTL")" && ok "remote fdctl exists" || block "remote fdctl missing: $REMOTE_FDCTL"
  remote "test -r $(remote_quote "$REMOTE_CONFIG")" && ok "remote config readable" || block "remote config unreadable: $REMOTE_CONFIG"
  remote "grep -q $(remote_quote "$MAINNET_GENESIS") $(remote_quote "$REMOTE_CONFIG")" && ok "remote config is mainnet genesis" || block "remote config does not contain mainnet genesis"
  remote 'systemctl is-active --quiet fire.service' && ok "remote fire.service active" || block "remote fire.service is not active"
  ridentity="$(get_remote_identity || true)"
  printf 'remote_active_identity=%s\n' "$ridentity"
  [ "$ridentity" != "$local_identity" ] && ok "remote identity differs from live identity" || block "remote and live active identities are the same"
  remote "test -s $(remote_quote "$REMOTE_STAKED_IDENTITY")" && ok "remote staked identity staged in ramdisk" || block "remote staked identity missing in ramdisk: $REMOTE_STAKED_IDENTITY"
  remote "test -s $(remote_quote "$REMOTE_VOTE_ACCOUNT")" && ok "remote vote key staged in ramdisk" || warn "remote vote key missing in ramdisk: $REMOTE_VOTE_ACCOUNT"
  if remote "test ! -e $(remote_quote "$REMOTE_PERSISTENT_KEYS_DIR/staked-identity.json") && test ! -e $(remote_quote "$REMOTE_PERSISTENT_KEYS_DIR/vote-account-keypair.json")"; then
    ok "remote persistent main keys are absent"
  elif [ "${HOTSWAP_STRICT_KEY_PERSISTENCE:-false}" = "true" ]; then
    block "remote persistent main keys exist under $REMOTE_PERSISTENT_KEYS_DIR"
  else
    warn "remote persistent main keys exist under $REMOTE_PERSISTENT_KEYS_DIR; not a functional hotswap blocker"
  fi

  local local_slot remote_slot slot_lag
  local_slot="$(latest_log_slot || true)"
  remote_slot="$(remote_latest_log_slot || true)"
  printf 'local_latest_log_slot=%s\nremote_latest_log_slot=%s\n' "$local_slot" "$remote_slot"
  if [ -z "$local_slot" ] || [ -z "$remote_slot" ]; then
    block "cannot determine live/standby slot lag from logs"
  else
    slot_lag=$((local_slot - remote_slot))
    [ "$slot_lag" -lt 0 ] && slot_lag=0
    printf 'standby_slot_lag=%s\nmax_allowed_slot_lag=%s\n' "$slot_lag" "$HOTSWAP_MAX_SLOT_LAG"
    [ "$slot_lag" -le "$HOTSWAP_MAX_SLOT_LAG" ] && ok "standby slot lag is within gate" || block "standby slot lag too high: $slot_lag > $HOTSWAP_MAX_SLOT_LAG"
  fi

  echo "== result =="
  if [ "$blockers" -eq 0 ]; then
    ok "preflight passed"
  else
    echo "preflight_blockers=$blockers"
  fi
  return "$blockers"
}

print_plan() {
  local local_identity tower
  local_identity="$(get_identity)"
  tower="$(current_tower_path "$local_identity")"
  cat <<PLAN
== planned handoff ==
1. $LOCAL_FDCTL set-identity --config $LOCAL_CONFIG $LOCAL_SECONDARY_IDENTITY
2. scp -p $tower $STANDBY_HOST:$REMOTE_LEDGER_DIR/
3. ssh $STANDBY_HOST '$REMOTE_FDCTL set-identity --config $REMOTE_CONFIG $REMOTE_STAKED_IDENTITY --require-tower'
confirm_token=$HOTSWAP_CONFIRM_TOKEN
PLAN
}

sync_tower() {
  local local_identity tower
  if [ "$#" -gt 0 ]; then
    tower="$1"
  else
    local_identity="$(get_identity)"
    tower="$(current_tower_path "$local_identity")"
  fi
  [ -s "$tower" ] || { echo "BLOCKER: tower missing: $tower" >&2; exit 3; }
  scp -p "${SSH_OPTS[@]}" "$tower" "$STANDBY_HOST:$REMOTE_LEDGER_DIR/"
  remote "chown ubuntu:ubuntu $(remote_quote "$REMOTE_LEDGER_DIR/$(basename "$tower")") && chmod 600 $(remote_quote "$REMOTE_LEDGER_DIR/$(basename "$tower")")"
  ok "tower copied to standby: $(basename "$tower")"
}

execute_handoff() {
  if [ "${CONFIRM_MAINNET_HOTSWAP:-}" != "$HOTSWAP_CONFIRM_TOKEN" ]; then
    echo "BLOCKER: set CONFIRM_MAINNET_HOTSWAP=$HOTSWAP_CONFIRM_TOKEN before --execute" >&2
    exit 5
  fi
  preflight
  warm_ssh
  local local_identity tower started finished
  local_identity="$(get_identity)"
  tower="$(current_tower_path "$local_identity")"
  started="$(date +%s.%N)"
  echo "== switching local live to secondary =="
  timeout 15s "$LOCAL_FDCTL" set-identity --config "$LOCAL_CONFIG" "$LOCAL_SECONDARY_IDENTITY"
  echo "== copying tower to standby =="
  sync_tower "$tower"
  echo "== switching standby to staked with tower =="
  if ! remote "$(remote_quote "$REMOTE_FDCTL") set-identity --config $(remote_quote "$REMOTE_CONFIG") $(remote_quote "$REMOTE_STAKED_IDENTITY") --require-tower"; then
    echo "BLOCKER: standby set-identity failed after source moved to secondary" >&2
    echo "Attempting immediate source rollback to staked identity with --require-tower" >&2
    "$LOCAL_FDCTL" set-identity --config "$LOCAL_CONFIG" "/mnt/ramdisk/staked-identity.json" --require-tower || true
    exit 6
  fi
  finished="$(date +%s.%N)"
  echo "handoff_started=$started"
  echo "handoff_finished=$finished"
  echo "local_identity_after=$(get_identity || true)"
  echo "remote_identity_after=$(get_remote_identity || true)"
  echo "identity_handoff_complete=true"
}

case "$mode" in
  preflight)
    preflight
    ;;
  dry-run)
    preflight || true
    print_plan
    echo "dry_run=true"
    ;;
  warm-ssh)
    warm_ssh
    ;;
  sync-tower)
    warm_ssh
    sync_tower
    ;;
  execute)
    execute_handoff
    ;;
esac
