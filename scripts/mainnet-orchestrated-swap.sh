#!/usr/bin/env bash
set -euo pipefail

mode="status"

# NOTE (2026-07-19): mainnet moved from the decommissioned <decommissioned-source> to <mainnet-host>.
# Live now defaults to <mainnet-host> with its secondary 5vM586...; TARGET_* is the NEXT
# swap destination (set per run, no default). Verify identities with --dry-run before --execute.
LIVE_EXPECTED_IP="${LIVE_EXPECTED_IP:-}"
TARGET_HOST="${TARGET_HOST:-}"
TARGET_EXPECTED_IP="${TARGET_EXPECTED_IP:-}"
TARGET_EXPECTED_HOSTNAME="${TARGET_EXPECTED_HOSTNAME:-}"

STAKED_IDENTITY="${STAKED_IDENTITY:-7MTjmteQHhthwwTZhUzsc2dP4NBvGNRqj8jzdqNxHFGE}"
LIVE_SECONDARY_IDENTITY="${LIVE_SECONDARY_IDENTITY:-5vM586eMVdHUiSyWsgT4prNMkTdxAxz6XSWjr9Ynd1yD}"
TARGET_SECONDARY_IDENTITY="${TARGET_SECONDARY_IDENTITY:-}"
VOTE_ACCOUNT="${VOTE_ACCOUNT:-ENVaKoD7ytn58xJ8s5htFfQ8hqQt1G9dcPUDqbSwVcgB}"

FDCTL="${FDCTL:-/home/ubuntu/firedancer/build/native/gcc/bin/fdctl}"
SOLANA="${SOLANA:-/home/ubuntu/firedancer/build/native/gcc/bin/solana}"
CONFIG="${CONFIG:-/home/ubuntu/solana/config.toml}"
LOG="${LOG:-/home/ubuntu/solana/fire.log}"
TARGET_FDCTL="${TARGET_FDCTL:-/home/ubuntu/firedancer/build/native/gcc/bin/fdctl}"
TARGET_SOLANA="${TARGET_SOLANA:-/home/ubuntu/firedancer/build/native/gcc/bin/solana}"
TARGET_CONFIG="${TARGET_CONFIG:-/home/ubuntu/solana/config.toml}"
TARGET_LOG="${TARGET_LOG:-/home/ubuntu/solana/fire.log}"
TARGET_FD_DIR="${TARGET_FD_DIR:-/home/ubuntu/firedancer}"
HOTSWAP_SCRIPT="${HOTSWAP_SCRIPT:-/home/ubuntu/hotswap/mainnet-hotswap.sh}"

MAX_SLOT_LAG="${MAX_SLOT_LAG:-1}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-30}"
MAX_WAIT_SECONDS="${MAX_WAIT_SECONDS:-5400}"
SSH_CONTROL_PATH="${SSH_CONTROL_PATH:-/tmp/orchestrated-mainnet-%r@%h:%p}"
HOTSWAP_CONFIRM_TOKEN="${HOTSWAP_CONFIRM_TOKEN:-I_CONFIRM_${LIVE_EXPECTED_IP//./_}_TO_${TARGET_EXPECTED_IP//./_}_HOTSWAP}"
ORCHESTRATOR_CONFIRM_TOKEN="${ORCHESTRATOR_CONFIRM_TOKEN:-I_CONFIRM_ORCHESTRATED_MAINNET_PATCHED_SWAP}"

SSH_OPTS=(
  -o BatchMode=yes
  -o ConnectTimeout=5
  -o StrictHostKeyChecking=accept-new
  -o ControlMaster=auto
  -o "ControlPath=${SSH_CONTROL_PATH}"
  -o ControlPersist=600
)

usage() {
  cat <<'USAGE'
Usage: mainnet-orchestrated-swap.sh [--status|--wait-gate|--dry-run|--execute|--wait-and-execute]

Run this on the current live/staked host (default <mainnet-host>).

This script does the operator sequence around the lower-level hotswap script:
  1. verify live is staked and target is secondary;
  2. verify target patched Firedancer build and perf-libs are present;
  3. verify target fire.service is active and slot lag is under MAX_SLOT_LAG;
  4. run hotswap dry-run and require it to have no BLOCKER lines;
  5. execute the tower-protected handoff through mainnet-hotswap.sh;
  6. verify post-swap identities and vote account.

Execute gate:
  CONFIRM_MAINNET_ORCHESTRATED_SWAP=<token printed by --dry-run> ./mainnet-orchestrated-swap.sh --execute

No keypair contents are printed.
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --status|--wait-gate|--dry-run|--execute|--wait-and-execute)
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
remote_quote() { printf '%q' "$1"; }
remote() { ssh "${SSH_OPTS[@]}" "$TARGET_HOST" "$@"; }

