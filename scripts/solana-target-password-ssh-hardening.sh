#!/usr/bin/env bash
set -euo pipefail

trap 'rc=$?; printf "BLOCKER: password/SSH hardening failed at line %s (exit %s)\n" "$LINENO" "$rc" >&2' ERR

rotate_users="${TARGET_PASSWORD_ROTATE_USERS:-auto}"
sshd_config="${TARGET_SSH_HARDENING_CONFIG:-/etc/ssh/sshd_config.d/00-solana-hotswap-hardening.conf}"
legacy_sshd_config="/etc/ssh/sshd_config.d/99-solana-hotswap-hardening.conf"
permit_root_login="${TARGET_SSH_HARDENING_PERMIT_ROOT_LOGIN:-prohibit-password}"

generate_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 48
    return
  fi
  python3 -c 'import secrets; print(secrets.token_urlsafe(54))'
}

rotate_random_passwords() {
  local user password uid shell
  local -a users=()
  declare -A seen=()

  add_user() {
    local candidate="$1"
    [ -n "$candidate" ] || return 0
    [ -z "${seen[$candidate]:-}" ] || return 0
    seen[$candidate]=1
    users+=("$candidate")
  }

  for user in $rotate_users; do
    [ "$user" = "auto" ] || add_user "$user"
  done

  if [[ " $rotate_users " == *" auto "* ]]; then
    add_user root
    while IFS=: read -r user _ uid _ _ _ shell; do
      case "$shell" in
        */nologin|*/false) continue ;;
      esac
      if [ "$uid" -ge 1000 ] && [ "$uid" -lt 65534 ]; then
        add_user "$user"
      fi
    done < <(getent passwd)
  fi

  [ "${#users[@]}" -gt 0 ] || {
    echo "BLOCKER: no interactive users selected for password rotation" >&2
    exit 20
  }

  for user in "${users[@]}"; do
    [ -n "$user" ] || continue
    if ! id "$user" >/dev/null 2>&1; then
      echo "WARN: password rotation skipped for missing user: $user" >&2
      continue
    fi

    password="$(generate_password)"
    printf '%s:%s\n' "$user" "$password" | chpasswd
    unset password
    printf 'password_rotated_user=%s\n' "$user"
  done
}

install_ssh_password_hardening() {
  install -d -m 0755 "$(dirname "$sshd_config")"
  if [ "$legacy_sshd_config" != "$sshd_config" ]; then
    rm -f "$legacy_sshd_config"
  fi
  {
    printf '%s\n' '# Managed by solana-hot-swap-operator-kit.'
    printf '%s\n' '# Cherry target bootstrap hardening: keys only, no interactive password SSH.'
    printf '%s\n' 'PasswordAuthentication no'
    printf '%s\n' 'KbdInteractiveAuthentication no'
    printf '%s\n' 'ChallengeResponseAuthentication no'
    printf '%s\n' 'PubkeyAuthentication yes'
    printf 'PermitRootLogin %s\n' "$permit_root_login"
  } > "$sshd_config"
  chmod 0644 "$sshd_config"

  install -d -m 0755 /run/sshd
  sshd -t

  if systemctl list-unit-files ssh.service >/dev/null 2>&1; then
    systemctl reload ssh || systemctl restart ssh
  elif systemctl list-unit-files sshd.service >/dev/null 2>&1; then
    systemctl reload sshd || systemctl restart sshd
  fi

  effective="$(sshd -T)"
  effective_value() {
    awk -v key="$1" '$1 == key { print $2; exit }' <<<"$effective"
  }

  password_auth="$(effective_value passwordauthentication)"
  kbd_auth="$(effective_value kbdinteractiveauthentication)"
  pubkey_auth="$(effective_value pubkeyauthentication)"
  root_login="$(effective_value permitrootlogin)"
  [ "$password_auth" = "no" ] || { echo "BLOCKER: effective PasswordAuthentication is ${password_auth:-missing}" >&2; return 10; }
  [ "$kbd_auth" = "no" ] || { echo "BLOCKER: effective KbdInteractiveAuthentication is ${kbd_auth:-missing}" >&2; return 12; }
  [ "$pubkey_auth" = "yes" ] || { echo "BLOCKER: effective PubkeyAuthentication is ${pubkey_auth:-missing}" >&2; return 14; }
  case "$permit_root_login:$root_login" in
    prohibit-password:prohibit-password|prohibit-password:without-password|without-password:prohibit-password|without-password:without-password) ;;
    "$permit_root_login:$permit_root_login") ;;
    *) echo "BLOCKER: effective PermitRootLogin is ${root_login:-missing}, expected $permit_root_login" >&2; return 16 ;;
  esac

  if [ "${TARGET_SSH_ALLOW_GLOBAL_KEY_ONLY:-true}" = "true" ] && command -v ufw >/dev/null 2>&1; then
    ufw limit 22/tcp comment 'Rate-limited key-only SSH' >/dev/null
    echo "ssh_global_key_only_rate_limit=true"
  fi

  printf 'ssh_hardening_config=%s\n' "$sshd_config"
  printf 'ssh_password_authentication=no\n'
  printf 'ssh_kbd_interactive_authentication=no\n'
  printf 'ssh_pubkey_authentication=yes\n'
  printf 'ssh_permit_root_login=%s\n' "$root_login"
}

rotate_random_passwords
install_ssh_password_hardening
echo "target_password_ssh_hardening=ok"
