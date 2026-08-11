#!/usr/bin/env bash
set -euo pipefail

mode="dry-run"

usage() {
  printf '%s\n' \
    'Usage: scripts/solana-identity-handoff.sh [--dry-run] [--execute]' \
    '' \
    'Run on the validator host that currently owns the staked identity.' \
    'It switches the local validator to a secondary identity, copies tower files to a remote host,' \
    'then switches the remote validator to the staked identity with --require-tower.' \
    '' \
    'Required environment:' \
    '  REMOTE_HOST=ubuntu@target-host' \
    '' \
    'Default paths:' \
    '  LOCAL_FDCTL=/home/ubuntu/firedancer/build/native/gcc/bin/fdctl' \
    '  LOCAL_CONFIG=/home/ubuntu/solana/config.toml' \
    '  LOCAL_STAKED_IDENTITY=/mnt/ramdisk/staked-identity.json' \
    '  LOCAL_SECONDARY_IDENTITY=/mnt/ramdisk/secondary-unstaked-identity.json' \
    '  LOCAL_LEDGER_DIR=/mnt/ledger' \
    '  REMOTE_FDCTL=/home/ubuntu/firedancer/build/native/gcc/bin/fdctl' \
    '  REMOTE_CONFIG=/home/ubuntu/solana/config.toml' \
    '  REMOTE_STAKED_IDENTITY=/mnt/ramdisk/staked-identity.json' \
    '  REMOTE_SECONDARY_IDENTITY=/mnt/ramdisk/secondary-unstaked-identity.json' \
    '  REMOTE_LEDGER_DIR=/mnt/ledger' \
    '  REMOTE_SSH_KEY=/path/to/dedicated-private-key (optional)' \
    '  REMOTE_KNOWN_HOSTS=/path/to/known_hosts (optional)' \
    '  MAX_HANDOFF_DOWNTIME_SECONDS=5' \
    '' \
    'Execute gate:' \
    '  CONFIRM_SOLANA_IDENTITY_HANDOFF=I_CONFIRM_IDENTITY_HANDOFF \' \
    '  CONFIRM_SOLANA_MAX_DOWNTIME_SECONDS=5 scripts/solana-identity-handoff.sh --execute'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run)
      mode="dry-run"
      ;;
    --execute)
      mode="execute"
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

require() {
  if [ -z "${!1:-}" ]; then
    echo "BLOCKER: missing required environment: $1" >&2
    exit 2
  fi
}

quote() {
  printf '%q' "$1"
}

LOCAL_FDCTL="${LOCAL_FDCTL:-/home/ubuntu/firedancer/build/native/gcc/bin/fdctl}"
LOCAL_CONFIG="${LOCAL_CONFIG:-/home/ubuntu/solana/config.toml}"
LOCAL_VALIDATOR_CLIENT="${LOCAL_VALIDATOR_CLIENT:-firedancer}"
LOCAL_JITO_VALIDATOR="${LOCAL_JITO_VALIDATOR:-/home/ubuntu/jito-solana/bin/agave-validator}"
LOCAL_STAKED_IDENTITY="${LOCAL_STAKED_IDENTITY:-/mnt/ramdisk/staked-identity.json}"
LOCAL_SECONDARY_IDENTITY="${LOCAL_SECONDARY_IDENTITY:-/mnt/ramdisk/secondary-unstaked-identity.json}"
LOCAL_LEDGER_DIR="${LOCAL_LEDGER_DIR:-/mnt/ledger}"
REMOTE_FDCTL="${REMOTE_FDCTL:-/home/ubuntu/firedancer/build/native/gcc/bin/fdctl}"
REMOTE_CONFIG="${REMOTE_CONFIG:-/home/ubuntu/solana/config.toml}"
REMOTE_VALIDATOR_CLIENT="${REMOTE_VALIDATOR_CLIENT:-firedancer}"
REMOTE_JITO_VALIDATOR="${REMOTE_JITO_VALIDATOR:-/home/ubuntu/jito-solana/bin/agave-validator}"
REMOTE_BAM_URL="${REMOTE_BAM_URL:-http://sqq.mainnet.bam.jito.wtf}"
REMOTE_STAKED_IDENTITY="${REMOTE_STAKED_IDENTITY:-/mnt/ramdisk/staked-identity.json}"
REMOTE_SECONDARY_IDENTITY="${REMOTE_SECONDARY_IDENTITY:-/mnt/ramdisk/secondary-unstaked-identity.json}"
REMOTE_LEDGER_DIR="${REMOTE_LEDGER_DIR:-/mnt/ledger}"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-8}"
MAX_HANDOFF_DOWNTIME_SECONDS="${MAX_HANDOFF_DOWNTIME_SECONDS:-5}"
LEADER_SAFE_MIN_SLOTS="${LEADER_SAFE_MIN_SLOTS:-150}"
SOLANA_RPC_URL="${SOLANA_RPC_URL:-https://api.mainnet-beta.solana.com}"
REMOTE_SSH_KEY="${REMOTE_SSH_KEY:-}"
REMOTE_KNOWN_HOSTS="${REMOTE_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}"
SSH_CONTROL_PATH="${SSH_CONTROL_PATH:-/tmp/solana-handoff-%C}"

