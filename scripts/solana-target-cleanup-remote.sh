#!/usr/bin/env bash
set -euo pipefail

mode="${1:---execute}"

ramdisk_dir="${TARGET_RAMDISK_DIR:-/mnt/ramdisk}"
ledger_dir="${TARGET_LEDGER_DIR:-/mnt/ledger}"
keydrop_incoming="${TARGET_KEYDROP_INCOMING_DIR:-/var/lib/solana-keydrop/incoming}"

production_material_count() {
  { find /mnt/ramdisk /mnt/ledger /home/ubuntu/keys /home/ubuntu/no-vote /var/lib/solana-keydrop/incoming \
    -maxdepth 4 -type f \( \
      -name 'staked-identity.json' -o \
      -name 'vote-account-keypair.json' -o \
      -name 'secondary-unstaked-identity-use-for-hot-swap.json' -o \
      -name 'tower-*.bin' \
    \) -print 2>/dev/null || true; } | wc -l
}

validator_process_count() {
  { pgrep -af 'fdctl|firedancer|agave-validator|solana-validator' 2>/dev/null || true; } \
    | awk '!/pgrep|solana-target-cleanup-remote/ { count++ } END { print count + 0 }'
}

printf 'production_material_count_before_cleanup=%s\n' "$(production_material_count)"
printf 'validator_process_count_before_cleanup=%s\n' "$(validator_process_count)"
if [ "$mode" = "--preflight" ]; then
  echo "target_cleanup_preflight=ok"
  exit 0
fi
[ "$mode" = "--execute" ] || { echo "Usage: $0 [--preflight|--execute]" >&2; exit 2; }

target_identity=""
for config in /home/ubuntu/solana/config-novote.toml /home/ubuntu/solana/config.toml; do
  [ -r "$config" ] || continue
  fdctl_bin="$(find /home/ubuntu/firedancer/build -type f -name fdctl -perm -0100 2>/dev/null | head -n1 || true)"
  [ -n "$fdctl_bin" ] || continue
  target_identity="$(sudo -u ubuntu "$fdctl_bin" get-identity --config "$config" 2>/dev/null | tail -n1 || true)"
  [ -z "$target_identity" ] || break
done
if [ -z "$target_identity" ]; then
  keygen_bin="$(find /home/ubuntu -type f -name solana-keygen -perm -0100 2>/dev/null | head -n1 || true)"
  if [ -n "$keygen_bin" ] && [ -s "$ramdisk_dir/secondary-unstaked-identity.json" ]; then
    target_identity="$(sudo -u ubuntu "$keygen_bin" pubkey "$ramdisk_dir/secondary-unstaked-identity.json" 2>/dev/null || true)"
  fi
fi
[ -z "$target_identity" ] || echo "target_identity_before_cleanup=$target_identity"

for validator_unit in fire.service fire-novote.service solana.service solana-novote.service sync-monitor.service; do
  systemctl disable --now "$validator_unit" >/dev/null 2>&1 || true
done

wipe_file() {
  [ -e "$1" ] || return 0
  if [ -f "$1" ] && command -v shred >/dev/null 2>&1; then
    shred -u "$1"
  else
    rm -f "$1"
  fi
}

for path in \
  "$ramdisk_dir/staked-identity.json" \
  "$ramdisk_dir/vote-account-keypair.json" \
  "$ramdisk_dir/secondary-unstaked-identity-use-for-hot-swap.json" \
  "$ramdisk_dir/secondary-identity.json" \
  "$ramdisk_dir/secondary-unstaked-identity.json"; do
  wipe_file "$path"
done

for dir in \
  /home/ubuntu/keys \
  /home/ubuntu/no-vote \
  /root/.ssh-secrets; do
  [ -d "$dir" ] || continue
  find "$dir" -maxdepth 2 -type f \( \
    -name '*identity*.json' -o \
    -name '*vote*.json' -o \
    -name '*voter*.json' -o \
    -name 'cherry-bootstrap-key' \
  \) -print0 | while IFS= read -r -d '' path; do wipe_file "$path"; done
done

if [ -d "$keydrop_incoming" ]; then
  find "$keydrop_incoming" -maxdepth 1 -type f -print0 | while IFS= read -r -d '' path; do wipe_file "$path"; done
fi
if [ -d "$ledger_dir" ]; then
  find "$ledger_dir" -maxdepth 1 -type f -name 'tower*' -print0 | while IFS= read -r -d '' path; do wipe_file "$path"; done
fi

if pgrep -af 'fdctl|firedancer|agave-validator|solana-validator' | grep -vE 'pgrep|solana-target-cleanup-remote' >/dev/null; then
  echo "BLOCKER: validator-like process remains after cleanup" >&2
  exit 2
fi
if find /mnt/ramdisk /mnt/ledger /home/ubuntu/keys /home/ubuntu/no-vote /var/lib/solana-keydrop/incoming /root/.ssh-secrets \
  -maxdepth 4 -type f \( -name '*identity*.json' -o -name '*vote*.json' -o -name '*voter*.json' -o -name 'tower-*.bin' -o -name 'cherry-bootstrap-key' \) \
  -print -quit 2>/dev/null | grep -q .; then
  echo "BLOCKER: key/tower material remains after cleanup" >&2
  exit 3
fi
echo "target_key_material_absent=true"
echo "target_validator_processes_absent=true"
echo "target_cleanup=ok"
