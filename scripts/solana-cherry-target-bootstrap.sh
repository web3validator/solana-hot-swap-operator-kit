#!/usr/bin/env bash
set -euo pipefail

: "${SOLANA_SETUP_REPO:?missing SOLANA_SETUP_REPO}"
: "${SOLANA_SETUP_BRANCH:?missing SOLANA_SETUP_BRANCH}"
: "${FD_NETWORK:?missing FD_NETWORK}"
: "${SSH_ALLOW_CIDR:?missing SSH_ALLOW_CIDR}"
: "${SSH_PRIVATE_KEY_FILE:?missing SSH_PRIVATE_KEY_FILE}"

: "${VALIDATOR_CLIENT:?missing VALIDATOR_CLIENT; select firedancer or jito explicitly}"
case "$VALIDATOR_CLIENT" in
  firedancer) : "${FD_VERSION:?missing FD_VERSION}" ;;
  jito) : "${JITO_VERSION:?missing JITO_VERSION}" ;;
  *) echo "BLOCKER: VALIDATOR_CLIENT must be firedancer or jito, got: $VALIDATOR_CLIENT" >&2; exit 2 ;;
esac

setup_dir="${SOLANA_SETUP_DIR:-/root/solana-validator-setup}"
log_path="/root/${VALIDATOR_CLIENT}-full-setup-$(date -u +%Y%m%dT%H%M%SZ).log"

rm -rf "$setup_dir"
git clone "$SOLANA_SETUP_REPO" "$setup_dir"
cd "$setup_dir"
git checkout "$SOLANA_SETUP_BRANCH"

normalize_setup_script() {
  local script
  case "$VALIDATOR_CLIENT" in
    firedancer) script="fire-full-setup.sh" ;;
    jito) script="jito-full-setup.sh" ;;
  esac

  python3 - "$script" "$VALIDATOR_CLIENT" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
client = sys.argv[2]
text = path.read_text(encoding="utf-8")

# SSH keys are supplied by the guarded wrapper, never by stale keys embedded
# in a third-party setup script.
text, count = re.subn(
    r"SSH_PUBLIC_KEYS=\(.*?\n\)",
    "SSH_PUBLIC_KEYS=(\n)",
    text,
    count=1,
    flags=re.S,
)
if count != 1:
    raise SystemExit("BLOCKER: could not normalize SSH_PUBLIC_KEYS")

# Both upstream scripts chmod authorized_keys even when their array is empty.
needle = 'mkdir -p "$HOME_DIR/.ssh"'
replacement = '''install -d -m 0700 -o "$NEW_USER" -g "$NEW_USER" "$HOME_DIR/.ssh"
touch "$HOME_DIR/.ssh/authorized_keys"'''
if needle not in text:
    raise SystemExit("BLOCKER: user SSH layout marker missing")
text = text.replace(needle, replacement, 1)

# SSH hardening is applied later by the wrapper only after all approved admin
# keys are installed and effective sshd settings are verified.
start = text.find("# STEP 3: SSH Hardening")
end = text.find("# STEP 4:", start)
if start < 0 or end < 0:
    raise SystemExit("BLOCKER: upstream SSH hardening section markers missing")
text = (
    text[:start]
    + '''# STEP 3: SSH Hardening
#############################################################################

log_section "STEP 3: SSH Hardening"
log_info "SSH hardening deferred to guarded post-bootstrap wrapper"

#############################################################################
'''
    + text[end:]
)

# Restrict SSH to the explicitly approved controller CIDR. A broad fallback
# rule would make the allowlist ineffective.
existing_allowlist = '''if [ -n "${SSH_ALLOW_CIDR}" ]; then
    ufw allow from "${SSH_ALLOW_CIDR}" to any port 22 proto tcp comment 'Controlled SSH source'
fi
'''
text = text.replace(existing_allowlist, "", 1)
text, count = re.subn(
    r"^ufw limit 22/tcp\s+comment 'SSH'\s*$",
    '''if [ -z "${SSH_ALLOW_CIDR:-}" ]; then
    log_error "SSH_ALLOW_CIDR is required"
    exit 1
fi
ufw allow from "${SSH_ALLOW_CIDR}" to any port 22 proto tcp comment 'Controlled SSH source' ''',
    text,
    count=1,
    flags=re.M,
)
if count != 1:
    raise SystemExit("BLOCKER: upstream broad SSH firewall rule missing")

# Keep the kernel-wide open-file ceiling above the validator unit's
# LimitNOFILE=2048000.
text = text.replace("fs.nr_open=2000000", "fs.nr_open=2097152")
text = text.replace("DefaultLimitNOFILE=2000000", "DefaultLimitNOFILE=2097152")
text = text.replace("* - nofile 2000000", "* - nofile 2097152")

