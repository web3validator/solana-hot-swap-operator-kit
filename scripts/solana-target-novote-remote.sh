#!/usr/bin/env bash
set -euo pipefail

mode="${1:---verify}"
validator_user="${TARGET_VALIDATOR_USER:-ubuntu}"
validator_client="${TARGET_VALIDATOR_CLIENT:-$(cat /etc/solana-validator-client 2>/dev/null || true)}"
ramdisk_dir="${TARGET_RAMDISK_DIR:-/mnt/ramdisk}"
ordinary_secondary="${TARGET_SECONDARY_UNSTAKED_IDENTITY:-$ramdisk_dir/secondary-unstaked-identity.json}"
secondary_link="${TARGET_SECONDARY_IDENTITY_LINK:-$ramdisk_dir/secondary-identity.json}"
config="${TARGET_FIREDANCER_CONFIG:-/home/$validator_user/solana/config.toml}"
novote_config="${TARGET_NOVOTE_CONFIG:-/home/$validator_user/solana/config-novote.toml}"
fdctl="${TARGET_FDCTL:-/home/$validator_user/firedancer/build/native/gcc/bin/fdctl}"
jito_validator="${TARGET_JITO_VALIDATOR:-/home/$validator_user/jito-solana/bin/agave-validator}"
jito_unit="${TARGET_JITO_UNIT:-/etc/systemd/system/solana.service}"
if [ "$validator_client" = "jito" ]; then
  service="${TARGET_NOVOTE_SERVICE:-solana-novote.service}"
  production_service="solana.service"
else
  service="${TARGET_NOVOTE_SERVICE:-fire-novote.service}"
  production_service="fire.service"
fi
unit="/etc/systemd/system/$service"
keydrop_incoming="${TARGET_KEYDROP_INCOMING_DIR:-/var/lib/solana-keydrop/incoming}"

block() {
  echo "BLOCKER: $*" >&2
  exit 2
}

[ -n "$validator_client" ] || block "validator client marker is missing; refusing to assume Firedancer"

verify_no_production_material() {
  local path
  for path in \
    "$ramdisk_dir/staked-identity.json" \
    "$ramdisk_dir/secondary-unstaked-identity-use-for-hot-swap.json" \
    "$ramdisk_dir/vote-account-keypair.json" \
    "/home/$validator_user/keys/staked-identity.json" \
    "/home/$validator_user/keys/secondary-unstaked-identity-use-for-hot-swap.json" \
    "/home/$validator_user/keys/vote-account-keypair.json"; do
    [ ! -e "$path" ] || block "production material must be absent during no-vote sync: $path"
  done
  if [ -d "$keydrop_incoming" ] && find "$keydrop_incoming" -maxdepth 1 -type f \( -name 'staked-identity.json' -o -name 'secondary-unstaked-identity-use-for-hot-swap.json' -o -name 'vote-account-keypair.json' \) -print -quit | grep -q .; then
    block "production material is present in keydrop incoming during no-vote sync"
  fi
  echo "novote_production_material_absent=true"
}

verify_layout() {
  [ -s "$ordinary_secondary" ] || block "target ordinary secondary is missing: $ordinary_secondary"
  [ -L "$secondary_link" ] || block "target secondary link is missing: $secondary_link"
  [ "$(readlink -f "$secondary_link")" = "$(readlink -f "$ordinary_secondary")" ] || block "secondary-identity.json does not point to target ordinary secondary"
  case "$validator_client" in
    firedancer)
      [ -r "$config" ] || block "Firedancer config is missing: $config"
      [ -x "$fdctl" ] || block "fdctl is missing: $fdctl"
      ;;
    jito)
      [ -x "$jito_validator" ] || block "agave-validator is missing: $jito_validator"
      [ -r "$jito_unit" ] || block "Jito production unit is missing: $jito_unit"
      grep -q -- '--bam-url http://.*\.mainnet\.bam\.jito\.wtf' "$jito_unit" || block "Jito production unit has no mainnet BAM URL"
      ;;
    *) block "unsupported validator client: $validator_client" ;;
  esac
  echo "novote_validator_client=$validator_client"
  echo "novote_secondary_layout=ok"
}

write_novote_config() {
  python3 - "$config" "$novote_config" "$ordinary_secondary" <<'PY'
import pathlib
import sys

source = pathlib.Path(sys.argv[1])
target = pathlib.Path(sys.argv[2])
identity = sys.argv[3]
replacements = {
    "identity_path": f'"{identity}"',
    "vote_account_path": '""',
    "authorized_voter_paths": "[]",
}
seen = set()
output = []
for line in source.read_text(encoding="utf-8").splitlines(keepends=True):
    stripped = line.lstrip()
    key = stripped.split("=", 1)[0].strip() if "=" in stripped else ""
    if key in replacements:
        indent = line[: len(line) - len(stripped)]
        newline = "\n" if line.endswith("\n") else ""
        output.append(f"{indent}{key} = {replacements[key]}{newline}")
        seen.add(key)
    else:
        output.append(line)
missing = sorted(set(replacements) - seen)
if missing:
    raise SystemExit("BLOCKER: Firedancer config is missing required no-vote fields: " + ", ".join(missing))
target.write_text("".join(output), encoding="utf-8")
PY
  chown "$validator_user:$validator_user" "$novote_config"
  chmod 0600 "$novote_config"
  grep -Eq '^[[:space:]]*identity_path[[:space:]]*=[[:space:]]*"/mnt/ramdisk/secondary-unstaked-identity.json"' "$novote_config" || block "no-vote identity_path is wrong"
  grep -Eq '^[[:space:]]*vote_account_path[[:space:]]*=[[:space:]]*""' "$novote_config" || block "no-vote vote_account_path is not empty"
  grep -Eq '^[[:space:]]*authorized_voter_paths[[:space:]]*=[[:space:]]*\[\]' "$novote_config" || block "no-vote authorized_voter_paths is not empty"
  echo "novote_config=ok"
}

