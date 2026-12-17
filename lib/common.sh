# shellcheck shell=bash
# Shared helpers for the hs-* commands. Sourced, never executed.

set -euo pipefail

HS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ------------------------------------------------------------------ output

if [ -t 1 ]; then
    RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; DIM=$'\033[2m'; RST=$'\033[0m'
else
    RED=""; GRN=""; YEL=""; DIM=""; RST=""
fi
FAILURES=0
log()  { printf '%s\n' "$*"; }
say()  { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
ok()   { printf '  %sPASS%s  %s\n' "$GRN" "$RST" "$*"; }
bad()  { printf '  %sFAIL%s  %s\n' "$RED" "$RST" "$*"; FAILURES=$((FAILURES + 1)); }
warn() { printf '  %sWARN%s  %s\n' "$YEL" "$RST" "$*"; }
step() { printf '\n%s== %s%s\n' "$DIM" "$*" "$RST"; }
die()  { printf '%serror:%s %s\n' "$RED" "$RST" "$*" >&2; exit 1; }
ts()   { date -u +%H:%M:%S.%3N; }

# Ask for an exact word unless --yes was given (ASSUME_YES=1).
confirm() {   # confirm <word> <prompt>
    [ "${ASSUME_YES:-0}" = 1 ] && return 0
    local answer
    printf '%s\nType %s%s%s to continue: ' "$2" "$YEL" "$1" "$RST"
    read -r answer
    [ "$answer" = "$1" ] || die "aborted"
}

# Print the usage block at the top of the calling script (lines starting "# ").
usage() { sed -n '3,/^$/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^$/d'; exit "${1:-0}"; }

# ------------------------------------------------------------------ config

# hotswap.env: $HOTSWAP_ENV, else ./hotswap.env, else /etc/solana-hotswap/hotswap.env.
load_config() {
    local f="${HOTSWAP_ENV:-}"
    if [ -z "$f" ]; then
        for c in "$PWD/hotswap.env" "$HS_ROOT/hotswap.env" /etc/solana-hotswap/hotswap.env; do
            [ -r "$c" ] && { f="$c"; break; }
        done
    fi
    [ -n "$f" ] && [ -r "$f" ] || die "no config: copy hotswap.env.example to hotswap.env (or set HOTSWAP_ENV)"
    # Variables already exported by the caller win over the file (one-off overrides:
    # CHERRY_REGIONS=DE-Frankfurt hs spare provision).
    local saved; saved="$(export -p | sed -n "s/^declare -x /declare -gx /p")"
    set -a
    # shellcheck disable=SC1090
    . "$f"
    set +a
    eval "$saved"
    HOTSWAP_ENV="$f"

    # Defaults for everything optional.
    : "${CLUSTER_URL:=https://api.mainnet-beta.solana.com}"
    : "${STAKED_KEY:=/mnt/ramdisk/staked-identity.json}"
    : "${UNSTAKED_KEY:=/mnt/ramdisk/secondary-identity.json}"
    : "${KEY_DIR:=/mnt/ramdisk}"
    : "${AGAVE_BIN:=/home/ubuntu/jito-solana/bin}"
    : "${VALIDATOR_SERVICE:=solana}"
    : "${STATE_DIR:=$HOME/.local/state/solana-hotswap}"
    : "${ARTIFACTS_DIR:=$HOME/solana-hotswap-artifacts}"
    : "${SSH_KEY:=}"
    mkdir -p "$STATE_DIR"
    : "${PARK_DIR:=$KEY_DIR/park-main}"
    SPARE_STATE="$STATE_DIR/spare.env"
    # shellcheck disable=SC1090
    [ -r "$SPARE_STATE" ] && . "$SPARE_STATE"
    : "${SPARE_ID:=}" "${SPARE_IP:=}" "${SPARE_REGION:=}"
    : "${SPARE_USER:=ubuntu}"
    SPARE="${SPARE_IP:+$SPARE_USER@$SPARE_IP}"
}

need() { local v; for v in "$@"; do [ -n "${!v:-}" ] || die "$v is not set in $HOTSWAP_ENV"; done; }

# Record / forget the current spare (written by hs-spare, read by everything).
save_spare() {   # save_spare <id> <ip> [region]
    ( umask 077; printf 'SPARE_ID=%s\nSPARE_IP=%s\nSPARE_REGION=%s\n' "$1" "$2" "${3:-}" > "$SPARE_STATE" )
    SPARE_ID="$1"; SPARE_IP="$2"; SPARE_REGION="${3:-}"; SPARE="$SPARE_USER@$SPARE_IP"
}
forget_spare() { rm -f "$SPARE_STATE"; SPARE_ID=""; SPARE_IP=""; SPARE_REGION=""; SPARE=""; }

# ------------------------------------------------------------------ ssh

# One multiplexed connection per host: each remote step costs one round trip,
# and the spare's `ufw limit 22/tcp` (6 new connections / 30 s) is never hit.
HS_CM="$(mktemp -d /tmp/hs-cm.XXXXXX)"
_hs_cleanup() {
    local s
    for s in "$HS_CM"/*; do
        [ -S "$s" ] && ssh -o ControlPath="$s" -O exit dummy 2>/dev/null || true
    done
    rm -rf "$HS_CM"
}
trap _hs_cleanup EXIT
ssh_opts() {
    local o=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=5 -o ServerAliveCountMax=6
             -o ControlMaster=auto -o "ControlPath=$HS_CM/%r@%h:%p" -o ControlPersist=600)
    [ -n "${SSH_KEY:-}" ] && o+=(-i "$SSH_KEY")
    printf '%s\n' "${o[@]}"
}
mapfile -t HS_SSH_OPTS < <(ssh_opts)
on() {   # on <user@host> <command...>   (command string runs in the remote shell)
    local h="$1"; shift
    ssh "${HS_SSH_OPTS[@]}" "$h" "$*"
}
host_ip() { printf '%s' "${1#*@}"; }

# A freshly installed server presents a new host key on a reused IP; drop the old one.
forget_host_key() { ssh-keygen -R "$1" >/dev/null 2>&1 || true; }

# ------------------------------------------------------------------ cluster

solana_cli() {
    local s; s="$(command -v solana || echo "$HOME/.local/share/solana/install/active_release/bin/solana")"
    [ -x "$s" ] || die "the solana CLI is needed on this host (sh -c \"\$(curl -sSfL https://release.anza.xyz/stable/install)\")"
    "$s" -u "$CLUSTER_URL" "$@"
}

rpc() {   # rpc <method> [json-params]
    curl -sS -m 20 "$CLUSTER_URL" -H 'Content-Type: application/json' \
        -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":${2:-[]}}"
}
cluster_slot() { rpc getSlot '[{"commitment":"processed"}]' | jq -r '.result // empty'; }

# "delinquent lastVote root stakeLamports voteAccount" for an identity, or MISSING.
validator_line() {
    solana_cli validators --output json-compact 2>/dev/null | jq -r --arg k "$1" '
        [.validators[] | select(.identityPubkey == $k)] |
        if length == 0 then "MISSING"
        else .[0] | "\(.delinquent) \(.lastVote) \(.rootSlot) \(.activatedStake // 0) \(.voteAccountPubkey)" end' \
        2>/dev/null || echo MISSING
}

delinquent_stake_pct() {
    solana_cli validators --output json-compact 2>/dev/null | jq -r '
        ([.validators[].activatedStake] | add) as $t |
        ([.validators[] | select(.delinquent) | .activatedStake] | add // 0) as $d |
        ($d * 10000 / $t | floor) / 100'
}

# Slots until <identity>'s next leader slot (999999 if none this epoch).
next_leader_gap() {
    local e cur start
    e="$(rpc getEpochInfo)" || { echo 999999; return; }
    cur="$(jq -r .result.absoluteSlot <<<"$e")"; start=$(( cur - $(jq -r .result.slotIndex <<<"$e") ))
    rpc getLeaderSchedule "[null,{\"identity\":\"$1\"}]" | jq -r --arg k "$1" --argjson cur "$cur" --argjson st "$start" '
        [(.result[$k] // [])[] | . + $st | select(. >= $cur) | . - $cur] | (min // 999999)' 2>/dev/null || echo 999999
}

# Identity a host advertises in gossip (by IP), and the IP an identity is at.
gossip_dump() { solana_cli gossip 2>/dev/null || true; }
gossip_id_at() { awk -v ip="$2" '$1==ip && !f {print $3; f=1}' <<<"$1"; }
gossip_ip_of() { awk -v k="$2" '$3==k && !f {print $1; f=1}' <<<"$1"; }

# ------------------------------------------------------------------ validator host

# The validator unit's ExecStart argument value, e.g. unit_arg <host> --ledger
unit_arg() {
    on "$1" "systemctl show $VALIDATOR_SERVICE -p ExecStart --value | grep -oE -- '$2 [^ ;]+' | head -1 | cut -d' ' -f2"
}

# Local processed slot of a host's validator (empty if RPC is not up yet).
host_slot() {
    on "$1" "curl -s -m3 http://127.0.0.1:${2:-8899} -H 'Content-Type: application/json' \
        -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getSlot\",\"params\":[{\"commitment\":\"processed\"}]}' \
        | grep -oE '\"result\":[0-9]+' | cut -d: -f2" 2>/dev/null || true
}

# Wait until a host's validator is within <lag> slots of the cluster.
wait_caught_up() {   # wait_caught_up <host> [max-lag=50] [timeout-sec=5400]
    local h="$1" max="${2:-50}" limit="${3:-5400}" t0 now node clu state
    t0=$(date +%s)
    while :; do
        now=$(( $(date +%s) - t0 ))
        [ "$now" -le "$limit" ] || die "$h did not catch up within $limit s"
        state="$(on "$h" "systemctl is-active $VALIDATOR_SERVICE" 2>/dev/null || echo unknown)"
        node="$(host_slot "$h")"; clu="$(cluster_slot || true)"
        if [ -n "$node" ] && [ -n "$clu" ]; then
            printf '[%s] +%5ss  %s  slot %s / %s  lag %s\n' "$(date -u +%H:%M:%S)" "$now" "$state" "$node" "$clu" "$((clu - node))"
            [ $((clu - node)) -lt "$max" ] && return 0
        else
            printf '[%s] +%5ss  %s  %s\n' "$(date -u +%H:%M:%S)" "$now" "$state" \
                "$(on "$h" "grep -aoE 'downloaded [0-9]+ bytes [0-9.]+%|Loading bank from snapshot|Processing ledger from slot [0-9]+|Downloading snapshot[^,]*' \
                    \$(systemctl show $VALIDATOR_SERVICE -p ExecStart --value | grep -oE -- '--log [^ ;]+' | cut -d' ' -f2) 2>/dev/null | tail -1" 2>/dev/null || true)"
        fi
        sleep 20
    done
}
