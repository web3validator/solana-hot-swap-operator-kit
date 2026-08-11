#!/usr/bin/env bash
set -euo pipefail

incoming_dir="${TARGET_KEYDROP_INCOMING_DIR:-/var/lib/solana-keydrop/incoming}"
validator_user="${TARGET_VALIDATOR_USER:-ubuntu}"
shred_after="${TARGET_KEYDROP_SHRED_AFTER_STAGE:-true}"

required_files=(
  staked-identity.json
  secondary-unstaked-identity-use-for-hot-swap.json
  vote-account-keypair.json
)
ordinary_secondary="${TARGET_SECONDARY_UNSTAKED_IDENTITY:-/mnt/ramdisk/secondary-unstaked-identity.json}"
secondary_link="${TARGET_SECONDARY_IDENTITY_LINK:-/mnt/ramdisk/secondary-identity.json}"

if [ ! -d "$incoming_dir" ]; then
  echo "BLOCKER: keydrop incoming dir not found: $incoming_dir" >&2
  exit 2
fi
if ! id "$validator_user" >/dev/null 2>&1; then
  echo "BLOCKER: validator user not found: $validator_user" >&2
  exit 2
fi

for name in "${required_files[@]}"; do
  path="$incoming_dir/$name"
  if [ ! -s "$path" ]; then
    echo "BLOCKER: missing uploaded keypair: $path" >&2
    exit 3
  fi
  python3 -c 'import json, sys
path = sys.argv[1]
with open(path) as handle:
    data = json.load(handle)
if not isinstance(data, list) or len(data) not in (32, 64):
    raise SystemExit(f"BLOCKER: {path} does not look like a Solana keypair JSON array")
if any(not isinstance(item, int) or item < 0 or item > 255 for item in data):
    raise SystemExit(f"BLOCKER: {path} has non-byte values")' "$path"
done

if [ ! -s "$ordinary_secondary" ]; then
  echo "BLOCKER: target ordinary secondary is missing; run solana-target-prepare-secondary.sh first: $ordinary_secondary" >&2
  exit 4
fi
if [ ! -L "$secondary_link" ] || [ "$(readlink -f "$secondary_link")" != "$(readlink -f "$ordinary_secondary")" ]; then
  echo "BLOCKER: secondary-identity.json must symlink to the target's own ordinary secondary identity" >&2
  exit 4
fi

keypair_pubkey() {
  python3 - "$1" <<'PY'
import json, sys
alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)
if not isinstance(data, list) or len(data) not in (32, 64):
    raise SystemExit("BLOCKER: invalid Solana keypair JSON")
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
staked_pubkey="$(keypair_pubkey "$incoming_dir/staked-identity.json")"
hot_swap_pubkey="$(keypair_pubkey "$incoming_dir/secondary-unstaked-identity-use-for-hot-swap.json")"
if [ "$ordinary_pubkey" = "$staked_pubkey" ] || [ "$ordinary_pubkey" = "$hot_swap_pubkey" ] || [ "$staked_pubkey" = "$hot_swap_pubkey" ]; then
  echo "BLOCKER: target ordinary, staked, and hot-swap secondary identities must be distinct" >&2
  exit 4
fi

ramdisk_dir="$(dirname "$ordinary_secondary")"
install -d -m 0700 -o "$validator_user" -g "$validator_user" "$ramdisk_dir"
for name in "${required_files[@]}"; do
  install -m 0600 -o "$validator_user" -g "$validator_user" "$incoming_dir/$name" "$ramdisk_dir/$name"
done

if [ ! -L "$secondary_link" ] || [ "$(readlink -f "$secondary_link")" != "$(readlink -f "$ordinary_secondary")" ]; then
  echo "BLOCKER: target secondary symlink layout changed during staging" >&2
  exit 5
fi

if [ "$shred_after" = "true" ]; then
  for name in "${required_files[@]}"; do
    if command -v shred >/dev/null 2>&1; then
      shred -u "$incoming_dir/$name"
    else
      rm -f "$incoming_dir/$name"
    fi
  done
fi

find "$ramdisk_dir" -maxdepth 1 -type f -name '*.json' -printf '%f staged\n'
printf 'keydrop_stage=ok\n'
