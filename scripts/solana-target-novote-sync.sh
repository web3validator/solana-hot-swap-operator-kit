#!/usr/bin/env bash
set -euo pipefail

mode="dry-run"
do_start=0
do_wait=0
env_file="${HOTSWAP_ENV_FILE:-/etc/solana-hotswap/hotswap.env}"

usage() {
  printf '%s\n' \
    'Usage: scripts/solana-target-novote-sync.sh [--dry-run|--execute] [--start] [--wait-sync] [--all]' \
    '' \
    'Starts and synchronizes Cherry strictly with its target-only ordinary secondary identity.' \
    'The script blocks if any production staked/vote/hot-swap key is present.'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) mode="dry-run" ;;
    --execute) mode="execute" ;;
    --start) do_start=1 ;;
    --wait-sync) do_wait=1 ;;
    --all) do_start=1; do_wait=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [ -r "$env_file" ]; then
  set -a
  . "$env_file"
  set +a
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
latest_state_file() {
  find "${HOTSWAP_RUN_DIR:-$repo_root/runs/cherry-attempts}" -maxdepth 1 -type f -name 'cherry-create-*.env' -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d ' ' -f 2-
}

if [ -z "${SERVER_IP:-}" ]; then
  state_file="${STATE_FILE:-$(latest_state_file)}"
  [ -n "$state_file" ] && [ -r "$state_file" ] || { echo "BLOCKER: no readable Cherry state file" >&2; exit 2; }
  set -a
  . "$state_file"
  set +a
fi

target_host="${TARGET_HOST:-ubuntu@${SERVER_IP:?missing SERVER_IP}}"
ssh_key="${TARGET_SSH_KEY:-${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}}"
known_hosts="${CHERRY_KNOWN_HOSTS:-$repo_root/runs/known_hosts}"
sync_timeout="${TARGET_SYNC_TIMEOUT_SECONDS:-3600}"
sync_interval="${TARGET_SYNC_INTERVAL_SECONDS:-30}"
sync_cmd="${TARGET_SYNC_CHECK_COMMAND:-/home/ubuntu/.local/share/solana/install/active_release/bin/solana catchup --our-localhost --url https://api.mainnet-beta.solana.com}"
remote_script="$repo_root/scripts/solana-target-novote-remote.sh"
ssh_args=(-i "$ssh_key" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$known_hosts" -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-8}")

printf 'mode=%s\ntarget_host=%s\nstart=%s\nwait_sync=%s\nsync_timeout_seconds=%s\n' \
  "$mode" "$target_host" "$do_start" "$do_wait" "$sync_timeout"

if [ "$mode" != "execute" ]; then
  echo "dry_run=true"
  echo "No service or target files changed."
  exit 0
fi
if [ "${CONFIRM_TARGET_NOVOTE_SYNC:-}" != "I_CONFIRM_TARGET_NOVOTE_SYNC" ]; then
  echo "BLOCKER: set CONFIRM_TARGET_NOVOTE_SYNC=I_CONFIRM_TARGET_NOVOTE_SYNC before --execute" >&2
  exit 3
fi

if [ "$do_start" -eq 1 ]; then
  echo "== install and start scripted no-vote service =="
  scp "${ssh_args[@]}" "$remote_script" "$target_host:/tmp/solana-target-novote-remote.sh"
  ssh "${ssh_args[@]}" "$target_host" "sudo -n install -m 0700 /tmp/solana-target-novote-remote.sh /root/solana-target-novote-remote.sh && rm -f /tmp/solana-target-novote-remote.sh && sudo -n bash /root/solana-target-novote-remote.sh --start"
fi

if [ "$do_wait" -eq 1 ]; then
  echo "== wait for no-vote target sync =="
  deadline=$(( $(date +%s) + sync_timeout ))
  while [ "$(date +%s)" -le "$deadline" ]; do
    if ssh "${ssh_args[@]}" "$target_host" "sudo -n bash /root/solana-target-novote-remote.sh --verify >/dev/null && bash -lc $(printf '%q' "$sync_cmd")"; then
      echo "target_novote_sync=ok"
      exit 0
    fi
    echo "target_novote_sync=pending"
    sleep "$sync_interval"
  done
  echo "BLOCKER: no-vote target did not sync within ${sync_timeout}s" >&2
  exit 5
fi

echo "target_novote_operation=ok"