# DoubleZero is provisioned only after the hot swap in a separate workflow.
text, count = re.subn(
    r"# DoubleZero IBRL \(GRE tunnel \+ BGP\) \+ Multicast\n.*?(?=ufw --force enable)",
    "",
    text,
    count=1,
    flags=re.S,
)
if count != 1:
    raise SystemExit("BLOCKER: upstream DoubleZero firewall block missing")
dz_multicast_receiver = "233" + ".84.178.1:7733"
text = text.replace(
    f'additional_shred_destinations_leader = ["{dz_multicast_receiver}"]',
    'additional_shred_destinations_leader = []',
)

if client == "jito":
    accounts_call = 'format_and_mount "$ACCOUNTS_DISK" /mnt/accounts ext4'
    accounts_fstab = "printf 'UUID=%s  /mnt/accounts  ext4  noatime,nodiratime,data=writeback  0  2\\n' \"$ACCOUNTS_UUID\" >> /etc/fstab"
    if accounts_call not in text or accounts_fstab not in text:
        raise SystemExit("BLOCKER: Jito accounts filesystem markers missing")
    reboot = "sleep 30\n/sbin/reboot -f"
    if reboot not in text:
        raise SystemExit("BLOCKER: Jito automatic reboot marker missing")
    text = text.replace(
        reboot,
        'log_warn "Automatic reboot disabled; guarded wrapper will verify keys, harden SSH, and reboot"',
        1,
    )
    text, count = re.subn(
        r"^\s*--shred-receiver-address 233\.84\.178\.1:7733 \\\\?\s*$\n?",
        "",
        text,
        count=1,
        flags=re.M,
    )
    if count != 1:
        raise SystemExit("BLOCKER: Jito DoubleZero multicast receiver marker missing")
    text = re.sub(r'^echo "  Shred recv.*233\.84\.178\.1.*\n?', "", text, count=1, flags=re.M)

    # Keep the generated validator unit lean. Full RPC methods are unnecessary
    # for a private validator RPC endpoint and can make expensive chain/history
    # queries available locally. Use Agave's default full-snapshot interval and
    # snapshot download-speed threshold instead of forcing more snapshot I/O or
    # rejecting otherwise usable RPC peers during bootstrap.
    lines = text.splitlines(keepends=True)
    exact_once = {
        "--full-rpc-api": 0,
        "--full-snapshot-interval-slots 50000": 0,
        "--minimal-snapshot-download-speed 31457280": 0,
    }
    normalized_lines = []
    for line in lines:
        matched = False
        for marker in exact_once:
            if marker in line:
                exact_once[marker] += 1
                matched = True
                if marker == "--full-snapshot-interval-slots 50000":
                    normalized_lines.append(line.replace("50000", "100000", 1))
                break
        if not matched:
            normalized_lines.append(line)
    if any(count != 1 for count in exact_once.values()):
        raise SystemExit(f"BLOCKER: unexpected Jito performance flag markers: {exact_once}")
    text = "".join(normalized_lines)

for forbidden in (
    "rm -f /etc/ssh/sshd_config.d/*",
    "/sbin/reboot -f",
    "ufw limit 22/tcp",
):
    if forbidden in text:
        raise SystemExit(f"BLOCKER: unsafe upstream action remains: {forbidden}")

path.write_text(text, encoding="utf-8")
PY
  echo "normalized_setup_script=$script"
}

normalize_setup_script

if [ "$VALIDATOR_CLIENT" = "firedancer" ]; then
  for required in \
    FD_SKIP_APT_UPGRADE \
    FD_SKIP_SYSTEMD_DAEMON_REEXEC \
    SSH_ALLOW_CIDR \
    SSH_PRIVATE_KEY_FILE \
    is_candidate_data_disk; do
    grep -q "$required" fire-full-setup.sh
  done
else
  for required in JITO_REPO '--bam-url' 'setcap'; do
    grep -q -- "$required" jito-full-setup.sh
  done
fi

export FD_SKIP_APT_UPGRADE="${FD_SKIP_APT_UPGRADE:-true}"
export FD_SKIP_SYSTEMD_DAEMON_REEXEC="${FD_SKIP_SYSTEMD_DAEMON_REEXEC:-true}"
export SSH_ALLOW_CIDR
export FD_USER="${FD_USER:-ubuntu}"
export JITO_USER="${JITO_USER:-$FD_USER}"
export BAM_REGION="${BAM_REGION:-dallas}"
export SSH_PRIVATE_KEY_FILE
export SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL="${SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL:-true}"
source_allow_host="${SOLANA_SOURCE:-}"
source_allow_host="${source_allow_host##*@}"
export FAIL2BAN_IGNORE_IPS="${FAIL2BAN_IGNORE_IPS:-127.0.0.1/8 ::1 ${SSH_ALLOW_CIDR} ${source_allow_host}}"
readonly BUILTIN_ADMIN_AUTHORIZED_KEY='ssh-ed25519 REDACTED-PUBLIC-KEY forthefutureweneed@ForeverYoungs-Mac-Studio.local'

