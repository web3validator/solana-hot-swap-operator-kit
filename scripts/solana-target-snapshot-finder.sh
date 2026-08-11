#!/usr/bin/env bash
# solana-target-snapshot-finder.sh — pre-populate the cherry target's snapshot directory
# via snapshot-finder, BEFORE the no-vote validator starts catching up.
#
# Why: agave's built-in bootstrap ("Searching for an RPC service ... No snapshots available")
# is slow/flaky on mainnet. snapshot-finder scans RPCs and pulls a fresh snapshot fast.
# This helper also:
#   - puts snapshots on a DEDICATED unmounted NVMe when one is free (separate I/O from
#     accounts/ledger), mounting it at a real /mnt/snapshots (agave rejects a symlink);
#   - STOPS the no-vote validator first so agave does not double-download in parallel;
#   - installs snapshot-finder on the target by relaying the operator copy from the source.
#
# Runs on the orchestrator; acts on the target over SSH. The caller starts the validator
# afterwards (e.g. solana-target-novote-sync.sh --execute --start --wait-sync).
set -euo pipefail

ENV_FILE="${HOTSWAP_ENV_FILE:-/etc/solana-hotswap/hotswap.env}"
[ -r "$ENV_FILE" ] && { set -a; . "$ENV_FILE"; set +a; }
: "${CHERRY_SSH_KEY:?missing CHERRY_SSH_KEY}"
SOURCE_HOST="${SOLANA_SOURCE:?missing SOLANA_SOURCE (to relay snapshot-finder)}"
TARGET_USER="${CHERRY_TARGET_SSH_USER:-root}"
NOVOTE_SERVICE="${TARGET_NOVOTE_SERVICE:-solana-novote.service}"
MIN_GB="${SNAPSHOT_DEDICATED_MIN_GB:-500}"
RUN_DIR="${HOTSWAP_RUN_DIR:-/opt/solana-hot-swap-operator-kit/runs/cherry-attempts}"

# Resolve target IP from env or the latest cherry state file.
if [ -z "${SERVER_IP:-}" ]; then
  sf=$(ls -t "$RUN_DIR"/cherry-create-*.env 2>/dev/null | head -1)
  [ -n "$sf" ] && SERVER_IP=$(. "$sf"; echo "${SERVER_IP:-}")
fi
: "${SERVER_IP:?SERVER_IP not set and no cherry state file found}"

ssh_t() { ssh -i "$CHERRY_SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
  -o ConnectTimeout="${SSH_CONNECT_TIMEOUT:-10}" "$TARGET_USER@$SERVER_IP" "$@"; }

echo "== snapshot-finder for target $SERVER_IP =="

# 1. Ensure snapshot-finder is present on the target (relay operator copy from source).
if ! ssh_t 'test -x /root/solana-snapshot-finder/venv/bin/python' 2>/dev/null; then
  echo "installing snapshot-finder (relay from $SOURCE_HOST)"
  ssh -i "${SOLANA_SSH_KEY:?missing SOLANA_SSH_KEY}" -o BatchMode=yes -o ConnectTimeout=10 "$SOURCE_HOST" \
    'cd ~ && tar czf - --exclude=solana-snapshot-finder/venv --exclude=solana-snapshot-finder/.git solana-snapshot-finder' \
    | ssh_t 'rm -rf /root/solana-snapshot-finder && tar xzf - -C /root/'
  ssh_t 'export DEBIAN_FRONTEND=noninteractive; apt-get install -y -qq python3-venv >/dev/null 2>&1 || true; cd /root/solana-snapshot-finder && python3 -m venv venv && ./venv/bin/pip install -q -r requirements.txt'
fi

# 2. On the target: dedicated disk (best effort) -> stop validators -> run finder -> chown.
# Runs BEFORE the no-vote unit is (re)generated, so it repoints the BASE solana.service that
# solana-target-novote-remote.sh copies from — the path then survives every unit regeneration.
ssh_t "NOVOTE_SERVICE='$NOVOTE_SERVICE' MIN_GB='$MIN_GB' bash -s" <<'REMOTE'
set -e
base_unit="/etc/systemd/system/solana.service"   # source novote-remote.sh copies from
# --- best-effort dedicated snapshot disk ---
if ! mountpoint -q /mnt/snapshots; then
  disk=""; gb=0
  for d in $(lsblk -dnp -o NAME,TYPE | awk '$2=="disk"{print $1}'); do
    used=$(lsblk -nr "$d" -o MOUNTPOINT | grep -c . || true)
    sz=$(lsblk -dnb -o SIZE "$d"); g=$((sz/1024/1024/1024))
    if [ "${used:-0}" -eq 0 ] && [ "$g" -ge "$MIN_GB" ]; then disk="$d"; gb="$g"; break; fi
  done
  if [ -n "$disk" ]; then
    echo "dedicated snapshot disk: $disk (${gb}G)"
    mkfs.ext4 -q -F -L snapshots "$disk"
    [ -L /mnt/snapshots ] && rm -f /mnt/snapshots || true
    mkdir -p /mnt/snapshots
    mount "$disk" /mnt/snapshots
    U=$(blkid -s UUID -o value "$disk")
    grep -q /mnt/snapshots /etc/fstab || echo "UUID=$U /mnt/snapshots ext4 defaults,noatime 0 2" >> /etc/fstab
    # repoint the BASE unit so every regenerated no-vote unit inherits /mnt/snapshots
    sed -i 's#--snapshots /mnt/accounts/snaps#--snapshots /mnt/snapshots#' "$base_unit" 2>/dev/null || true
    systemctl daemon-reload
  else
    echo "no free disk >= ${MIN_GB}G; snapshots stay on the configured path"
  fi
fi
snaps=$(grep -oE -- '--snapshots [^ ]+' "$base_unit" 2>/dev/null | awk '{print $2}')
[ -n "$snaps" ] || snaps=/mnt/accounts/snaps
mkdir -p "$snaps"; chown ubuntu:ubuntu "$snaps"
echo "snapshot_path=$snaps"
# --- stop BOTH validators + stale downloads so agave does not double-download in parallel ---
systemctl stop "$NOVOTE_SERVICE" solana.service 2>/dev/null || true
pkill -9 -f snapshot-finder.py 2>/dev/null || true
pkill -9 -f 'wget.*snapshot' 2>/dev/null || true
sleep 2
rm -f "$snaps"/tmp-* 2>/dev/null || true
# --- run finder (foreground; caller starts the validator afterwards) ---
cd /root/solana-snapshot-finder
./venv/bin/python snapshot-finder.py --snapshot_path "$snaps" --with_private_rpc --num_of_retries 100
chown -R ubuntu:ubuntu "$snaps"
echo "SNAPSHOT_READY path=$snaps"
REMOTE
echo "== snapshot-finder done =="