ssh_args=(-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$REMOTE_KNOWN_HOSTS" -o ConnectTimeout="$SSH_CONNECT_TIMEOUT" -o ControlMaster=auto -o ControlPath="$SSH_CONTROL_PATH" -o ControlPersist=600)
if [ -n "$REMOTE_SSH_KEY" ]; then
  ssh_args=(-i "$REMOTE_SSH_KEY" "${ssh_args[@]}")
fi

require REMOTE_HOST

case "$LOCAL_VALIDATOR_CLIENT" in
  firedancer)
    [ -x "$LOCAL_FDCTL" ] || { echo "BLOCKER: local fdctl is not executable: $LOCAL_FDCTL" >&2; exit 3; }
    [ -r "$LOCAL_CONFIG" ] || { echo "BLOCKER: local config is not readable: $LOCAL_CONFIG" >&2; exit 3; }
    local_set_secondary=("$LOCAL_FDCTL" set-identity --config "$LOCAL_CONFIG" "$LOCAL_SECONDARY_IDENTITY")
    local_set_staked=("$LOCAL_FDCTL" set-identity --config "$LOCAL_CONFIG" "$LOCAL_STAKED_IDENTITY" --require-tower)
    ;;
  jito)
    [ -x "$LOCAL_JITO_VALIDATOR" ] || { echo "BLOCKER: local agave-validator is not executable: $LOCAL_JITO_VALIDATOR" >&2; exit 3; }
    local_set_secondary=("$LOCAL_JITO_VALIDATOR" --ledger "$LOCAL_LEDGER_DIR" set-identity "$LOCAL_SECONDARY_IDENTITY")
    local_set_staked=("$LOCAL_JITO_VALIDATOR" --ledger "$LOCAL_LEDGER_DIR" set-identity "$LOCAL_STAKED_IDENTITY" --require-tower)
    ;;
  *) echo "BLOCKER: LOCAL_VALIDATOR_CLIENT must be firedancer or jito, got: $LOCAL_VALIDATOR_CLIENT" >&2; exit 3 ;;
esac
if [ ! -s "$LOCAL_STAKED_IDENTITY" ]; then
  echo "BLOCKER: local staked identity is missing or empty: $LOCAL_STAKED_IDENTITY" >&2
  exit 3
fi
if [ ! -s "$LOCAL_SECONDARY_IDENTITY" ]; then
  echo "BLOCKER: local secondary identity is missing or empty: $LOCAL_SECONDARY_IDENTITY" >&2
  exit 3
fi
if [ ! -d "$LOCAL_LEDGER_DIR" ]; then
  echo "BLOCKER: local ledger dir is missing: $LOCAL_LEDGER_DIR" >&2
  exit 3
