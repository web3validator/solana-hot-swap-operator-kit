#!/usr/bin/env bash
set -euo pipefail

run_dir="${CHERRY_SUPERVISOR_RUN_DIR:-/var/lib/solana-hotswap-supervisor}"
server_id=""
minutes=""

usage() {
  cat <<'EOF'
Usage: scripts/cherry-lifetime-control.sh --server-id ID --set-minutes 240|500|4320

Sets the total Cherry rental lifetime from the server creation time. The
supervisor starts guarded cleanup CHERRY_CLEANUP_MARGIN_SECONDS before the cap.
An extension is refused after guarded cleanup has begun.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --server-id)
      server_id="${2:-}"
      shift
      ;;
    --set-minutes)
      minutes="${2:-}"
      shift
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

[[ "$server_id" =~ ^[0-9]+$ ]] || { echo "BLOCKER: numeric --server-id is required" >&2; exit 2; }
case "$minutes" in
  240|500|4320) ;;
  *) echo "BLOCKER: --set-minutes must be 240, 500, or 4320" >&2; exit 2 ;;
esac

install -d -m 0700 "$run_dir/deadlines"
active_file="$run_dir/deadlines/active-${server_id}.env"
override_file="$run_dir/deadlines/lifetime-${server_id}.seconds"
cleanup_marker="$run_dir/deadlines/cleanup-started-${server_id}.env"
lock_file="$run_dir/deadlines/deadline-${server_id}.lock"

exec {deadline_fd}>"$lock_file"
flock -x "$deadline_fd"

if [ ! -r "$active_file" ]; then
  echo "BLOCKER: server $server_id is not registered with an active supervisor" >&2
  exit 3
fi

# The file is written by our supervisor and contains only numeric metadata.
# Validate every value after sourcing so a damaged file fails closed.
unset ACTIVE_SERVER_ID CREATED_AT_EPOCH SUPERVISOR_PID CLEANUP_MARGIN_SECONDS
# shellcheck disable=SC1090
. "$active_file"
[[ "${ACTIVE_SERVER_ID:-}" =~ ^[0-9]+$ ]] && [ "$ACTIVE_SERVER_ID" = "$server_id" ] \
  || { echo "BLOCKER: active supervisor metadata does not match server $server_id" >&2; exit 3; }
[[ "${CREATED_AT_EPOCH:-}" =~ ^[0-9]+$ ]] \
  || { echo "BLOCKER: active supervisor metadata has no valid creation time" >&2; exit 3; }
[[ "${SUPERVISOR_PID:-}" =~ ^[0-9]+$ ]] && kill -0 "$SUPERVISOR_PID" 2>/dev/null \
  || { echo "BLOCKER: supervisor for server $server_id is not running" >&2; exit 3; }
[[ "${CLEANUP_MARGIN_SECONDS:-}" =~ ^[0-9]+$ ]] \
  || { echo "BLOCKER: active supervisor metadata has no valid cleanup margin" >&2; exit 3; }

if [ -e "$cleanup_marker" ]; then
  echo "BLOCKER: guarded cleanup has already begun for server $server_id; it cannot be extended safely" >&2
  exit 4
fi

new_lifetime_seconds="$((minutes * 60))"
new_deadline_epoch="$((CREATED_AT_EPOCH + new_lifetime_seconds))"
new_cleanup_epoch="$((new_deadline_epoch - CLEANUP_MARGIN_SECONDS))"
now_epoch="$(date +%s)"
if [ "$new_cleanup_epoch" -le "$now_epoch" ]; then
  echo "BLOCKER: the requested cap is already inside its cleanup window for server $server_id" >&2
  exit 4
fi

tmp_file="$(mktemp "$run_dir/deadlines/.lifetime-${server_id}.XXXXXX")"
printf '%s\n' "$new_lifetime_seconds" >"$tmp_file"
chmod 0600 "$tmp_file"
mv -f "$tmp_file" "$override_file"

printf 'cherry_lifetime_updated=true\nserver_id=%s\ncap_minutes=%s\ncleanup_start_epoch=%s\ndeadline_epoch=%s\n' \
  "$server_id" "$minutes" "$new_cleanup_epoch" "$new_deadline_epoch"
