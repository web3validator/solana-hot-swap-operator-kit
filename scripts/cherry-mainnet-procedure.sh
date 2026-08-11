#!/usr/bin/env bash
set -euo pipefail

mode="${1:---timeline}"
env_file="${HOTSWAP_ENV_FILE:-/etc/solana-hotswap/hotswap.env}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ -r "$env_file" ]; then
  set -a
  . "$env_file"
  set +a
fi

timeline() {
  cat <<'EOF'
01 preflight + source SSH preparation     1-3 min   no production keys
02 Cherry create + provider provisioning  10-20 min paid-server confirmation required
03 bootstrap + disks + hardening + reboot 20-40 min no production keys
04 canonical secondary + no-vote sync     10-30 min no production keys
05 forward final stage + hotswap           1-5 min  separate explicit confirmation required
06 target validation / test window         operator-selected
07 reverse hotswap                          1-5 min  separate explicit confirmation required
08 cleanup + Cherry delete                  2-5 min  only after source is staked and healthy
EOF
}

latest_state_file() {
  find "${HOTSWAP_RUN_DIR:-$repo_root/runs/cherry-attempts}" -maxdepth 1 -type f -name 'cherry-create-*.env' -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d ' ' -f 2-
}

load_target() {
  if [ -z "${SERVER_IP:-}" ] || [ -z "${SERVER_ID:-}" ]; then
    state_file="${STATE_FILE:-$(latest_state_file)}"
    [ -n "$state_file" ] && [ -r "$state_file" ] || { echo "BLOCKER: no readable Cherry state file" >&2; exit 2; }
    set -a
    . "$state_file"
    set +a
  fi
  : "${SERVER_IP:?missing SERVER_IP}"
  : "${SERVER_ID:?missing SERVER_ID}"
  if [ -n "${TARGET_HOST:-}" ]; then
    target_host="$TARGET_HOST"
  else
    target_host=""
    for candidate in ubuntu root; do
      if ssh -i "${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}" "${ssh_common[@]}" -o UserKnownHostsFile="${CHERRY_KNOWN_HOSTS:-$repo_root/runs/known_hosts}" "$candidate@$SERVER_IP" true >/dev/null 2>&1; then
        target_host="$candidate@$SERVER_IP"
        break
      fi
    done
    [ -n "$target_host" ] || { echo "BLOCKER: neither ubuntu nor root accepted the Cherry SSH key" >&2; exit 3; }
  fi
}

source_control_key="${SOURCE_CONTROL_SSH_KEY:-${CHERRY_SSH_KEY:-}}"
source_host="${SOLANA_SOURCE:-}"
source_handoff_key="${SOURCE_TO_CHERRY_SSH_KEY:-/home/ubuntu/.ssh/solana-cherry-hotswap}"
target_return_key="${TARGET_TO_SOURCE_SSH_KEY:-/home/ubuntu/.ssh/solana-source-return}"
ssh_common=(-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-8}")

run_prepare_source_ssh() {
  CONFIRM_PREPARE_BIDIRECTIONAL_SSH=I_CONFIRM_PREPARE_BIDIRECTIONAL_SSH \
    "$repo_root/scripts/solana-prepare-bidirectional-ssh.sh" --execute
}

run_finalize_ssh() {
  load_target
  CONFIRM_PREPARE_BIDIRECTIONAL_SSH=I_CONFIRM_PREPARE_BIDIRECTIONAL_SSH \
    TARGET_HOST="$target_host" \
    "$repo_root/scripts/solana-prepare-bidirectional-ssh.sh" --execute --target-host "$target_host"
}

deploy_source_script() {
  local script="$1"
  ssh -i "$source_control_key" "${ssh_common[@]}" "$source_host" 'install -d -m 0700 /home/ubuntu/hotswap'
  scp -i "$source_control_key" "${ssh_common[@]}" "$repo_root/scripts/$script" "$source_host:/home/ubuntu/hotswap/$script"
  ssh -i "$source_control_key" "${ssh_common[@]}" "$source_host" "chmod 0700 '/home/ubuntu/hotswap/$script'"
}