fi

shopt -s nullglob
tower_files=("$LOCAL_LEDGER_DIR"/tower*)
shopt -u nullglob
if [ "${#tower_files[@]}" -lt 1 ]; then
  echo "BLOCKER: no tower files found in $LOCAL_LEDGER_DIR" >&2
  exit 3
fi

case "$MAX_HANDOFF_DOWNTIME_SECONDS" in
  ''|*[!0-9]*)
    echo "BLOCKER: MAX_HANDOFF_DOWNTIME_SECONDS must be an integer, got: $MAX_HANDOFF_DOWNTIME_SECONDS" >&2
    exit 3
    ;;
esac
if [ "$MAX_HANDOFF_DOWNTIME_SECONDS" -gt 5 ]; then
  echo "BLOCKER: handoff downtime budget cannot exceed 5 seconds; got ${MAX_HANDOFF_DOWNTIME_SECONDS}s" >&2
  exit 3
fi

keypair_pubkey_python='
import json, sys
alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    data = json.load(fh)
if not isinstance(data, list) or len(data) not in (32, 64):
    raise SystemExit(f"not a Solana keypair/public-key JSON array: {path}")
try:
    values = [int(x) for x in data]
except Exception as exc:
    raise SystemExit(f"invalid byte value in {path}: {exc}")
if any(x < 0 or x > 255 for x in values):
    raise SystemExit(f"byte out of range in {path}")
raw = bytes(values[-32:])
n = int.from_bytes(raw, "big")
encoded = ""
while n:
    n, rem = divmod(n, 58)
    encoded = alphabet[rem] + encoded
pad = 0
for b in raw:
    if b == 0:
        pad += 1
    else:
        break
print("1" * pad + (encoded or "1"))
'

local_keypair_pubkey() {
  python3 -c "$keypair_pubkey_python" "$1"
}

remote_keypair_pubkey() {
  ssh "${ssh_args[@]}" "$REMOTE_HOST" "python3 -c $(quote "$keypair_pubkey_python") $(quote "$1")"
}

warm_remote_ssh() {
  ssh -MNf "${ssh_args[@]}" "$REMOTE_HOST" 2>/dev/null || true
  ssh "${ssh_args[@]}" "$REMOTE_HOST" true
  echo "remote_ssh_controlmaster=ready"
}

local_active_identity() {
  case "$LOCAL_VALIDATOR_CLIENT" in
    firedancer) "$LOCAL_FDCTL" get-identity --config "$LOCAL_CONFIG" 2>/dev/null | tail -n 1 ;;
    jito) "$LOCAL_JITO_VALIDATOR" --ledger "$LOCAL_LEDGER_DIR" contact-info 2>/dev/null | sed -n 's/^Identity: //p' | head -n 1 ;;
  esac
}

remote_active_identity() {
  ssh "${ssh_args[@]}" "$REMOTE_HOST" "$remote_get_identity"
}

elapsed_ms() {
  local now_ns
  now_ns="$(date +%s%N)"
  printf '%s\n' "$(( (now_ns - critical_started_ns) / 1000000 ))"
}

remaining_timeout() {
  local used_ms budget_ms remaining_ms
  used_ms="$(elapsed_ms)"
  budget_ms=$((MAX_HANDOFF_DOWNTIME_SECONDS * 1000))
  remaining_ms=$((budget_ms - used_ms))
  [ "$remaining_ms" -gt 0 ] || return 1
  awk -v ms="$remaining_ms" 'BEGIN { printf "%.3fs", ms / 1000 }'
}