latest_log_slot_local() {
  [ -r "$LOG" ] || return 1
  tail -n "${LOG_TAIL_LINES:-6000}" "$LOG" \
    | grep -Eo 'replay-slot-stats slot=[0-9]+i|tower-vote latest=[0-9]+i|processing ledger: slot=[0-9]+|bank-forks_set_root .*slot=[0-9]+i' \
    | tail -n 1 | grep -Eo '[0-9]+' | tail -n 1
}

latest_log_slot_target() {
  remote "test -r $(remote_quote "$TARGET_LOG") && tail -n ${LOG_TAIL_LINES:-6000} $(remote_quote "$TARGET_LOG") | grep -Eo 'replay-slot-stats slot=[0-9]+i|tower-vote latest=[0-9]+i|processing ledger: slot=[0-9]+|bank-forks_set_root .*slot=[0-9]+i' | tail -n 1 | grep -Eo '[0-9]+' | tail -n 1"
}

identity_local() {
  "$FDCTL" get-identity --config "$CONFIG" 2>/dev/null | tail -n 1
}

identity_target() {
  remote "$(remote_quote "$TARGET_FDCTL") get-identity --config $(remote_quote "$TARGET_CONFIG") 2>/dev/null | tail -n 1"
}

slot_lag() {
  local live_slot target_slot lag
  live_slot="$(latest_log_slot_local || true)"
  target_slot="$(latest_log_slot_target || true)"
  printf 'live_latest_log_slot=%s\ntarget_latest_log_slot=%s\n' "$live_slot" "$target_slot"
  if [ -z "$live_slot" ] || [ -z "$target_slot" ]; then
    return 1
  fi
  lag=$((live_slot - target_slot))
  [ "$lag" -lt 0 ] && lag=0
  printf 'target_slot_lag=%s\n' "$lag"
}

target_patch_status() {
  echo "== target patch/perf status =="
  remote "set -e
    echo fdctl_version=\$($(remote_quote "$TARGET_FDCTL") version 2>/dev/null | head -n 1)
    echo firedancer_describe=\$(git -C $(remote_quote "$TARGET_FD_DIR") describe --tags --dirty --always 2>/dev/null || true)
    test -d $(remote_quote "$TARGET_FD_DIR/build/native/gcc/bin/perf-libs") && echo perf_libs=present || echo perf_libs=missing
    git -C $(remote_quote "$TARGET_FD_DIR/agave") status --short 2>/dev/null | head -20 || true
  "
}

status_checks() {
  blockers=0
  echo "== live host =="
  echo "hostname=$(hostname)"
  echo "ips=$(hostname -I 2>/dev/null || true)"
  [[ " $(hostname -I 2>/dev/null || true) " == *" $LIVE_EXPECTED_IP "* ]] && ok "live IP matches $LIVE_EXPECTED_IP" || block "not on expected live IP $LIVE_EXPECTED_IP"
  systemctl is-active --quiet fire.service && ok "live fire.service active" || block "live fire.service inactive"
  local live_id target_id lag_line
  live_id="$(identity_local || true)"
  echo "live_identity=$live_id"
  [ "$live_id" = "$STAKED_IDENTITY" ] && ok "live is staked identity" || block "live is not staked identity"

  echo "== target host =="
  remote 'hostname >/dev/null' || block "cannot SSH to target $TARGET_HOST"
  echo "target_hostname=$(remote 'hostname' || true)"
  echo "target_ips=$(remote 'hostname -I 2>/dev/null || true')"
  remote 'systemctl is-active --quiet fire.service' && ok "target fire.service active" || block "target fire.service inactive"
  target_id="$(identity_target || true)"
  echo "target_identity=$target_id"
  [ "$target_id" = "$TARGET_SECONDARY_IDENTITY" ] && ok "target is its own secondary identity" || block "target identity is not expected secondary"
  target_patch_status
  remote "test -d $(remote_quote "$TARGET_FD_DIR/build/native/gcc/bin/perf-libs")" && ok "target perf-libs present" || block "target perf-libs missing"

  echo "== slot gate =="
  if lag_line="$(slot_lag)"; then
    echo "$lag_line"
    local lag
    lag="$(printf '%s\n' "$lag_line" | awk -F= '/target_slot_lag=/{print $2}')"
    [ "$lag" -le "$MAX_SLOT_LAG" ] && ok "target lag <= $MAX_SLOT_LAG" || block "target lag too high: $lag > $MAX_SLOT_LAG"
  else
    block "cannot determine slot lag"
  fi

  echo "== result =="
  if [ "$blockers" -eq 0 ]; then
    ok "orchestrator status passed"
  else
    echo "orchestrator_blockers=$blockers"
  fi
  return "$blockers"
}

