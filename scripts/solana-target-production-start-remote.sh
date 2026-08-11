#!/usr/bin/env bash
set -euo pipefail

validator_user="${TARGET_VALIDATOR_USER:-ubuntu}"
validator_client="${TARGET_VALIDATOR_CLIENT:-$(cat /etc/solana-validator-client 2>/dev/null || true)}"
ramdisk_dir="${TARGET_RAMDISK_DIR:-/mnt/ramdisk}"
config="${TARGET_FIREDANCER_CONFIG:-/home/$validator_user/solana/config.toml}"
fdctl="${TARGET_FDCTL:-/home/$validator_user/firedancer/build/native/gcc/bin/fdctl}"
service="${TARGET_SERVICE:-fire.service}"
novote_service="${TARGET_NOVOTE_SERVICE:-fire-novote.service}"
dropin_dir="/etc/systemd/system/$service.d"
dropin="$dropin_dir/50-hotswap-safe-start.conf"

block() {
  echo "BLOCKER: $*" >&2
  exit 2
}

[ -n "$validator_client" ] || block "validator client marker is missing; refusing to assume Firedancer"
case "$validator_client" in
  firedancer|jito) ;;
  *) block "unsupported validator client: $validator_client" ;;
esac

for path in \
  "$ramdisk_dir/secondary-unstaked-identity.json" \
  "$ramdisk_dir/secondary-identity.json" \
  "$ramdisk_dir/staked-identity.json" \
  "$ramdisk_dir/secondary-unstaked-identity-use-for-hot-swap.json" \
  "$ramdisk_dir/vote-account-keypair.json"; do
  [ -s "$path" ] || block "required staged identity is missing: $path"
done
[ -L "$ramdisk_dir/secondary-identity.json" ] || block "secondary-identity.json is not a symlink"
[ "$(readlink -f "$ramdisk_dir/secondary-identity.json")" = "$(readlink -f "$ramdisk_dir/secondary-unstaked-identity.json")" ] || block "secondary symlink does not point to target ordinary identity"
if [ "$validator_client" = "jito" ]; then
  service="${TARGET_SERVICE:-solana.service}"
  novote_service="${TARGET_NOVOTE_SERVICE:-solana-novote.service}"
  jito_validator="${TARGET_JITO_VALIDATOR:-/home/$validator_user/jito-solana/bin/agave-validator}"
  jito_unit="${TARGET_JITO_UNIT:-/etc/systemd/system/solana.service}"
  [ -x "$jito_validator" ] || block "agave-validator missing: $jito_validator"
  [ -r "$jito_unit" ] || block "Jito unit missing: $jito_unit"
  grep -q -- "--identity $ramdisk_dir/secondary-identity.json" "$jito_unit" || block "Jito unit identity is not the target ordinary ramdisk symlink"
  grep -q -- "--vote-account $ramdisk_dir/vote-account-keypair.json" "$jito_unit" || block "Jito unit vote key is not on ramdisk"
  grep -q -- "--authorized-voter $ramdisk_dir/staked-identity.json" "$jito_unit" || block "Jito unit authorized voter is not on ramdisk"
  grep -q -- '--bam-url http://.*\.mainnet\.bam\.jito\.wtf' "$jito_unit" || block "Jito unit is missing mainnet BAM URL"
  systemctl disable --now "$novote_service" >/dev/null 2>&1 || true
  systemctl enable "$service" >/dev/null
  systemctl start "$service"
  systemctl is-active --quiet "$service" || block "$service failed to start"
  systemctl enable sync-monitor.service >/dev/null 2>&1 || true
  systemctl start sync-monitor.service >/dev/null 2>&1 || true
  echo "production_jito_bam_safe_start=ok"
  exit 0
fi

[ -r "$config" ] || block "Firedancer config missing: $config"
[ -x "$fdctl" ] || block "fdctl missing: $fdctl"

configured_identity="$(awk -F'"' '/^[[:space:]]*identity_path[[:space:]]*=/{print $2; exit}' "$config")"
[ "$configured_identity" = "$ramdisk_dir/secondary-unstaked-identity.json" ] || block "production config must start on target ordinary secondary identity"

systemctl disable --now "$novote_service" >/dev/null 2>&1 || true
install -d -m 0755 "$dropin_dir"
cat > "$dropin" <<EOF
[Service]
ExecStart=
ExecStart=$fdctl run --config $config
EOF
chmod 0644 "$dropin"
systemctl daemon-reload
effective_exec="$(systemctl show -p ExecStart --value "$service")"
printf '%s\n' "$effective_exec" | grep -F 'configure init' >/dev/null && block "effective fire.service still contains destructive configure init"
printf '%s\n' "$effective_exec" | grep -F "$fdctl run --config $config" >/dev/null || block "effective fire.service does not use safe fdctl run"

systemctl enable "$service" >/dev/null
systemctl start "$service"
systemctl is-active --quiet "$service" || block "$service failed to start"
systemctl enable sync-monitor.service >/dev/null 2>&1 || true
systemctl start sync-monitor.service >/dev/null 2>&1 || true

echo "production_fire_safe_start=ok"
echo "production_fire_configure_init_absent=true"