leader_safe_gate() {
  python3 - "$SOLANA_RPC_URL" "$local_staked_pubkey" "$LEADER_SAFE_MIN_SLOTS" <<'PY'
import json
import sys
import urllib.request

url, identity, minimum = sys.argv[1], sys.argv[2], int(sys.argv[3])

def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(url, data=body, headers={"content-type": "application/json"})
    with urllib.request.urlopen(request, timeout=10) as response:
        payload = json.load(response)
    if "error" in payload:
        raise RuntimeError(payload["error"])
    return payload["result"]

try:
    epoch = rpc("getEpochInfo", [{"commitment": "confirmed"}])
    schedule = rpc("getLeaderSchedule", [None, {"identity": identity, "commitment": "confirmed"}]) or {}
    relative = sorted(schedule.get(identity, []))
    future = [slot for slot in relative if slot > epoch["slotIndex"]]
    if future:
        next_slot = epoch["absoluteSlot"] - epoch["slotIndex"] + future[0]
        gap = next_slot - epoch["absoluteSlot"]
    else:
        next_slot = "next-epoch-or-later"
        gap = epoch["slotsInEpoch"] - epoch["slotIndex"]
    print(f"current_slot={epoch['absoluteSlot']}")
    print(f"next_leader_slot={next_slot}")
    print(f"leader_gap_slots={gap}")
    print(f"leader_safe_min_slots={minimum}")
    if gap < minimum:
        raise SystemExit(4)
except Exception as exc:
    print(f"BLOCKER: leader-safe gate failed: {exc}", file=sys.stderr)
    raise SystemExit(4)
PY
}

require_not_equal() {
  left_name="$1"
  left_value="$2"
  right_name="$3"
  right_value="$4"
  if [ "$left_value" = "$right_value" ]; then
    echo "BLOCKER: identity distinctness failed: $left_name equals $right_name ($left_value)" >&2
    exit 4
  fi
}

require_equal() {
  left_name="$1"
  left_value="$2"
  right_name="$3"
  right_value="$4"
  if [ "$left_value" != "$right_value" ]; then
    echo "BLOCKER: identity mismatch: $left_name ($left_value) does not equal $right_name ($right_value)" >&2
    exit 4
  fi
}

case "$REMOTE_VALIDATOR_CLIENT" in
  firedancer)
    remote_client_check="test -x $(quote "$REMOTE_FDCTL") && test -r $(quote "$REMOTE_CONFIG")"
    remote_set_identity="$(quote "$REMOTE_FDCTL") set-identity --config $(quote "$REMOTE_CONFIG") $(quote "$REMOTE_STAKED_IDENTITY") --require-tower"
    remote_set_secondary="$(quote "$REMOTE_FDCTL") set-identity --config $(quote "$REMOTE_CONFIG") $(quote "$REMOTE_SECONDARY_IDENTITY")"
    remote_get_identity="$(quote "$REMOTE_FDCTL") get-identity --config $(quote "$REMOTE_CONFIG") 2>/dev/null | tail -n 1"
    remote_enable_voting=":"
    remote_disable_voting=":"
    remote_prepare_novote=":"
    remote_post_identity=":"
    ;;
  jito)
    remote_client_check="test -x $(quote "$REMOTE_JITO_VALIDATOR") && pid=\$(pgrep -u \$(id -u) -x agave-validator | head -n 1) && test -n \"\$pid\" && tr '\\0' ' ' < /proc/\$pid/cmdline | grep -Fq -- '--no-voting'"
    remote_set_identity="$(quote "$REMOTE_JITO_VALIDATOR") --ledger $(quote "$REMOTE_LEDGER_DIR") set-identity $(quote "$REMOTE_STAKED_IDENTITY") --require-tower"
    remote_set_secondary="$(quote "$REMOTE_JITO_VALIDATOR") --ledger $(quote "$REMOTE_LEDGER_DIR") set-identity $(quote "$REMOTE_SECONDARY_IDENTITY")"
    remote_get_identity="$(quote "$REMOTE_JITO_VALIDATOR") --ledger $(quote "$REMOTE_LEDGER_DIR") contact-info 2>/dev/null | sed -n 's/^Identity: //p' | head -n 1"
    remote_enable_voting="$(quote "$REMOTE_JITO_VALIDATOR") --ledger $(quote "$REMOTE_LEDGER_DIR") authorized-voter add $(quote "$REMOTE_STAKED_IDENTITY")"
    remote_disable_voting="$(quote "$REMOTE_JITO_VALIDATOR") --ledger $(quote "$REMOTE_LEDGER_DIR") authorized-voter remove-all"
    remote_prepare_novote="$remote_disable_voting"
    remote_post_identity="$(quote "$REMOTE_JITO_VALIDATOR") --ledger $(quote "$REMOTE_LEDGER_DIR") set-bam-config --bam-url $(quote "$REMOTE_BAM_URL")"
    ;;
  *)
    echo "BLOCKER: REMOTE_VALIDATOR_CLIENT must be firedancer or jito, got: $REMOTE_VALIDATOR_CLIENT" >&2
    exit 4
    ;;
