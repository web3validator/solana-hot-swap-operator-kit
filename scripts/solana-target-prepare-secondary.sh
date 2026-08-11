#!/usr/bin/env bash
set -euo pipefail

mode="dry-run"

usage() {
  printf '%s\n' \
    'Usage: scripts/solana-target-prepare-secondary.sh [--dry-run] [--execute]' \
    '' \
    'Creates the target-only ordinary unstaked identity in the canonical ramdisk path,' \
    'makes secondary-identity.json a symlink to it, and points config.toml at the canonical path.' \
    'It never copies the source ordinary secondary identity and never stages staked/vote keys.' \
    '' \
    'Execute gate:' \
    '  CONFIRM_TARGET_SECONDARY_LAYOUT=I_CONFIRM_TARGET_SECONDARY_LAYOUT scripts/solana-target-prepare-secondary.sh --execute'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) mode="dry-run" ;;
    --execute) mode="execute" ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

validator_user="${TARGET_VALIDATOR_USER:-ubuntu}"
validator_client="${TARGET_VALIDATOR_CLIENT:-$(cat /etc/solana-validator-client 2>/dev/null || true)}"
ramdisk_dir="${TARGET_RAMDISK_DIR:-/mnt/ramdisk}"
ordinary_secondary="${TARGET_SECONDARY_UNSTAKED_IDENTITY:-$ramdisk_dir/secondary-unstaked-identity.json}"
secondary_link="${TARGET_SECONDARY_IDENTITY_LINK:-$ramdisk_dir/secondary-identity.json}"
hot_swap_secondary="${TARGET_HOT_SWAP_SECONDARY_IDENTITY:-$ramdisk_dir/secondary-unstaked-identity-use-for-hot-swap.json}"
staked_identity="${TARGET_STAKED_IDENTITY:-$ramdisk_dir/staked-identity.json}"
config_path="${TARGET_FIREDANCER_CONFIG:-/home/$validator_user/solana/config.toml}"
jito_unit="${TARGET_JITO_UNIT:-/etc/systemd/system/solana.service}"

if ! id "$validator_user" >/dev/null 2>&1; then
  echo "BLOCKER: validator user does not exist: $validator_user" >&2
  exit 3
fi
case "$validator_client" in
  firedancer)
    [ -f "$config_path" ] || { echo "BLOCKER: Firedancer config is missing: $config_path" >&2; exit 3; }
    ;;
  jito)
    [ -f "$jito_unit" ] || { echo "BLOCKER: Jito unit is missing: $jito_unit" >&2; exit 3; }
    ;;
  *) echo "BLOCKER: unsupported target validator client: $validator_client" >&2; exit 3 ;;
esac
if [ -e "$secondary_link" ] && [ ! -L "$secondary_link" ]; then
  echo "BLOCKER: secondary identity compatibility path is not a symlink: $secondary_link" >&2
  exit 3
fi

validator_home="$(getent passwd "$validator_user" | cut -d: -f6)"
keygen="${SOLANA_KEYGEN:-$validator_home/.local/share/solana/install/active_release/bin/solana-keygen}"
if [ ! -x "$keygen" ]; then
  echo "BLOCKER: solana-keygen is not executable: $keygen" >&2
  exit 3
fi

printf 'mode=%s\n' "$mode"
printf 'validator_user=%s\n' "$validator_user"
printf 'validator_client=%s\n' "$validator_client"
printf 'ordinary_secondary=%s\n' "$ordinary_secondary"
printf 'secondary_link=%s\n' "$secondary_link"
printf 'hot_swap_secondary=%s\n' "$hot_swap_secondary"
printf 'config_path=%s\n' "$config_path"

if [ "$mode" = "dry-run" ]; then
  echo "dry_run=true"
  echo "No keypair or symlink changed."
  exit 0
fi
if [ "${CONFIRM_TARGET_SECONDARY_LAYOUT:-}" != "I_CONFIRM_TARGET_SECONDARY_LAYOUT" ]; then
  echo "BLOCKER: set CONFIRM_TARGET_SECONDARY_LAYOUT=I_CONFIRM_TARGET_SECONDARY_LAYOUT before --execute" >&2
  exit 4
