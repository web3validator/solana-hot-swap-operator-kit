#!/usr/bin/env bash
set -euo pipefail

mode="dry-run"
target_host="${TARGET_HOST:-}"
env_file="${HOTSWAP_ENV_FILE:-/etc/solana-hotswap/hotswap.env}"

usage() {
  printf '%s\n' \
    'Usage: scripts/solana-prepare-bidirectional-ssh.sh [--dry-run|--execute] [--target-host USER@HOST]' \
    '' \
    'Prepares dedicated, non-interactive SSH keys for source -> Cherry keydrop and Cherry -> source return handoff.' \
    'With no --target-host it prepares the source key before Cherry bootstrap.' \
    'With --target-host it also creates the target return key and verifies both directions.'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) mode="dry-run" ;;
    --execute) mode="execute" ;;
    --target-host)
      shift
      target_host="${1:?missing value for --target-host}"
      ;;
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

source_host="${SOLANA_SOURCE:?missing SOLANA_SOURCE}"
source_key="${SOURCE_TO_CHERRY_SSH_KEY:-/home/ubuntu/.ssh/solana-cherry-hotswap}"
target_return_key="${TARGET_TO_SOURCE_SSH_KEY:-/home/ubuntu/.ssh/solana-source-return}"
authorized_keys_file="${CHERRY_TARGET_AUTHORIZED_KEYS_FILE:?missing CHERRY_TARGET_AUTHORIZED_KEYS_FILE}"
cherry_key="${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}"
source_control_key="${SOURCE_CONTROL_SSH_KEY:-$cherry_key}"
known_hosts="${CHERRY_KNOWN_HOSTS:-runs/known_hosts}"

ssh_common=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-8}")
source_ssh=(-i "$source_control_key" -o IdentitiesOnly=yes "${ssh_common[@]}")

printf 'mode=%s\nsource_host=%s\nsource_key=%s\ntarget_host=%s\ntarget_return_key=%s\n' \
  "$mode" "$source_host" "$source_key" "${target_host:-<not-yet-created>}" "$target_return_key"

if [ "$mode" != "execute" ]; then
  echo "dry_run=true"
  echo "No SSH keys or authorized_keys files changed."
  exit 0
fi

if [ "${CONFIRM_PREPARE_BIDIRECTIONAL_SSH:-}" != "I_CONFIRM_PREPARE_BIDIRECTIONAL_SSH" ]; then
  echo "BLOCKER: set CONFIRM_PREPARE_BIDIRECTIONAL_SSH=I_CONFIRM_PREPARE_BIDIRECTIONAL_SSH before --execute" >&2
  exit 3
fi

if [ ! -s "$cherry_key" ]; then
  echo "BLOCKER: Cherry SSH private key missing: $cherry_key" >&2
  exit 4
fi

cherry_pub_file="${cherry_key}.pub"
cherry_pub=""
if [ -s "$cherry_pub_file" ]; then
  cherry_pub="$(cat "$cherry_pub_file")"
else
  cherry_pub="ssh-ed25519 $(ssh-keygen -y -f "$cherry_key" | awk '{print $2}') solana-hotswap-cherry"
fi

echo "== prepare source -> Cherry keydrop key =="
ssh "${source_ssh[@]}" "$source_host" "umask 077; install -d -m 0700 /home/ubuntu/.ssh; if [ ! -s '$source_key' ]; then ssh-keygen -q -t ed25519 -N '' -C solana-source-to-cherry -f '$source_key'; fi; test -s '$source_key' -a -s '$source_key.pub'; chmod 0600 '$source_key'; chmod 0644 '$source_key.pub'"
source_pub="$(ssh "${source_ssh[@]}" "$source_host" "cat '$source_key.pub'")"
case "$source_pub" in
  ssh-ed25519\ *) ;;
  *) echo "BLOCKER: source generated an invalid public key" >&2; exit 5 ;;
esac
install -d -m 0700 "$(dirname "$authorized_keys_file")"
touch "$authorized_keys_file"
chmod 0600 "$authorized_keys_file"
grep -qxF "$source_pub" "$authorized_keys_file" || printf '%s\n' "$source_pub" >> "$authorized_keys_file"
grep -qxF "$source_pub" "$authorized_keys_file"
echo "source_to_cherry_keydrop_authorized=true"

echo "== authorize Cherry bootstrap key for return SSH to source =="
printf '%s\n' "$cherry_pub" | ssh "${source_ssh[@]}" "$source_host" 'umask 077; install -d -m 0700 /home/ubuntu/.ssh; touch /home/ubuntu/.ssh/authorized_keys; chmod 0600 /home/ubuntu/.ssh/authorized_keys; IFS= read -r key; grep -qxF "$key" /home/ubuntu/.ssh/authorized_keys || printf "%s\n" "$key" >> /home/ubuntu/.ssh/authorized_keys; grep -qxF "$key" /home/ubuntu/.ssh/authorized_keys'
echo "cherry_bootstrap_key_authorized_on_source=true"

if [ -z "$target_host" ]; then
  echo "bidirectional_ssh_prepare=source-ready"
  exit 0
fi

target_ssh=(-i "$cherry_key" "${ssh_common[@]}" -o UserKnownHostsFile="$known_hosts")

echo "== prepare Cherry -> source return key =="
ssh "${target_ssh[@]}" "$target_host" "umask 077; install -d -m 0700 /home/ubuntu/.ssh; if [ ! -s '$target_return_key' ]; then ssh-keygen -q -t ed25519 -N '' -C solana-cherry-to-source -f '$target_return_key'; fi; test -s '$target_return_key' -a -s '$target_return_key.pub'; chmod 0600 '$target_return_key'; chmod 0644 '$target_return_key.pub'"
target_pub="$(ssh "${target_ssh[@]}" "$target_host" "cat '$target_return_key.pub'")"
case "$target_pub" in
  ssh-ed25519\ *) ;;
  *) echo "BLOCKER: target generated an invalid public key" >&2; exit 6 ;;
esac
printf '%s\n' "$target_pub" | ssh "${source_ssh[@]}" "$source_host" 'umask 077; install -d -m 0700 /home/ubuntu/.ssh; touch /home/ubuntu/.ssh/authorized_keys; chmod 0600 /home/ubuntu/.ssh/authorized_keys; IFS= read -r key; grep -qxF "$key" /home/ubuntu/.ssh/authorized_keys || printf "%s\n" "$key" >> /home/ubuntu/.ssh/authorized_keys; grep -qxF "$key" /home/ubuntu/.ssh/authorized_keys'

echo "== authorize source handoff key for target admin SSH =="
printf '%s\n' "$source_pub" | ssh "${target_ssh[@]}" "$target_host" 'umask 077; install -d -m 0700 /home/ubuntu/.ssh; touch /home/ubuntu/.ssh/authorized_keys; chmod 0600 /home/ubuntu/.ssh/authorized_keys; IFS= read -r key; grep -qxF "$key" /home/ubuntu/.ssh/authorized_keys || printf "%s\n" "$key" >> /home/ubuntu/.ssh/authorized_keys; grep -qxF "$key" /home/ubuntu/.ssh/authorized_keys'

ssh "${target_ssh[@]}" "$target_host" "ssh -i '$target_return_key' -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 '$source_host' true"
ssh "${source_ssh[@]}" "$source_host" "ssh -i '$source_key' -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 'ubuntu@${target_host#*@}' true"
echo "source_to_target_ssh=ok"
echo "target_to_source_ssh=ok"
echo "bidirectional_ssh_prepare=ok"
