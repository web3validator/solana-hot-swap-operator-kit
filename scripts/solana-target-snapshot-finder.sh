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
SOURCE_HOST="${SOLANA_SOURCE:-}"          # only used as a fallback finder source
SNAPSHOT_FINDER_REPO="${SNAPSHOT_FINDER_REPO:-https://github.com/web3validator/solana-snapshot-finder.git}"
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

# 1. Ensure snapshot-finder is present on the target. Clone the public fork directly on the
#    target (it has outbound internet) — this avoids any SSH-to-source dependency, because the
#    source control key is default-deny until the swap window (Phase 2).
if ! ssh_t 'test -x /root/solana-snapshot-finder/venv/bin/python' 2>/dev/null; then
  echo "installing snapshot-finder (clone $SNAPSHOT_FINDER_REPO)"
  ssh_t "export DEBIAN_FRONTEND=noninteractive
    apt-get install -y -qq python3-venv git >/dev/null 2>&1 || true
    rm -rf /root/solana-snapshot-finder
    git clone -q '$SNAPSHOT_FINDER_REPO' /root/solana-snapshot-finder
    cd /root/solana-snapshot-finder && python3 -m venv venv && ./venv/bin/pip install -q -r requirements.txt"
fi

# 2. On the target: dedicated disk (best effort) -> stop validators -> run finder -> chown.
# Runs BEFORE the no-vote unit is (re)generated, so it repoints the BASE solana.service that
# solana-target-novote-remote.sh copies from — the path then survives every unit regeneration.
ssh_t "NOVOTE_SERVICE='$NOVOTE_SERVICE' MIN_GB='$MIN_GB' \
  SNAPSHOT_FINDER_TIMEOUT='${SNAPSHOT_FINDER_TIMEOUT:-600}' \
  SNAPSHOT_MAX_AGE_SLOTS='${SNAPSHOT_MAX_AGE_SLOTS:-25000}' \
  SNAPSHOT_MIN_SPEED_MB='${SNAPSHOT_MIN_SPEED_MB:-80}' \
  SNAPSHOT_IP_BLACKLIST='${SNAPSHOT_IP_BLACKLIST:-}' bash -s" <<'REMOTE'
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
# --- run finder with a HARD time budget; if it can't deliver a snapshot in time, bail so the
#     caller starts the validator with agave's built-in snapshot search instead (do not spin
#     forever on flaky public RPCs). Default budget: 600s (10 min). ---
cd /root/solana-snapshot-finder
rc=0
timeout "${SNAPSHOT_FINDER_TIMEOUT:-600}" ./venv/bin/python snapshot-finder.py \
  --snapshot_path "$snaps" --with_private_rpc --num_of_retries 100 \
  --max_snapshot_age "${SNAPSHOT_MAX_AGE_SLOTS:-25000}" \
  --min_download_speed "${SNAPSHOT_MIN_SPEED_MB:-80}" \
  ${SNAPSHOT_IP_BLACKLIST:+--ip_blacklist "$SNAPSHOT_IP_BLACKLIST"} || rc=$?
pkill -9 -f 'wget.*snapshot' 2>/dev/null || true
if ls "$snaps"/snapshot-*.tar.zst >/dev/null 2>&1; then
  chown -R ubuntu:ubuntu "$snaps"
  echo "SNAPSHOT_READY path=$snaps"
else
  rm -f "$snaps"/tmp-* 2>/dev/null || true
  echo "SNAPSHOT_FINDER_NO_RESULT rc=$rc (timeout/no snapshot in budget) -> agave-native fallback"
  exit 3
fi
REMOTE
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "== snapshot-finder gave up (rc=$rc); caller falls back to agave built-in snapshot search =="
  exit "$rc"
fi
echo "== snapshot-finder done =="