esac

remote_check="$remote_client_check && test -s $(quote "$REMOTE_STAKED_IDENTITY") && test -s $(quote "$REMOTE_SECONDARY_IDENTITY") && test -d $(quote "$REMOTE_LEDGER_DIR")"
if ! ssh "${ssh_args[@]}" "$REMOTE_HOST" "$remote_check"; then
  echo "BLOCKER: remote preflight failed on $REMOTE_HOST" >&2
  echo "Required remote paths:" >&2
  if [ "$REMOTE_VALIDATOR_CLIENT" = "jito" ]; then
    printf '  REMOTE_JITO_VALIDATOR=%s\n' "$REMOTE_JITO_VALIDATOR" >&2
  else
    printf '  REMOTE_FDCTL=%s\n' "$REMOTE_FDCTL" >&2
    printf '  REMOTE_CONFIG=%s\n' "$REMOTE_CONFIG" >&2
  fi
  printf '  REMOTE_STAKED_IDENTITY=%s\n' "$REMOTE_STAKED_IDENTITY" >&2
  printf '  REMOTE_SECONDARY_IDENTITY=%s\n' "$REMOTE_SECONDARY_IDENTITY" >&2
  printf '  REMOTE_LEDGER_DIR=%s\n' "$REMOTE_LEDGER_DIR" >&2
  exit 4
fi

local_staked_pubkey="$(local_keypair_pubkey "$LOCAL_STAKED_IDENTITY")"
local_secondary_pubkey="$(local_keypair_pubkey "$LOCAL_SECONDARY_IDENTITY")"
remote_staked_pubkey="$(remote_keypair_pubkey "$REMOTE_STAKED_IDENTITY")"
remote_secondary_pubkey="$(remote_keypair_pubkey "$REMOTE_SECONDARY_IDENTITY")"
expected_tower="$LOCAL_LEDGER_DIR/tower-1_9-$local_staked_pubkey.bin"
[ -s "$expected_tower" ] || { echo "BLOCKER: exact staked-identity tower is missing: $expected_tower" >&2; exit 4; }
tower_files=("$expected_tower")
local_current_identity="$(local_active_identity || true)"
remote_current_identity="$(remote_active_identity || true)"

require_equal local_staked_identity "$local_staked_pubkey" remote_staked_identity "$remote_staked_pubkey"
require_not_equal local_staked_identity "$local_staked_pubkey" local_secondary_identity "$local_secondary_pubkey"
require_not_equal local_staked_identity "$local_staked_pubkey" remote_secondary_identity "$remote_secondary_pubkey"
require_not_equal local_secondary_identity "$local_secondary_pubkey" remote_secondary_identity "$remote_secondary_pubkey"
require_equal local_active_identity "$local_current_identity" local_staked_identity "$local_staked_pubkey"
require_equal remote_active_identity "$remote_current_identity" remote_secondary_identity "$remote_secondary_pubkey"
leader_safe_gate || { echo "BLOCKER: next leader window is too close or unavailable" >&2; exit 4; }
warm_remote_ssh

