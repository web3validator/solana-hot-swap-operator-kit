#!/usr/bin/env bash
set -euo pipefail

env_file="${HOTSWAP_ENV_FILE:-/etc/solana-hotswap/hotswap.env}"
source_repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$source_repo_root"
resume_existing="${CHERRY_RESUME_EXISTING:-false}"
supplied_state_file="${STATE_FILE:-}"
supervisor_started_epoch="$(date +%s)"

[ -r "$env_file" ] || { echo "BLOCKER: cannot read $env_file" >&2; exit 2; }
set -a
. "$env_file"
set +a

# Timing policy may live in the private env file, so resolve it only after the
# file is loaded.
max_lifetime="${CHERRY_MAX_LIFETIME_SECONDS:-10800}"
cleanup_margin="${CHERRY_CLEANUP_MARGIN_SECONDS:-600}"
status_interval="${CHERRY_STATUS_INTERVAL_SECONDS:-900}"
poll_interval="${CHERRY_SUPERVISOR_POLL_SECONDS:-15}"
run_dir="${CHERRY_SUPERVISOR_RUN_DIR:-/var/lib/solana-hotswap-supervisor}"
cleanup_start_minutes="$(((max_lifetime-cleanup_margin)/60))"
cap_minutes="$((max_lifetime/60))"
deadline_dir="$run_dir/deadlines"

: "${VALIDATOR_CLIENT:?missing VALIDATOR_CLIENT in $env_file; select firedancer or jito explicitly}"
case "$VALIDATOR_CLIENT" in
  firedancer|jito) ;;
  *) echo "BLOCKER: VALIDATOR_CLIENT must be firedancer or jito, got: $VALIDATOR_CLIENT" >&2; exit 2 ;;
esac

install -d -m 0700 "$run_dir"
runtime_root="$run_dir/runtime-$(date -u +%Y%m%dT%H%M%SZ)-$$"
install -d -m 0700 "$runtime_root"
cp -a "$source_repo_root/scripts" "$source_repo_root/solana_validator_hotswap" "$runtime_root/"
repo_root="$runtime_root"
log="$run_dir/supervisor-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$log") 2>&1
echo "supervisor_runtime_snapshot=$runtime_root"

notify() {
  HOTSWAP_ENV_FILE="$env_file" "$repo_root/scripts/notify-telegram.sh" --message "$1" || true
}

notify_with_lifetime_buttons() {
  local message="$1"
  if [ -n "${SERVER_ID:-}" ]; then
    HOTSWAP_ENV_FILE="$env_file" "$repo_root/scripts/notify-telegram.sh" \
      --message "$message" --lifetime-buttons "$SERVER_ID" || true
  else
    notify "$message"
  fi
}

latest_state_file() {
  if [ -n "$supplied_state_file" ] && [ -r "$supplied_state_file" ]; then
    printf '%s\n' "$supplied_state_file"
    return 0
  fi
  find "${HOTSWAP_RUN_DIR:-$repo_root/runs/cherry-attempts}" -maxdepth 1 -type f -name 'cherry-create-*.env' -printf '%T@ %p\n' 2>/dev/null | sort -n \
    | awk -v started="$supervisor_started_epoch" -v resume="$resume_existing" 'resume == "true" || $1 >= started-5 {sub(/^[^ ]+ /, ""); print}' \
    | tail -n1
}

load_state_if_available() {
  local candidate
  candidate="$(latest_state_file)"
  [ -n "$candidate" ] && [ -r "$candidate" ] || return 1
  set -a
  . "$candidate"
  set +a
  STATE_FILE="$candidate"
  export STATE_FILE SERVER_ID SERVER_IP CREATED_AT_EPOCH
  register_active_deadline
}

deadline_paths() {
  [ -n "${SERVER_ID:-}" ] || return 1
  override_file="$deadline_dir/lifetime-${SERVER_ID}.seconds"
  cleanup_marker="$deadline_dir/cleanup-started-${SERVER_ID}.env"
  deadline_lock_file="$deadline_dir/deadline-${SERVER_ID}.lock"
  active_deadline_file="$deadline_dir/active-${SERVER_ID}.env"
}