write_unit() {
  if [ "$validator_client" = "jito" ]; then
    awk -v identity="$ordinary_secondary" '
      /^Description=/ { print "Description=Jito-Solana BAM no-vote sync using target-only ordinary secondary identity"; print "Conflicts=solana.service"; next }
      /^Conflicts=/ { next }
      /--no-voting/ { next }
      /--identity / { sub(/--identity [^[:space:]\\]+/, "--identity " identity); print; print "  --no-voting \\"; next }
      /--vote-account / { next }
      /--authorized-voter / { next }
      { print }
    ' "$jito_unit" > "$unit"
    sed -i '/^WantedBy=/s/solana.service/multi-user.target/' "$unit"
    # XDP needs CAP_NET_ADMIN/CAP_NET_RAW (+PERFMON/BPF). The setup-repo base unit can omit
    # them, which crash-loops the no-vote validator on start. Guarantee them via a drop-in.
    install -d -m 0755 "$unit.d"
    cat > "$unit.d/10-xdp-caps.conf" <<'CAPS'
[Service]
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_PERFMON CAP_BPF
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_PERFMON CAP_BPF
CAPS
    grep -q -- "--identity $ordinary_secondary" "$unit" || block "Jito no-vote unit identity rewrite failed"
    ! grep -q -- '--vote-account\|--authorized-voter' "$unit" || block "Jito no-vote unit still contains voting keys"
    grep -q -- '--no-voting' "$unit" || block "Jito no-vote unit is missing --no-voting"
    grep -qE -- '--snapshots (/mnt/accounts/snaps|/mnt/snapshots)' "$unit" || block "Jito no-vote unit snapshots path is unexpected (want /mnt/accounts/snaps or dedicated /mnt/snapshots)"
    grep -q -- '--bam-url http://.*\.mainnet\.bam\.jito\.wtf' "$unit" || block "Jito no-vote unit lost BAM URL"
    grep -q '^Conflicts=solana.service$' "$unit" || block "Jito no-vote unit does not conflict with production service"
    ! grep -q '^Conflicts=solana-novote.service$' "$unit" || block "Jito no-vote unit conflicts with itself"
    chmod 0644 "$unit"
    systemctl daemon-reload
    systemd-analyze verify "$unit" >/dev/null
    echo "novote_unit=ok"
    return
  fi
  cat > "$unit" <<EOF
[Unit]
Description=Firedancer no-vote sync using target-only ordinary secondary identity
After=network-online.target
Wants=network-online.target
Conflicts=fire.service

[Service]
Type=simple
User=root
WorkingDirectory=/home/$validator_user/firedancer
ExecStart=$fdctl run --config $novote_config
Restart=on-failure
RestartSec=5
KillSignal=SIGINT
TimeoutStopSec=60
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$unit"
  systemctl daemon-reload
  systemctl show -p ExecStart --value "$service" | grep -F 'configure init' >/dev/null && block "no-vote unit contains destructive configure init"
  echo "novote_unit=ok"
}

verify_runtime() {
  verify_layout
  verify_no_production_material
  systemctl is-active --quiet "$service" || block "$service is not active"
  systemctl is-active --quiet "$production_service" && block "$production_service must be inactive during no-vote sync"
  systemctl show -p ExecStart --value "$service" | grep -F 'configure init' >/dev/null && block "active no-vote service contains destructive configure init"
  if [ "$validator_client" = "jito" ]; then
    systemctl show -p ExecStart --value "$service" | grep -q -- '--no-voting' || block "active Jito no-vote service is missing --no-voting"
    ! systemctl show -p ExecStart --value "$service" | grep -q -- '--vote-account\|--authorized-voter' || block "active Jito no-vote service contains voting keys"
    ! grep -q '^Conflicts=solana-novote.service$' "$unit" || block "active Jito no-vote service conflicts with itself"
  fi
  echo "novote_runtime=ok"
}

case "$mode" in
  --start)
    verify_layout
    verify_no_production_material
    if [ "$validator_client" = "firedancer" ]; then
      write_novote_config
    fi
    write_unit
    systemctl disable --now fire.service solana.service sync-monitor.service >/dev/null 2>&1 || true
    systemctl enable --now "$service"
    verify_runtime
    ;;
  --verify)
    verify_runtime
    ;;
  --stop)
    systemctl disable --now "$service" >/dev/null 2>&1 || true
    echo "novote_stopped=true"
    ;;
  *)
    echo "Usage: $0 [--start|--verify|--stop]" >&2
    exit 2
    ;;
esac
