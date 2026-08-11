#!/usr/bin/env bash
set -euo pipefail

env_file="${HOTSWAP_ENV_FILE:-/etc/solana-hotswap/hotswap.env}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ -r "$env_file" ]; then
  set -a
  . "$env_file"
  set +a
fi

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

target="${TARGET_HOST:-ubuntu@${SERVER_IP:?missing SERVER_IP}}"
key="${TARGET_SSH_KEY:-${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}}"
known_hosts="${CHERRY_KNOWN_HOSTS:-$repo_root/runs/known_hosts}"
ssh_args=(-i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$known_hosts" -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-8}")

ssh "${ssh_args[@]}" "$target" 'sudo -n bash -s' <<'REMOTE'
set -euo pipefail
echo "utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if tmux has-session -t solana-bootstrap 2>/dev/null; then echo "bootstrap_tmux=running"; else echo "bootstrap_tmux=not-running"; fi
if [ -s /root/solana-cherry-bootstrap.status ]; then printf 'bootstrap_status='; tr '\n' ' ' < /root/solana-cherry-bootstrap.status; echo; else echo "bootstrap_status=pending"; fi
find /mnt/accounts/snaps -maxdepth 2 -type f \( -name 'snapshot-*.tar.zst' -o -name 'incremental-snapshot-*.tar.zst' \) -printf 'snapshot_file=%P bytes=%s\n' 2>/dev/null | sort
printf 'snapshot_total_bytes='; find /mnt/accounts/snaps -maxdepth 2 -type f \( -name 'snapshot-*.tar.zst' -o -name 'incremental-snapshot-*.tar.zst' \) -printf '%s\n' 2>/dev/null | awk '{n+=$1} END{print n+0}'
find /mnt/accounts/snaps -maxdepth 2 -type f -printf '%s %P\n' 2>/dev/null | sort -n | tail -5 | sed 's/^/snapshot_dir_file=/'
validator_client="$(cat /etc/solana-validator-client 2>/dev/null || true)"
echo "validator_client=${validator_client:-unknown}"
case "$validator_client" in
  jito)
    printf 'validator_binary_version='; /home/ubuntu/jito-solana/bin/agave-validator --version 2>/dev/null || echo missing
    exec_start="$(systemctl show -p ExecStart --value solana-novote.service 2>/dev/null || systemctl show -p ExecStart --value solana.service 2>/dev/null || true)"
    bam_url="$(printf '%s\n' "$exec_start" | sed -n -E 's#.*--bam-url ([^ ;]+).*#\1#p')"
    block_engine_url="$(printf '%s\n' "$exec_start" | sed -n -E 's#.*--block-engine-url ([^ ;]+).*#\1#p')"
    echo "bam_url=${bam_url:-missing}"
    echo "block_engine_url=${block_engine_url:-missing}"
    printf 'primary_service='; systemctl is-active solana.service 2>/dev/null || true
    printf 'novote_service='; systemctl is-active solana-novote.service 2>/dev/null || true
    unexpected_client_units_present=false
    for unexpected_unit in fire.service fire-novote.service; do
      [ "$(systemctl show "$unexpected_unit" -p LoadState --value 2>/dev/null || true)" = "not-found" ] || unexpected_client_units_present=true
    done
    echo "unexpected_client_units_present=$unexpected_client_units_present"
    ;;
  firedancer)
    printf 'validator_binary_version='; /home/ubuntu/firedancer/build/native/gcc/bin/fdctl version 2>/dev/null | head -n1 || echo missing
    printf 'primary_service='; systemctl is-active fire.service 2>/dev/null || true
    printf 'novote_service='; systemctl is-active fire-novote.service 2>/dev/null || true
    unexpected_client_units_present=false
    for unexpected_unit in solana.service solana-novote.service; do
      [ "$(systemctl show "$unexpected_unit" -p LoadState --value 2>/dev/null || true)" = "not-found" ] || unexpected_client_units_present=true
    done
    echo "unexpected_client_units_present=$unexpected_client_units_present"
    ;;
  *)
    echo 'validator_binary_version=unknown'
    echo 'primary_service=unknown'
    echo 'novote_service=unknown'
    echo 'unexpected_client_units_present=unknown'
    ;;
esac
production_count=0
for path in /mnt/ramdisk/staked-identity.json /mnt/ramdisk/vote-account-keypair.json /mnt/ramdisk/secondary-unstaked-identity-use-for-hot-swap.json; do [ ! -e "$path" ] || production_count=$((production_count+1)); done
echo "production_key_file_count=$production_count"
REMOTE