install_fail2ban_whitelist() {
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    echo "WARN: fail2ban-client not installed; skipping fail2ban whitelist" >&2
    return 0
  fi

  install -d -m 0755 /etc/fail2ban/jail.d
  {
    printf '[DEFAULT]\n'
    printf 'ignoreip = %s\n' "$FAIL2BAN_IGNORE_IPS"
  } > /etc/fail2ban/jail.d/openclaw-whitelist.conf

  if fail2ban-client -t >/dev/null 2>&1; then
    systemctl restart fail2ban || systemctl start fail2ban || true
    fail2ban-client get sshd ignoreip 2>/dev/null || true
    echo "fail2ban_whitelist_installed=true"
  else
    echo "WARN: fail2ban config test failed after whitelist install" >&2
    fail2ban-client -t || true
  fi
}

install_ramdisk_tmpfiles() {
  rm -f /etc/tmpfiles.d/solana-ramdisk.conf
  if grep -q ' /mnt/ramdisk ' /etc/fstab; then
    sed -i 's#\( /mnt/ramdisk .*size=\)[^, ]*#\11G#' /etc/fstab
  fi
  mountpoint -q /mnt/ramdisk && mount -o remount,size=1G /mnt/ramdisk || true
  chown "${FD_USER:-ubuntu}:${FD_USER:-ubuntu}" /mnt/ramdisk 2>/dev/null || true
  echo "ramdisk_keys_only=true"
}

install_disk_ledger_path() {
  local ledger_lv_name="${LEDGER_LV_NAME:-ledger-lv}"
  local ledger_vg="${LEDGER_VG:-ubuntu-vg}"
  local ledger_size="${LEDGER_LV_SIZE:-3000G}"
  local ledger_dev="/dev/$ledger_vg/$ledger_lv_name"
  local ledger_uuid

  if [ -L /mnt/ledger ]; then
    rm -f /mnt/ledger
  fi
  install -d -m 0755 -o "${FD_USER:-ubuntu}" -g "${FD_USER:-ubuntu}" /mnt/ledger

  if [ ! -b "$ledger_dev" ]; then
    if vgs "$ledger_vg" >/dev/null 2>&1; then
      lvcreate -y -L "$ledger_size" -n "$ledger_lv_name" "$ledger_vg"
    else
      echo "WARN: VG $ledger_vg not found; keeping existing /mnt/ledger layout" >&2
      return 0
    fi
  fi

  if [ "$(blkid -o value -s TYPE "$ledger_dev" 2>/dev/null || true)" != "xfs" ]; then
    mkfs.xfs -f "$ledger_dev"
  fi

  if mountpoint -q /mnt/ledger; then
    umount /mnt/ledger
  fi

  ledger_uuid="$(blkid -s UUID -o value "$ledger_dev")"
  sed -i '\# /mnt/ledger #d' /etc/fstab
  printf 'UUID=%s  /mnt/ledger  xfs  noatime  0  2\n' "$ledger_uuid" >> /etc/fstab
  mount /mnt/ledger
  chown "${FD_USER:-ubuntu}:${FD_USER:-ubuntu}" /mnt/ledger
  echo "ledger_path=/mnt/ledger"
}