printf 'handoff_mode=%s\n' "$mode"
printf 'max_handoff_downtime_seconds=%s\n' "$MAX_HANDOFF_DOWNTIME_SECONDS"
printf 'remote_host=%s\n' "$REMOTE_HOST"
printf 'local_validator_client=%s\n' "$LOCAL_VALIDATOR_CLIENT"
printf 'local_fdctl=%s\n' "$LOCAL_FDCTL"
printf 'local_config=%s\n' "$LOCAL_CONFIG"
printf 'local_staked_identity=%s\n' "$LOCAL_STAKED_IDENTITY"
printf 'local_staked_pubkey=%s\n' "$local_staked_pubkey"
printf 'local_secondary_identity=%s\n' "$LOCAL_SECONDARY_IDENTITY"
printf 'local_secondary_pubkey=%s\n' "$local_secondary_pubkey"
printf 'local_tower_count=%s\n' "${#tower_files[@]}"
printf 'remote_fdctl=%s\n' "$REMOTE_FDCTL"
printf 'remote_validator_client=%s\n' "$REMOTE_VALIDATOR_CLIENT"
if [ "$REMOTE_VALIDATOR_CLIENT" = "jito" ]; then
  printf 'remote_jito_validator=%s\n' "$REMOTE_JITO_VALIDATOR"
  printf 'remote_bam_url=%s\n' "$REMOTE_BAM_URL"
fi
printf 'remote_config=%s\n' "$REMOTE_CONFIG"
printf 'remote_staked_identity=%s\n' "$REMOTE_STAKED_IDENTITY"
printf 'remote_staked_pubkey=%s\n' "$remote_staked_pubkey"
printf 'remote_secondary_identity=%s\n' "$REMOTE_SECONDARY_IDENTITY"
printf 'remote_secondary_pubkey=%s\n' "$remote_secondary_pubkey"
printf 'local_active_identity=%s\n' "$local_current_identity"
printf 'remote_active_identity=%s\n' "$remote_current_identity"
printf 'remote_ledger_dir=%s\n' "$REMOTE_LEDGER_DIR"
echo "identity_distinctness_validated=true"

printf '\n== planned commands ==\n'
if [ "$REMOTE_VALIDATOR_CLIENT" = "jito" ]; then
  printf 'ssh %q %q\n' "$REMOTE_HOST" "$remote_prepare_novote"
fi
printf '%q ' "${local_set_secondary[@]}"; printf '\n'
if [ "$REMOTE_VALIDATOR_CLIENT" = "jito" ]; then
  printf 'ssh %q %q < %q\n' "$REMOTE_HOST" "atomic tower upload; $remote_set_identity; $remote_enable_voting" "$expected_tower"
  printf 'ssh %q %q\n' "$REMOTE_HOST" "$remote_post_identity"
else
  printf 'scp -p %s %q:%q/\n' "${tower_files[*]}" "$REMOTE_HOST" "$REMOTE_LEDGER_DIR"
  printf 'ssh %q %q\n' "$REMOTE_HOST" "$remote_set_identity"
fi

if [ "$mode" != "execute" ]; then
  echo "dry_run=true"
  echo "No identities changed and no tower files copied."
  exit 0
fi

if [ "${CONFIRM_SOLANA_IDENTITY_HANDOFF:-}" != "I_CONFIRM_IDENTITY_HANDOFF" ]; then
  echo "BLOCKER: set CONFIRM_SOLANA_IDENTITY_HANDOFF=I_CONFIRM_IDENTITY_HANDOFF before --execute" >&2
  exit 5
fi
if [ "${CONFIRM_SOLANA_MAX_DOWNTIME_SECONDS:-}" != "$MAX_HANDOFF_DOWNTIME_SECONDS" ]; then
  echo "BLOCKER: set CONFIRM_SOLANA_MAX_DOWNTIME_SECONDS=$MAX_HANDOFF_DOWNTIME_SECONDS before --execute" >&2
  echo "This is the operator acknowledgement that the prepared handoff is intended to stay within the downtime budget." >&2
  exit 5
fi