case "$mode" in
  --timeline)
    timeline
    ;;
  --prepare-source-ssh)
    run_prepare_source_ssh
    ;;
  --create-bootstrap)
    run_prepare_source_ssh
    exec "$repo_root/scripts/cherry-mainnet-one-shot.sh" --create-and-bootstrap
    ;;
  --novote-sync)
    run_finalize_ssh
    CONFIRM_TARGET_NOVOTE_SYNC=I_CONFIRM_TARGET_NOVOTE_SYNC \
      "$repo_root/scripts/solana-target-novote-sync.sh" --execute --all
    ;;
  --forward)
    [ "${CONFIRM_REAL_MAINNET_HOTSWAP:-}" = "I_CONFIRM_SOURCE_TO_CHERRY_MAINNET_HOTSWAP" ] || {
      echo "BLOCKER: explicit forward hotswap confirmation is required" >&2
      exit 5
    }
    load_target
    run_finalize_ssh
    deploy_source_script solana-source-upload-keys.sh
    ssh -i "$source_control_key" "${ssh_common[@]}" "$source_host" \
      "CONFIRM_SOLANA_KEY_UPLOAD=I_CONFIRM_SOLANA_KEY_UPLOAD TARGET_KEYDROP_SSH_KEY='$source_handoff_key' /home/ubuntu/hotswap/solana-source-upload-keys.sh --execute --target-ip '$SERVER_IP'"
    if [ "${VALIDATOR_CLIENT:-firedancer}" = "jito" ]; then
      CONFIRM_TARGET_STAGE_START=I_CONFIRM_TARGET_STAGE_START TARGET_HOST="$target_host" \
        "$repo_root/scripts/solana-target-stage-start-sync.sh" --execute --stage-from-keydrop
      ssh -i "${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}" "${ssh_common[@]}" "$target_host" \
        'set -e
         if ! sudo -n systemctl is-active --quiet solana-prepared-sync.service; then
           if sudo -n systemctl is-active --quiet solana.service || sudo -n systemctl is-active --quiet solana-novote.service; then
             /home/ubuntu/jito-solana/bin/agave-validator --ledger /mnt/ledger exit --force
           fi
           sudo -n systemctl disable solana.service solana-novote.service >/dev/null 2>&1 || true
           sudo -n systemctl enable --now solana-prepared-sync.service
         fi
         pid=$(sudo -n systemctl show solana-prepared-sync.service -p MainPID --value)
         test -n "$pid" && test "$pid" -gt 0
         sudo -n sh -c "tr '\''\0'\'' '\'' '\'' < /proc/$pid/cmdline" | grep -Fq -- --no-voting
         /home/ubuntu/.local/share/solana/install/active_release/bin/solana catchup --our-localhost --url https://api.mainnet-beta.solana.com'
    else
      CONFIRM_TARGET_STAGE_START=I_CONFIRM_TARGET_STAGE_START TARGET_HOST="$target_host" \
        "$repo_root/scripts/solana-target-stage-start-sync.sh" --execute --all-from-keydrop
    fi
    deploy_source_script solana-identity-handoff.sh
    ssh -i "$source_control_key" "${ssh_common[@]}" "$source_host" \
      "MAX_HANDOFF_DOWNTIME_SECONDS=4 REMOTE_HOST='ubuntu@$SERVER_IP' REMOTE_SSH_KEY='$source_handoff_key' REMOTE_VALIDATOR_CLIENT='${VALIDATOR_CLIENT:-firedancer}' REMOTE_BAM_URL='${BAM_URL_OVERRIDE:-http://sqq.mainnet.bam.jito.wtf}' /home/ubuntu/hotswap/solana-identity-handoff.sh --dry-run"
    ssh -i "$source_control_key" "${ssh_common[@]}" "$source_host" \
      "CONFIRM_SOLANA_IDENTITY_HANDOFF=I_CONFIRM_IDENTITY_HANDOFF CONFIRM_SOLANA_MAX_DOWNTIME_SECONDS=4 MAX_HANDOFF_DOWNTIME_SECONDS=4 REMOTE_HOST='ubuntu@$SERVER_IP' REMOTE_SSH_KEY='$source_handoff_key' REMOTE_VALIDATOR_CLIENT='${VALIDATOR_CLIENT:-firedancer}' REMOTE_BAM_URL='${BAM_URL_OVERRIDE:-http://sqq.mainnet.bam.jito.wtf}' /home/ubuntu/hotswap/solana-identity-handoff.sh --execute"
    echo "forward_hotswap=ok"
    ;;
  --reverse)
    [ "${CONFIRM_REAL_MAINNET_HOTSWAP:-}" = "I_CONFIRM_CHERRY_TO_SOURCE_MAINNET_HOTSWAP" ] || {
      echo "BLOCKER: explicit reverse hotswap confirmation is required" >&2
      exit 5
    }
    load_target
    run_finalize_ssh
    target_ssh=(-i "${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}" "${ssh_common[@]}" -o UserKnownHostsFile="${CHERRY_KNOWN_HOSTS:-$repo_root/runs/known_hosts}")
    scp "${target_ssh[@]}" "$repo_root/scripts/solana-identity-handoff.sh" "$target_host:/home/ubuntu/hotswap-identity-handoff.sh"
    ssh "${target_ssh[@]}" "$target_host" "chmod 0700 /home/ubuntu/hotswap-identity-handoff.sh; LOCAL_VALIDATOR_CLIENT='${VALIDATOR_CLIENT:-firedancer}' REMOTE_VALIDATOR_CLIENT=firedancer REMOTE_HOST='$source_host' REMOTE_SSH_KEY='$target_return_key' /home/ubuntu/hotswap-identity-handoff.sh --dry-run"
    ssh "${target_ssh[@]}" "$target_host" "CONFIRM_SOLANA_IDENTITY_HANDOFF=I_CONFIRM_IDENTITY_HANDOFF CONFIRM_SOLANA_MAX_DOWNTIME_SECONDS=5 LOCAL_VALIDATOR_CLIENT='${VALIDATOR_CLIENT:-firedancer}' REMOTE_VALIDATOR_CLIENT=firedancer REMOTE_HOST='$source_host' REMOTE_SSH_KEY='$target_return_key' /home/ubuntu/hotswap-identity-handoff.sh --execute"
    echo "reverse_hotswap=ok"
    ;;
  --cleanup-delete)
    load_target
    : "${SOLANA_VALIDATOR_IDENTITY:?missing SOLANA_VALIDATOR_IDENTITY}"
    target_ssh=(-i "${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}" "${ssh_common[@]}" -o UserKnownHostsFile="${CHERRY_KNOWN_HOSTS:-$repo_root/runs/known_hosts}")
    scp "${target_ssh[@]}" "$repo_root/scripts/solana-target-cleanup-remote.sh" "$target_host:/tmp/solana-target-cleanup-remote.sh"
    ssh "${target_ssh[@]}" "$target_host" 'sudo -n install -m 0700 /tmp/solana-target-cleanup-remote.sh /root/solana-target-cleanup-remote.sh && rm -f /tmp/solana-target-cleanup-remote.sh'
    cleanup_preflight="$(ssh "${target_ssh[@]}" "$target_host" 'sudo -n bash /root/solana-target-cleanup-remote.sh --preflight')"
    printf '%s\n' "$cleanup_preflight"
    production_material_count="$(printf '%s\n' "$cleanup_preflight" | sed -n 's/^production_material_count_before_cleanup=//p' | tail -n1)"
    case "$production_material_count" in ''|*[!0-9]*) echo "BLOCKER: invalid target production material count" >&2; exit 6 ;; esac
    if [ "$production_material_count" -gt 0 ]; then
      current_source_identity="$(ssh -i "$source_control_key" "${ssh_common[@]}" "$source_host" '/home/ubuntu/firedancer/build/native/gcc/bin/fdctl get-identity --config /home/ubuntu/solana/config.toml 2>/dev/null | tail -n 1')"
      [ "$current_source_identity" = "$SOLANA_VALIDATOR_IDENTITY" ] || { echo "BLOCKER: source does not own the staked identity; refusing cleanup" >&2; exit 6; }
      echo "cleanup_source_identity_gate=ok"
    else
      echo "cleanup_source_identity_gate=skipped_no_production_material"
    fi
    cleanup_output="$(ssh "${target_ssh[@]}" "$target_host" 'sudo -n bash /root/solana-target-cleanup-remote.sh --execute')"
    printf '%s\n' "$cleanup_output"
    target_identity="$(printf '%s\n' "$cleanup_output" | sed -n 's/^target_identity_before_cleanup=//p' | tail -n1)"
    if [ -n "$target_identity" ]; then
      SOLANA_RPC_URL="${SOLANA_RPC_URL:-https://api.mainnet-beta.solana.com}" \
        "$repo_root/scripts/solana-verify-identity-not-voting.sh" "$target_identity"
    else
      echo "target_voting_check=no_identity_and_no_validator_process_or_key_material"
    fi
    CONFIRM_DELETE_SERVER_ID="$SERVER_ID" "$repo_root/scripts/solana-cherry-hotswap-guard.sh" cherry-delete
    "$repo_root/scripts/solana-cherry-hotswap-guard.sh" cherry-list
    echo "cleanup_delete=ok"
    ;;
  *)
    echo "Usage: $0 [--timeline|--prepare-source-ssh|--create-bootstrap|--novote-sync|--forward|--reverse|--cleanup-delete]" >&2
    exit 2
    ;;
esac