fi

install -d -m 0700 -o "$validator_user" -g "$validator_user" "$ramdisk_dir"
if [ ! -s "$ordinary_secondary" ]; then
  tmp_key="$(mktemp "$ramdisk_dir/.secondary-unstaked-identity.XXXXXX")"
  cleanup() { rm -f "$tmp_key"; }
  trap cleanup EXIT
  chown "$validator_user:$validator_user" "$tmp_key"
  chmod 0600 "$tmp_key"
  rm -f "$tmp_key"
  sudo -u "$validator_user" "$keygen" new --no-bip39-passphrase --silent --force --outfile "$tmp_key"
  chmod 0600 "$tmp_key"
  chown "$validator_user:$validator_user" "$tmp_key"
  mv "$tmp_key" "$ordinary_secondary"
  trap - EXIT
  echo "target_ordinary_secondary_generated=true"
else
  chmod 0600 "$ordinary_secondary"
  chown "$validator_user:$validator_user" "$ordinary_secondary"
  echo "target_ordinary_secondary_preserved=true"
fi

ln -sfn "$(basename "$ordinary_secondary")" "$secondary_link"
chown -h "$validator_user:$validator_user" "$secondary_link"

if [ "$validator_client" = "firedancer" ]; then
python3 - "$config_path" "$ordinary_secondary" <<'PY'
import sys

path, identity_path = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as handle:
    lines = handle.readlines()

found = False
out = []
for line in lines:
    if line.lstrip().startswith("identity_path") and "=" in line:
        indent = line[: len(line) - len(line.lstrip())]
        out.append(f'{indent}identity_path = "{identity_path}"\n')
        found = True
    else:
        out.append(line)
if not found:
    raise SystemExit("BLOCKER: identity_path is missing from Firedancer config")

with open(path, "w", encoding="utf-8") as handle:
    handle.writelines(out)
PY
else
  grep -q -- "--identity $secondary_link" "$jito_unit" || {
    echo "BLOCKER: Jito unit identity must use the canonical ramdisk symlink: $secondary_link" >&2
    exit 5
  }
fi

keypair_pubkey() {
  python3 - "$1" <<'PY'
import json, sys
alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
if not isinstance(data, list) or len(data) not in (32, 64):
    raise SystemExit("BLOCKER: invalid Solana keypair JSON")
if any(not isinstance(value, int) or value < 0 or value > 255 for value in data):
    raise SystemExit("BLOCKER: invalid byte in Solana keypair JSON")
raw = bytes(data[-32:])
number = int.from_bytes(raw, "big")
encoded = ""
while number:
    number, remainder = divmod(number, 58)
    encoded = alphabet[remainder] + encoded
padding = len(raw) - len(raw.lstrip(b"\0"))
print("1" * padding + (encoded or "1"))
PY
}

ordinary_pubkey="$(keypair_pubkey "$ordinary_secondary")"
for other in "$hot_swap_secondary" "$staked_identity"; do
  if [ -s "$other" ] && [ "$ordinary_pubkey" = "$(keypair_pubkey "$other")" ]; then
    echo "BLOCKER: target ordinary secondary duplicates another staged identity: $other" >&2
    exit 5
  fi
done

if [ ! -L "$secondary_link" ] || [ "$(readlink -f "$secondary_link")" != "$(readlink -f "$ordinary_secondary")" ]; then
  echo "BLOCKER: failed to enforce secondary identity symlink layout" >&2
  exit 5
fi
if [ "$validator_client" = "firedancer" ]; then
  configured_identity="$(awk -F'"' '/^[[:space:]]*identity_path[[:space:]]*=/{print $2; exit}' "$config_path")"
  if [ "$configured_identity" != "$ordinary_secondary" ]; then
    echo "BLOCKER: Firedancer config identity_path does not use the canonical target ordinary secondary" >&2
    exit 5
  fi
fi

printf 'target_ordinary_secondary_pubkey=%s\n' "$ordinary_pubkey"
echo "secondary_identity_symlink=ok"
echo "target_secondary_layout=ok"