register_active_deadline() {
  [[ "${SERVER_ID:-}" =~ ^[0-9]+$ ]] || return 1
  [[ "${CREATED_AT_EPOCH:-}" =~ ^[0-9]+$ ]] || return 1
  install -d -m 0700 "$deadline_dir"
  deadline_paths
  local tmp
  tmp="$(mktemp "$deadline_dir/.active-${SERVER_ID}.XXXXXX")"
  printf 'ACTIVE_SERVER_ID=%s\nCREATED_AT_EPOCH=%s\nSUPERVISOR_PID=%s\nCLEANUP_MARGIN_SECONDS=%s\n' \
    "$SERVER_ID" "$CREATED_AT_EPOCH" "$$" "$cleanup_margin" >"$tmp"
  chmod 0600 "$tmp"
  mv -f "$tmp" "$active_deadline_file"
}

effective_max_lifetime() {
  local value="$max_lifetime"
  if deadline_paths && [ -r "$override_file" ]; then
    value="$(tr -d '[:space:]' <"$override_file")"
    [[ "$value" =~ ^[0-9]+$ ]] || {
      echo "BLOCKER: invalid lifetime override for Cherry ${SERVER_ID}" >&2
      return 1
    }
  fi
  [ "$value" -gt "$cleanup_margin" ] || {
    echo "BLOCKER: Cherry lifetime must be greater than its cleanup margin" >&2
    return 1
  }
  printf '%s\n' "$value"
}

refresh_deadline_labels() {
  local effective_lifetime
  effective_lifetime="$(effective_max_lifetime)"
  cap_minutes="$((effective_lifetime / 60))"
  cleanup_start_minutes="$(((effective_lifetime-cleanup_margin)/60))"
}

mark_cleanup_started() {
  local reason="$1"
  deadline_paths || return 0
  install -d -m 0700 "$deadline_dir"
  exec {cleanup_fd}>"$deadline_lock_file"
  flock -x "$cleanup_fd"
  [ -e "$cleanup_marker" ] || printf 'reason=%q\nstarted_epoch=%s\n' "$reason" "$(date +%s)" >"$cleanup_marker"
  flock -u "$cleanup_fd"
  exec {cleanup_fd}>&-
}

project_is_empty() {
  local output
  output="$({ "$repo_root/scripts/solana-cherry-hotswap-guard.sh" cherry-list; } 2>&1 || true)"
  grep -q '^cherry_project_empty=true$' <<<"$output"
}

status_message() {
  load_state_if_available || true
  local now age phase details
  now="$(date +%s)"
  age="unknown"
  [ -z "${CREATED_AT_EPOCH:-}" ] || age="$(((now-CREATED_AT_EPOCH)/60))m"
  refresh_deadline_labels
  phase="$(tail -n 120 "$log" | grep -E '^(== |snapshot_finder_|bootstrap_|target_novote_|BLOCKER:|create_and_bootstrap_complete=)' | tail -n1 || true)"
  details=""
  if [ -n "${SERVER_IP:-}" ]; then
    details="$(HOTSWAP_ENV_FILE="$env_file" STATE_FILE="${STATE_FILE:-}" "$repo_root/scripts/cherry-mainnet-status.sh" 2>/dev/null | grep -E '^(validator_client|validator_binary_version|bam_url|block_engine_url|bootstrap_tmux|bootstrap_status|snapshot_total_bytes|primary_service|novote_service|unexpected_client_units_present|production_key_file_count)=' | tr '\n' ' ' || true)"
  fi
  notify_with_lifetime_buttons "Cherry status: age=$age id=${SERVER_ID:-pending}. ${phase:-provider provisioning}. ${details:-SSH/status pending}. Hard cleanup begins at ${cleanup_start_minutes}m; absolute cap ${cap_minutes}m."
}

cleanup_delete() {
  local reason="$1"
  load_state_if_available || true
  mark_cleanup_started "$reason"
  if project_is_empty; then
    notify "Cherry cleanup: project already empty ($reason)."
    return 0
  fi
  notify "Cherry cleanup started: $reason. Stopping validators, shredding keys/tower, checking target identity is not voting, then deleting server."
  if HOTSWAP_ENV_FILE="$env_file" STATE_FILE="${STATE_FILE:-}" "$repo_root/scripts/cherry-mainnet-procedure.sh" --cleanup-delete; then
    project_is_empty
    notify "Cherry cleanup complete: keys shredded, validator processes absent, target identity not voting, project empty."
    return 0
  fi
  notify "Cherry cleanup BLOCKED before provider delete. Manual intervention required; hard cap watchdog remains active."
  return 1
}