wait_gate() {
  local started now elapsed lag_line lag live_slot target_slot
  started="$(date +%s)"
  while true; do
    now="$(date +%s)"
    elapsed=$((now - started))
    lag_line="$(slot_lag || true)"
    live_slot="$(printf '%s\n' "$lag_line" | awk -F= '/live_latest_log_slot=/{print $2}')"
    target_slot="$(printf '%s\n' "$lag_line" | awk -F= '/target_latest_log_slot=/{print $2}')"
    lag="$(printf '%s\n' "$lag_line" | awk -F= '/target_slot_lag=/{print $2}')"
    printf 'wait_elapsed=%s live_slot=%s target_slot=%s lag=%s max_lag=%s\n' "$elapsed" "$live_slot" "$target_slot" "$lag" "$MAX_SLOT_LAG"
    if [ -n "$lag" ] && [ "$lag" -le "$MAX_SLOT_LAG" ]; then
      ok "slot gate reached"
      return 0
    fi
    if [ "$elapsed" -ge "$MAX_WAIT_SECONDS" ]; then
      echo "BLOCKER: timeout waiting for target slot gate" >&2
      return 4
    fi
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

hotswap_dry_run_clean() {
  local out
  out="$(LIVE_EXPECTED_IP="$LIVE_EXPECTED_IP" \
    STANDBY_HOST="$TARGET_HOST" \
    STANDBY_EXPECTED_IP="$TARGET_EXPECTED_IP" \
    STANDBY_EXPECTED_HOSTNAME="$TARGET_EXPECTED_HOSTNAME" \
    HOTSWAP_MAX_SLOT_LAG="$MAX_SLOT_LAG" \
    SSH_CONTROL_PATH="$SSH_CONTROL_PATH" \
    "$HOTSWAP_SCRIPT" --dry-run 2>&1)"
  printf '%s\n' "$out"
  if printf '%s\n' "$out" | grep -q '^BLOCKER:'; then
    echo "BLOCKER: lower-level hotswap dry-run has blockers" >&2
    return 5
  fi
}

print_plan() {
  cat <<PLAN
== orchestrated swap plan ==
source/live:  $LIVE_EXPECTED_IP, current staked $STAKED_IDENTITY
target/new:   $TARGET_HOST, expected secondary $TARGET_SECONDARY_IDENTITY
vote account: $VOTE_ACCOUNT
max lag:      $MAX_SLOT_LAG slots
lower script: $HOTSWAP_SCRIPT

execute token:
CONFIRM_MAINNET_ORCHESTRATED_SWAP=$ORCHESTRATOR_CONFIRM_TOKEN
PLAN
}

execute_swap() {
  if [ "${CONFIRM_MAINNET_ORCHESTRATED_SWAP:-}" != "$ORCHESTRATOR_CONFIRM_TOKEN" ]; then
    echo "BLOCKER: set CONFIRM_MAINNET_ORCHESTRATED_SWAP=$ORCHESTRATOR_CONFIRM_TOKEN before execute" >&2
    exit 6
  fi
  status_checks
  hotswap_dry_run_clean
  LIVE_EXPECTED_IP="$LIVE_EXPECTED_IP" \
    STANDBY_HOST="$TARGET_HOST" \
    STANDBY_EXPECTED_IP="$TARGET_EXPECTED_IP" \
    STANDBY_EXPECTED_HOSTNAME="$TARGET_EXPECTED_HOSTNAME" \
    HOTSWAP_MAX_SLOT_LAG="$MAX_SLOT_LAG" \
    SSH_CONTROL_PATH="$SSH_CONTROL_PATH" \
    CONFIRM_MAINNET_HOTSWAP="$HOTSWAP_CONFIRM_TOKEN" \
    "$HOTSWAP_SCRIPT" --execute
}

post_check() {
  echo "== post-swap verification =="
  echo "source_identity=$(identity_local || true)"
  echo "target_identity=$(identity_target || true)"
  remote "tail -n 500 $(remote_quote "$TARGET_LOG") | egrep -i 'tower-vote latest=|bundle|grpc|connected|permission|panic|error' | tail -80 || true"
  "$SOLANA" --url https://api.mainnet-beta.solana.com vote-account "$VOTE_ACCOUNT" 2>/dev/null | egrep 'Validator Identity|Credits:|Root Slot' || true
}

case "$mode" in
  status)
    status_checks || true
    ;;
  wait-gate)
    wait_gate
    ;;
  dry-run)
    status_checks || true
    hotswap_dry_run_clean || true
    print_plan
    ;;
  execute)
    execute_swap
    post_check
    ;;
  wait-and-execute)
    wait_gate
    execute_swap
    post_check
    ;;
esac