if [ "$REMOTE_VALIDATOR_CLIENT" = "jito" ]; then
  echo "== ensure target authorized-voter set is empty before source leaves staked identity =="
  ssh "${ssh_args[@]}" "$REMOTE_HOST" "$remote_prepare_novote"
fi

echo "== local set-identity to secondary =="
critical_started_ns="$(date +%s%N)"
"${local_set_secondary[@]}"

promote_timeout="$(remaining_timeout || true)"
if [ "$REMOTE_VALIDATOR_CLIENT" = "jito" ]; then
  echo "== atomically upload tower, set target identity, and enable voting over one warm SSH channel =="
  remote_tower="$REMOTE_LEDGER_DIR/$(basename "$expected_tower")"
  remote_tower_tmp="$REMOTE_LEDGER_DIR/.$(basename "$expected_tower").handoff-tmp"
  promote_command="set -e; umask 077; cat > $(quote "$remote_tower_tmp"); test -s $(quote "$remote_tower_tmp"); mv -f $(quote "$remote_tower_tmp") $(quote "$remote_tower"); chmod 0600 $(quote "$remote_tower"); $remote_set_identity; $remote_enable_voting"
  promote_ok=0
  if [ -n "$promote_timeout" ] && timeout --foreground "$promote_timeout" ssh "${ssh_args[@]}" "$REMOTE_HOST" "$promote_command" < "$expected_tower"; then
    promote_ok=1
  fi
else
  echo "== copy tower and set remote identity =="
  promote_ok=0
  copy_timeout="$promote_timeout"
  if [ -n "$copy_timeout" ] && timeout --foreground "$copy_timeout" scp -p "${ssh_args[@]}" "${tower_files[@]}" "$REMOTE_HOST:$REMOTE_LEDGER_DIR/"; then
    promote_timeout="$(remaining_timeout || true)"
    if [ -n "$promote_timeout" ] && timeout --foreground "$promote_timeout" ssh "${ssh_args[@]}" "$REMOTE_HOST" "$remote_set_identity"; then
      promote_ok=1
    fi
  fi
fi

if [ "$promote_ok" -ne 1 ]; then
  echo "BLOCKER: target promotion failed or exceeded the downtime budget; resolving active target identity before rollback" >&2
  remote_after_failure="$(remote_active_identity || true)"
  if [ "$remote_after_failure" = "$remote_staked_pubkey" ]; then
    echo "WARN: target reached the staked identity; moving it back to secondary before source rollback" >&2
    if ! ssh "${ssh_args[@]}" "$REMOTE_HOST" "$remote_set_secondary && $remote_disable_voting"; then
      echo "BLOCKER: cannot prove target left the staked identity; refusing unsafe source rollback" >&2
      exit 7
    fi
    remote_after_failure="$(remote_active_identity || true)"
  fi
  if [ "$remote_after_failure" != "$remote_secondary_pubkey" ]; then
    echo "BLOCKER: target identity is ambiguous ($remote_after_failure); refusing unsafe source rollback" >&2
    exit 7
  fi
  "${local_set_staked[@]}" || true
  exit 6
fi

handoff_elapsed_ms="$(elapsed_ms)"
echo "handoff_elapsed_ms=$handoff_elapsed_ms"
if [ "$handoff_elapsed_ms" -gt "$((MAX_HANDOFF_DOWNTIME_SECONDS * 1000))" ]; then
  echo "WARN: handoff completed but exceeded the ${MAX_HANDOFF_DOWNTIME_SECONDS}s budget" >&2
fi

if [ "$REMOTE_VALIDATOR_CLIENT" = "jito" ]; then
  echo "== re-apply BAM URL after hot-spare identity switch =="
  if ! ssh "${ssh_args[@]}" "$REMOTE_HOST" "$remote_post_identity"; then
    echo "WARN: staked identity handoff succeeded, but runtime BAM URL re-apply failed; retry immediately on target" >&2
    echo "remote_bam_reconfigure=failed"
  else
    echo "remote_bam_reconfigure=ok"
  fi
fi

echo "identity_handoff_complete=true"