install_snapshot_path() {
  local snapshot_dir="${FD_SNAPSHOT_PATH:-/mnt/accounts/snaps}"
  local solana_config="/home/${FD_USER:-ubuntu}/solana/config.toml"

  if [ ! -d /mnt/accounts ]; then
    echo "WARN: /mnt/accounts missing; skipping snapshot path relocation" >&2
    return 0
  fi

  install -d -m 0755 -o "${FD_USER:-ubuntu}" -g "${FD_USER:-ubuntu}" "$snapshot_dir"
  if [ -e /mnt/snapshots ] && [ ! -L /mnt/snapshots ]; then
    rmdir /mnt/snapshots 2>/dev/null || true
  fi
  if [ ! -e /mnt/snapshots ]; then
    ln -s "$snapshot_dir" /mnt/snapshots
  fi

  if [ -f "$solana_config" ]; then
    python3 - "$solana_config" "$snapshot_dir" <<'PY'
import sys

path, snapshot_dir = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as fh:
    lines = fh.readlines()

section = None
seen = {
    ("snapshots", "enabled"): False,
    ("snapshots", "path"): False,
    ("consensus", "snapshot_fetch"): False,
}
out = []

def emit_missing(sec):
    if sec == "snapshots":
        if not seen[("snapshots", "enabled")]:
            out.append("    enabled = false\n")
        if not seen[("snapshots", "path")]:
            out.append(f'    path = "{snapshot_dir}"\n')
    elif sec == "consensus":
        if not seen[("consensus", "snapshot_fetch")]:
            out.append("    snapshot_fetch = false\n")

for line in lines:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        emit_missing(section)
        section = stripped.strip("[]")
        out.append(line)
        continue
    if section == "snapshots":
        if stripped.startswith("enabled ="):
            out.append("    enabled = false\n")
            seen[("snapshots", "enabled")] = True
            continue
        if stripped.startswith("path ="):
            out.append(f'    path = "{snapshot_dir}"\n')
            seen[("snapshots", "path")] = True
            continue
    if section == "consensus" and stripped.startswith("snapshot_fetch ="):
        out.append("    snapshot_fetch = false\n")
        seen[("consensus", "snapshot_fetch")] = True
        continue
    out.append(line)

emit_missing(section)
with open(path, "w", encoding="utf-8") as fh:
    fh.writelines(out)
PY
  fi
  echo "snapshot_path=$snapshot_dir"
  echo "snapshot_fetch=false"
}

download_snapshot_with_finder() {
  # Agave/Jito can fetch the initial snapshot through gossip while the no-vote
  # service catches up.  The external finder is useful for Firedancer, but it
  # can spend hours scanning mostly closed RPC ports and must not block a Jito
  # bootstrap unless an operator explicitly opts in.
  if [ "$VALIDATOR_CLIENT" = "jito" ] && [ "${JITO_PRELOAD_SNAPSHOT_WITH_FINDER:-false}" != "true" ]; then
    echo "snapshot_finder_download_skipped_for_jito=true"
    return 0
  fi

  if [ "${FD_DOWNLOAD_SNAPSHOT_WITH_FINDER:-true}" != "true" ]; then
    echo "snapshot_finder_download_skipped=true"
    return 0
  fi

  local snapshot_dir="${FD_SNAPSHOT_PATH:-/mnt/accounts/snaps}"
  local finder_dir="${FD_SNAPSHOT_FINDER_DIR:-/opt/solana-snapshot-finder}"
  local finder_repo="${FD_SNAPSHOT_FINDER_REPO:-https://github.com/web3validator/solana-snapshot-finder.git}"
  local finder_ref="${FD_SNAPSHOT_FINDER_REF:-7184e506d36ac80f923977cd7c9fd9892b67139c}"
  local fd_user="${FD_USER:-ubuntu}"

  install -d -m 0755 -o "$fd_user" -g "$fd_user" "$snapshot_dir"

  if [ "${FD_SNAPSHOT_FINDER_FORCE:-false}" != "true" ] && compgen -G "$snapshot_dir/snapshot-*.tar.zst" >/dev/null; then
    echo "snapshot_finder_existing_snapshot=true"
    return 0
  fi

  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y python3-venv git

  if [ ! -d "$finder_dir/.git" ]; then
    rm -rf "$finder_dir"
    git clone "$finder_repo" "$finder_dir"
  else
    git -C "$finder_dir" fetch origin
  fi

  git -C "$finder_dir" checkout --detach "$finder_ref"
  if [ ! -x "$finder_dir/venv/bin/python3" ]; then
    python3 -m venv "$finder_dir/venv"
  fi
  "$finder_dir/venv/bin/pip" install -r "$finder_dir/requirements.txt" setuptools

  chown -R "$fd_user:$fd_user" "$finder_dir" "$snapshot_dir"

  local cmd=(
    "$finder_dir/venv/bin/python3" "$finder_dir/snapshot-finder.py"
    --snapshot_path "$snapshot_dir"
    --with_private_rpc
    --min_download_speed "${FD_SNAPSHOT_MIN_DOWNLOAD_SPEED_MB:-80}"
    --max_snapshot_age "${FD_SNAPSHOT_MAX_AGE_SLOTS:-1500}"
    --num_of_retries "${FD_SNAPSHOT_RETRIES:-100}"
    --sleep "${FD_SNAPSHOT_RETRY_SLEEP:-7}"
    --sort_order "${FD_SNAPSHOT_SORT_ORDER:-slots_diff}"
  )
  if [ -n "${FD_SNAPSHOT_IP_BLACKLIST:-}" ]; then
    cmd+=(--ip_blacklist "$FD_SNAPSHOT_IP_BLACKLIST")
  fi
  if [ -n "${FD_SNAPSHOT_BLACKLIST:-}" ]; then
    cmd+=(--blacklist "$FD_SNAPSHOT_BLACKLIST")
  fi

  # Run from the writable snapshot directory so wget helpers never try to
  # create wget-log under /root while the finder is running as FD_USER.
  if (cd "$snapshot_dir" && sudo -u "$fd_user" env HOME="/home/$fd_user" "${cmd[@]}"); then
    echo "snapshot_finder_download_done=true"
    return 0
  fi

  echo "snapshot_finder_download_failed=true" >&2
  if [ "${FD_SNAPSHOT_SOURCE_FALLBACK:-false}" != "true" ]; then
    echo "BLOCKER: snapshot finder failed and source fallback is disabled" >&2
    return 1
  fi

  local source_host="${SOLANA_SOURCE:-}"
  local source_key="${SSH_PRIVATE_KEY_FILE:-/root/.ssh-secrets/cherry-bootstrap-key}"
  if [ -z "$source_host" ] || [ ! -s "$source_key" ]; then
    echo "BLOCKER: snapshot finder failed and source fallback lacks SOLANA_SOURCE/SSH key" >&2
    return 1
  fi
  command -v rsync >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y rsync

  local source_snapshot
  source_snapshot="$(ssh -i "$source_key" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 "$source_host" "find /mnt/accounts/snaps /mnt/snapshots -maxdepth 1 -type f -name 'snapshot-*.tar.zst' -printf '%T@ %p\\n' 2>/dev/null | sort -n | tail -1 | cut -d ' ' -f 2-")"
  if [ -z "$source_snapshot" ]; then
    echo "BLOCKER: no full snapshot found on source fallback host" >&2
    return 1
  fi

  echo "snapshot_source_fallback=copying"
  rsync -a --partial --inplace \
    -e "ssh -i $source_key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8" \
    "$source_host:$source_snapshot" "$snapshot_dir/"
  chown "$fd_user:$fd_user" "$snapshot_dir/$(basename "$source_snapshot")"
  test -s "$snapshot_dir/$(basename "$source_snapshot")"
  echo "snapshot_source_fallback=ok"
}