cleanup_until_deleted() {
  local reason="$1"
  while ! project_is_empty; do
    if cleanup_delete "$reason"; then
      return 0
    fi
    notify "Cherry cleanup is still blocked ($reason). Target validators and key material have been removed; retrying provider deletion in 5 minutes."
    sleep 300
  done
}

deadline_reached() {
  load_state_if_available || return 1
  deadline_paths || return 1
  install -d -m 0700 "$deadline_dir"
  exec {deadline_fd}>"$deadline_lock_file"
  flock -x "$deadline_fd"
  local effective_lifetime now
  effective_lifetime="$(effective_max_lifetime)"
  now="$(date +%s)"
  if [ "$now" -ge "$((CREATED_AT_EPOCH + effective_lifetime - cleanup_margin))" ]; then
    [ -e "$cleanup_marker" ] || printf 'reason=%q\nstarted_epoch=%s\n' "rental deadline reached" "$now" >"$cleanup_marker"
    flock -u "$deadline_fd"
    exec {deadline_fd}>&-
    return 0
  fi
  flock -u "$deadline_fd"
  exec {deadline_fd}>&-
  return 1
}

monitor_worker() {
  local pid="$1" label="$2" next_status now rc
  next_status="$(date +%s)"
  while kill -0 "$pid" 2>/dev/null; do
    now="$(date +%s)"
    if deadline_reached; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      cleanup_until_deleted "rental deadline reached during $label"
      exit 124
    fi
    if [ "$now" -ge "$next_status" ]; then
      status_message
      next_status="$((now + status_interval))"
    fi
    sleep "$poll_interval"
  done
  set +e
  wait "$pid"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    # The one-shot completion marker is emitted only after bootstrap,
    # verified reboot and target-secondary preparation have all succeeded.
    # Do not destroy a healthy paid host because of a later local-shell or
    # notification failure after that durable marker was already recorded.
    if grep -Eq '^(create_and_bootstrap_complete|bootstrap_complete)=true$' "$log"; then
      notify "Cherry worker returned exit code $rc after its verified completion marker; preserving the healthy target and continuing supervised no-vote setup."
      echo "worker_post_completion_error_ignored=$rc"
      return 0
    fi
    cleanup_delete "$label failed with exit code $rc" || true
    exit "$rc"
  fi
}

if [ "$resume_existing" = "true" ]; then
  load_state_if_available || { echo "BLOCKER: resume requested without a readable Cherry state file" >&2; exit 2; }
  refresh_deadline_labels
  notify_with_lifetime_buttons "Cherry supervised procedure resumed for server ${SERVER_ID}. Status every 15m; cleanup begins at ${cleanup_start_minutes}m; server may never remain beyond ${cap_minutes}m."
  worker_mode="--bootstrap"
else
  if [ "$VALIDATOR_CLIENT" = "jito" ] && [ "${JITO_PRELOAD_SNAPSHOT_WITH_FINDER:-false}" != "true" ]; then
    snapshot_method="Agave gossip fetch during no-vote catchup"
  else
    snapshot_method="web3validator finder with private RPC scan"
  fi
  notify "Cherry supervised procedure started. Status every 15m; cleanup begins at ${cleanup_start_minutes}m; server may never remain beyond ${cap_minutes}m. Snapshot method: $snapshot_method."
  worker_mode="--create-and-bootstrap"
fi

HOTSWAP_ENV_FILE="$env_file" STATE_FILE="${STATE_FILE:-}" "$repo_root/scripts/cherry-mainnet-one-shot.sh" "$worker_mode" &
worker=$!
monitor_worker "$worker" "create/bootstrap"

CONFIRM_TARGET_NOVOTE_SYNC=I_CONFIRM_TARGET_NOVOTE_SYNC \
  HOTSWAP_ENV_FILE="$env_file" "$repo_root/scripts/solana-target-novote-sync.sh" --execute --all &
worker=$!
monitor_worker "$worker" "no-vote sync"

refresh_deadline_labels
notify_with_lifetime_buttons "Cherry is synced in no-vote mode and ready for the separately confirmed hotswap gate. Production keys have not been transferred. The ${cap_minutes}m cap remains active."

next_status="$(date +%s)"
while ! project_is_empty; do
  now="$(date +%s)"
  if deadline_reached; then
    cleanup_until_deleted "standby reached rental deadline"
    exit 0
  fi
  if [ "$now" -ge "$next_status" ]; then
    status_message
    next_status="$((now + status_interval))"
  fi
  sleep "$poll_interval"
done

notify "Cherry supervised procedure finished: project empty."