validate_storage_layout() {
  local accounts_src accounts_fstype accounts_expected_fstype ledger_src ledger_fstype

  accounts_src="$(findmnt -n -o SOURCE /mnt/accounts 2>/dev/null || true)"
  accounts_fstype="$(findmnt -n -o FSTYPE /mnt/accounts 2>/dev/null || true)"
  ledger_src="$(findmnt -n -o SOURCE /mnt/ledger 2>/dev/null || true)"
  ledger_fstype="$(findmnt -n -o FSTYPE /mnt/ledger 2>/dev/null || true)"

  case "$accounts_src" in
    /dev/*) ;;
    *)
      echo "BLOCKER: /mnt/accounts must be mounted from a disk device, got source: ${accounts_src:-missing}" >&2
      exit 31
      ;;
  esac

  accounts_expected_fstype=xfs
  if [ "$VALIDATOR_CLIENT" = "jito" ]; then
    accounts_expected_fstype=ext4
  fi
  if [ "$accounts_fstype" != "$accounts_expected_fstype" ]; then
    echo "BLOCKER: /mnt/accounts must be $accounts_expected_fstype for $VALIDATOR_CLIENT, got fstype: ${accounts_fstype:-missing}" >&2
    exit 32
  fi

  case "$ledger_src" in
    /dev/*) ;;
    *)
      echo "BLOCKER: /mnt/ledger must be mounted from a disk device, got source: ${ledger_src:-missing}" >&2
      exit 34
      ;;
  esac

  if [ "$ledger_fstype" != "xfs" ]; then
    echo "BLOCKER: /mnt/ledger must be XFS on disk, got fstype: ${ledger_fstype:-missing}" >&2
    exit 35
  fi

  if [ ! -d /mnt/accounts/snaps ]; then
    echo "BLOCKER: snapshot directory missing on accounts disk: /mnt/accounts/snaps" >&2
    exit 33
  fi

  echo "storage_layout_validated=true"
}

install_admin_authorized_keys() {
  key_file="${1:-${TARGET_AUTHORIZED_KEYS_FILE:-}}"
  if [ -z "$key_file" ] || [ ! -s "$key_file" ]; then
    echo "BLOCKER: admin authorized keys file is missing or empty" >&2
    exit 20
  fi
  target_user="${TARGET_AUTHORIZED_KEYS_USER:-${FD_USER:-ubuntu}}"
  for user in root "$target_user"; do
    if ! id "$user" >/dev/null 2>&1; then
      echo "WARN: cannot install authorized_keys for missing user: $user" >&2
      continue
    fi
    home_dir="$(getent passwd "$user" | cut -d: -f6)"
    if [ -z "$home_dir" ] || [ ! -d "$home_dir" ]; then
      echo "WARN: cannot determine home dir for user: $user" >&2
      continue
    fi
    install -d -m 0700 "$home_dir/.ssh"
    touch "$home_dir/.ssh/authorized_keys"
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      case "$key" in
        ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*\ *) ;;
        *)
          echo "WARN: skipping non-OpenSSH public key line for $user" >&2
          continue
          ;;
      esac
      grep -qxF "$key" "$home_dir/.ssh/authorized_keys" || printf '%s\n' "$key" >> "$home_dir/.ssh/authorized_keys"
    done < "$key_file"
    chown -R "$user:$user" "$home_dir/.ssh"
    chmod 0700 "$home_dir/.ssh"
    chmod 0600 "$home_dir/.ssh/authorized_keys"
  done
  echo "target_admin_authorized_keys_installed=true"
}

install_builtin_admin_authorized_key() {
  key_file="$(mktemp)"
  printf '%s\n' "$BUILTIN_ADMIN_AUTHORIZED_KEY" > "$key_file"
  install_admin_authorized_keys "$key_file"
  rm -f "$key_file"
  echo "builtin_admin_authorized_key_installed=true"
}

install_bootstrap_admin_public_key() {
  local key_file
  [ -s "$SSH_PRIVATE_KEY_FILE" ] || {
    echo "BLOCKER: bootstrap private key missing before public-key installation" >&2
    exit 22
  }
  key_file="$(mktemp)"
  ssh-keygen -y -f "$SSH_PRIVATE_KEY_FILE" > "$key_file"
  install_admin_authorized_keys "$key_file"
  rm -f "$key_file"
  echo "bootstrap_admin_public_key_installed=true"
}

cleanup_bootstrap_private_key() {
  local user_private="/home/${FD_USER:-ubuntu}/.ssh/id_ed25519"
  for path in "$user_private" "$SSH_PRIVATE_KEY_FILE"; do
    [ -e "$path" ] || continue
    if command -v shred >/dev/null 2>&1; then
      shred -u "$path"
    else
      rm -f "$path"
    fi
  done
  [ ! -e "$user_private" ] && [ ! -e "$SSH_PRIVATE_KEY_FILE" ] || {
    echo "BLOCKER: bootstrap SSH private key cleanup failed" >&2
    exit 23
  }
  echo "bootstrap_private_key_absent=true"
}

install_extra_authorized_keys() {
  if [ -z "${TARGET_AUTHORIZED_KEYS_FILE:-}" ]; then
    return 0
  fi
  if [ ! -s "$TARGET_AUTHORIZED_KEYS_FILE" ]; then
    echo "BLOCKER: TARGET_AUTHORIZED_KEYS_FILE is missing or empty: $TARGET_AUTHORIZED_KEYS_FILE" >&2
    exit 20
  fi

  mode="${TARGET_AUTHORIZED_KEYS_MODE:-keydrop}"
  case "$mode" in
    keydrop)
      TARGET_KEYDROP_AUTHORIZED_KEYS_FILE="$TARGET_AUTHORIZED_KEYS_FILE" bash /root/solana-target-keydrop-setup.sh
      ;;
    admin)
      install_admin_authorized_keys
      ;;
    both)
      TARGET_KEYDROP_AUTHORIZED_KEYS_FILE="$TARGET_AUTHORIZED_KEYS_FILE" bash /root/solana-target-keydrop-setup.sh
      install_admin_authorized_keys
      ;;
    *)
      echo "BLOCKER: unknown TARGET_AUTHORIZED_KEYS_MODE: $mode" >&2
      exit 21
      ;;
  esac
}

disable_validator_until_keys() {
  if [ "${TARGET_DISABLE_FIRE_UNTIL_KEYS:-true}" != "true" ]; then
    return 0
  fi
  local service
  for service in fire fire-novote solana solana-novote sync-monitor; do
    systemctl disable --now "$service" >/dev/null 2>&1 || true
  done
  case "$VALIDATOR_CLIENT" in
    firedancer) systemctl is-enabled --quiet fire 2>/dev/null && { echo "BLOCKER: fire.service is still enabled" >&2; exit 40; } ;;
    jito) systemctl is-enabled --quiet solana 2>/dev/null && { echo "BLOCKER: solana.service is still enabled" >&2; exit 40; } ;;
  esac
  echo "target_validator_disabled_until_keys=true"
}

configure_keyless_validator() {
  local validator_user="${FD_USER:-ubuntu}"
  local solana_dir="/home/$validator_user/solana"
  local unit="/etc/systemd/system/solana.service"
  local snapshot_dir="${FD_SNAPSHOT_PATH:-/mnt/accounts/snaps}"
  local path

  printf '%s\n' "$VALIDATOR_CLIENT" > /etc/solana-validator-client
  chmod 0644 /etc/solana-validator-client

  if [ "$VALIDATOR_CLIENT" = "jito" ]; then
    [ -f "$unit" ] || {
      echo "BLOCKER: Jito systemd unit missing: $unit" >&2
      exit 32
    }
    sed -i \
      -e "s#$solana_dir/secondary-identity.json#/mnt/ramdisk/secondary-identity.json#g" \
      -e "s#$solana_dir/vote-account-keypair.json#/mnt/ramdisk/vote-account-keypair.json#g" \
      -e "s#$solana_dir/staked-identity.json#/mnt/ramdisk/staked-identity.json#g" \
      "$unit"
    # Agave rejects a symlink passed to --snapshots when it tries to create the
    # directory.  Keep the compatibility symlink for tools, but point the
    # validator unit at the real directory on the accounts disk.
    sed -i -E "s#--snapshots [^[:space:]\\\\]+#--snapshots ${snapshot_dir}#" "$unit"
    if [ -n "${BAM_URL_OVERRIDE:-}" ]; then
      sed -i -E "s#--bam-url [^[:space:]\\]+#--bam-url ${BAM_URL_OVERRIDE}#" "$unit"
      grep -Fq -- "--bam-url ${BAM_URL_OVERRIDE}" "$unit" || {
        echo "BLOCKER: Jito BAM URL override was not applied" >&2
        exit 33
      }
    fi
    if [ -n "${BLOCK_ENGINE_URL_OVERRIDE:-}" ]; then
      sed -i -E "s#--block-engine-url [^[:space:]\\]+#--block-engine-url ${BLOCK_ENGINE_URL_OVERRIDE}#" "$unit"
      grep -Fq -- "--block-engine-url ${BLOCK_ENGINE_URL_OVERRIDE}" "$unit" || {
        echo "BLOCKER: Jito block-engine URL override was not applied" >&2
        exit 33
      }
    fi
    commission_bps="${JITO_COMMISSION_BPS_OVERRIDE:-0}"
    case "$commission_bps" in ''|*[!0-9]*) echo "BLOCKER: JITO_COMMISSION_BPS_OVERRIDE must be an integer" >&2; exit 37 ;; esac
    [ "$commission_bps" -le 10000 ] || { echo "BLOCKER: JITO_COMMISSION_BPS_OVERRIDE must be <= 10000" >&2; exit 37; }
    sed -i -E "s#--commission-bps [0-9]+#--commission-bps ${commission_bps}#" "$unit"
    grep -q -- '--bam-url http://.*\.mainnet\.bam\.jito\.wtf' "$unit" || {
      echo "BLOCKER: Jito unit is missing mainnet BAM URL" >&2
      exit 33
    }
    grep -q -- '--identity /mnt/ramdisk/secondary-identity.json' "$unit" || {
      echo "BLOCKER: Jito unit identity is not on ramdisk" >&2
      exit 34
    }
    grep -q -- '--vote-account /mnt/ramdisk/vote-account-keypair.json' "$unit" || {
      echo "BLOCKER: Jito unit vote key is not on ramdisk" >&2
      exit 35
    }
    grep -q -- '--authorized-voter /mnt/ramdisk/staked-identity.json' "$unit" || {
      echo "BLOCKER: Jito unit authorized voter is not on ramdisk" >&2
      exit 36
    }
    grep -q -- "--snapshots ${snapshot_dir}" "$unit" || {
      echo "BLOCKER: Jito unit snapshots path is not the real accounts-disk directory" >&2
      exit 38
    }
    grep -q -- "--commission-bps ${commission_bps}" "$unit" || {
      echo "BLOCKER: Jito unit commission override was not applied" >&2
      exit 37
    }
    grep -q '^Conflicts=solana-novote.service$' "$unit" || sed -i '/^After=/a Conflicts=solana-novote.service' "$unit"
    systemctl daemon-reload
    effective_exec="$(systemctl show -p ExecStart --value solana.service)"
    effective_bam_url="$(printf '%s\n' "$effective_exec" | sed -n -E 's#.*--bam-url ([^ ;]+).*#\1#p')"
    effective_block_engine_url="$(printf '%s\n' "$effective_exec" | sed -n -E 's#.*--block-engine-url ([^ ;]+).*#\1#p')"
    printf 'effective_bam_url=%s\n' "$effective_bam_url"
    printf 'effective_block_engine_url=%s\n' "$effective_block_engine_url"
  fi

  for path in \
    "$solana_dir/staked-identity.json" \
    "$solana_dir/secondary-identity.json" \
    "$solana_dir/secondary-unstaked-identity.json" \
    "$solana_dir/vote-account-keypair.json" \
    "/home/$validator_user/keys/staked-identity.json" \
    "/home/$validator_user/keys/secondary-identity.json" \
    "/home/$validator_user/keys/secondary-unstaked-identity.json" \
    "/home/$validator_user/keys/vote-account-keypair.json"; do
    if [ -L "$path" ]; then
      rm -f "$path"
    elif [ -f "$path" ]; then
      shred -u "$path"
    fi
  done
  echo "target_persistent_validator_keys_absent=true"
  echo "target_validator_client=$VALIDATOR_CLIENT"
}

install_firedancer_perf_libs() {
  if [ "${FD_INSTALL_PERF_LIBS:-true}" != "true" ]; then
    echo "firedancer_perf_libs_skipped=true"
    return 0
  fi

  local fd_home agave_dir bin_dir user_group
  fd_home="$(getent passwd "${FD_USER:-ubuntu}" | cut -d: -f6)"
  agave_dir="$fd_home/firedancer/agave"
  bin_dir="$fd_home/firedancer/build/native/gcc/bin"
  user_group="${FD_USER:-ubuntu}:${FD_USER:-ubuntu}"

  [ -x "$agave_dir/fetch-perf-libs.sh" ] || {
    echo "BLOCKER: missing fetch-perf-libs.sh: $agave_dir/fetch-perf-libs.sh" >&2
    exit 30
  }
  [ -d "$bin_dir" ] || {
    echo "BLOCKER: missing Firedancer bin dir: $bin_dir" >&2
    exit 31
  }

  sudo -u "${FD_USER:-ubuntu}" bash -lc "cd '$agave_dir' && ./fetch-perf-libs.sh"
  rm -rf "$bin_dir/perf-libs"
  cp -a "$agave_dir/target/perf-libs" "$bin_dir/"
  chown -R "$user_group" "$bin_dir/perf-libs"
  echo "firedancer_perf_libs_installed=true"
}

if [ "${TARGET_RESUME_AFTER_CLIENT_SETUP:-false}" = "true" ]; then
  case "$VALIDATOR_CLIENT" in
    firedancer)
      [ -x "/home/${FD_USER:-ubuntu}/firedancer/build/native/gcc/bin/fdctl" ] || {
        echo "BLOCKER: cannot resume; Firedancer binary is missing" >&2
        exit 38
      }
      ;;
    jito)
      [ -x "/home/${FD_USER:-ubuntu}/jito-solana/bin/agave-validator" ] || {
        echo "BLOCKER: cannot resume; Jito validator binary is missing" >&2
        exit 38
      }
      ;;
  esac
  [ -f /etc/systemd/system/solana.service ] || [ -f /etc/systemd/system/fire.service ] || {
    echo "BLOCKER: cannot resume; validator service unit is missing" >&2
    exit 39
  }
  echo "client_setup_resume_verified=true" | tee "$log_path"
elif [ "$VALIDATOR_CLIENT" = "firedancer" ]; then
  SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL=true \
    bash fire-full-setup.sh "$FD_VERSION" "$FD_NETWORK" 2>&1 | tee "$log_path"
  install_firedancer_perf_libs | tee -a "$log_path"
else
  [ -s "$SSH_PRIVATE_KEY_FILE" ] || {
    echo "BLOCKER: bootstrap SSH private key missing: $SSH_PRIVATE_KEY_FILE" >&2
    exit 37
  }
  bootstrap_key_env_name="SSH_PRIVATE_KEY"
  env "${bootstrap_key_env_name}=$(cat "$SSH_PRIVATE_KEY_FILE")" \
    SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL=true \
    ENABLE_LTO="${JITO_ENABLE_LTO:-true}" \
    bash jito-full-setup.sh "$JITO_VERSION" "$FD_NETWORK" 2>&1 | tee "$log_path"
fi
install_fail2ban_whitelist | tee -a "$log_path"
install_ramdisk_tmpfiles | tee -a "$log_path"
install_disk_ledger_path | tee -a "$log_path"
install_snapshot_path | tee -a "$log_path"
validate_storage_layout | tee -a "$log_path"
download_snapshot_with_finder | tee -a "$log_path"
configure_keyless_validator | tee -a "$log_path"
install_bootstrap_admin_public_key | tee -a "$log_path"
install_builtin_admin_authorized_key | tee -a "$log_path"
install_extra_authorized_keys | tee -a "$log_path"
disable_validator_until_keys | tee -a "$log_path"
cleanup_bootstrap_private_key | tee -a "$log_path"
printf 'bootstrap_log=%s\n' "$log_path"
