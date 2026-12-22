#!/bin/bash
# Lets a BacAlt admin sign in to this Mac or Linux computer over SSH, only from
# the BacAlt network and only with the SSH keys given here. It's opt-in:
# install.sh and the hourly update never run it.
#
# To turn it on, paste this into a terminal, with the admin's public SSH key
# (the one line in their .pub file) in quotes:
#
#   curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/remote-access.sh | sudo bash -s -- on 'ssh-ed25519 AAAA... name'
#
# To turn it off:
#
#   curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/remote-access.sh | sudo bash -s -- off
#
# Commands:
#
#   on KEY...  Create the bacalt-admin account, let only these keys sign in to
#              it, and turn on the SSH server. Running it again replaces the
#              keys with the ones given.
#   off        Remove the account and everything "on" added. The SSH server
#              goes back to how it was before.
#
# What "on" changes:
#
# - The account bacalt-admin: an admin with passwordless sudo and a random
#   password nobody knows, so only the keys sign in.
# - /etc/ssh/bacalt_authorized_keys, which holds the keys.
# - Two marked blocks in /etc/ssh/sshd_config. One turns off password sign-in
#   over SSH for every account. The other accepts bacalt-admin's keys only from
#   the addresses in $BACALT_SSH_FROM, by default the BacAlt network's.
# - Remote Login on a Mac. On Linux, the SSH server, installed if missing.
# - On Linux with ufw turned on, rules that let SSH in from those addresses.
#
# test/remote-access.sh sets BACALT_SSH_FROM to the loopback addresses. It
# changes the computer's SSH setup, so it runs only on CI.

set -euo pipefail

MODE="${1:-}"
if [ $# -gt 0 ]; then shift; fi
ACCOUNT=bacalt-admin
FROM="${BACALT_SSH_FROM:-100.64.0.0/10,fd7a:115c:a1e0::/48}"
SSHD_CONFIG=/etc/ssh/sshd_config
KEYS_FILE=/etc/ssh/bacalt_authorized_keys
SUDOERS_FILE=/etc/sudoers.d/bacalt-admin
MARK_START='# >>> bacalt:remote-access'
MARK_END='# <<< bacalt:remote-access'
KEY_RE='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,2}( [^[:cntrl:]]*)?$'
CIDR_RE='^[0-9A-Fa-f:.]+/[0-9]{1,3}$'
case "$(uname -s)" in
  Darwin) OS=mac; STATE_FILE=/var/db/bacalt-remote-access.state ;;
  Linux) OS=linux; STATE_FILE=/var/lib/bacalt-remote-access.state ;;
  *) echo "This script works on a Mac or Linux. On Windows, use remote-access.ps1."; exit 1 ;;
esac

fail() {
  printf '\nRemote access stopped: %s\n' "$*" >&2
  exit 1
}

usage() {
  echo "Use: remote-access.sh on 'ssh-ed25519 AAAA... name'   or   remote-access.sh off"
}

random_password() {
  head -c 24 /dev/urandom | base64 | tr -d '\n/+='
}

find_sshd() {
  local p
  for p in /usr/sbin/sshd /usr/bin/sshd /usr/local/sbin/sshd; do
    if [ -x "$p" ]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

state_get() {
  if [ -f "$STATE_FILE" ]; then
    sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1
  fi
}

# Prints sshd_config without the blocks this script added.
strip_blocks() {
  awk -v s="$MARK_START" -v e="$MARK_END" '
    index($0, s) == 1 { skip = 1; next }
    skip && index($0, e) == 1 { skip = 0; next }
    !skip
  '
}

# Adds the blocks to a stripped sshd_config. sshd uses the first value it reads
# for each setting, so the password setting goes first. Settings after a Match
# line belong to that Match, so bacalt-admin's block goes before the first one.
add_blocks() {
  awk -v s="$MARK_START" -v e="$MARK_END" -v account="$ACCOUNT" -v from="$FROM" -v keys="$KEYS_FILE" '
    function global_block() {
      print s " global >>>"
      print "# Added by BacAlt remote-access.sh. SSH accepts keys, never passwords."
      print "PasswordAuthentication no"
      print "KbdInteractiveAuthentication no"
      print e " global <<<"
    }
    function account_block() {
      print s " >>>"
      print "# Added by BacAlt remote-access.sh. " account " signs in only with the keys in"
      print "# " keys ", only from the BacAlt network."
      print "Match User " account " Address " from
      print "    PubkeyAuthentication yes"
      print "    AuthorizedKeysFile " keys
      print "Match User " account
      print "    PubkeyAuthentication no"
      print e " <<<"
    }
    NR == 1 { global_block() }
    !placed && tolower($0) ~ /^[ \t]*match[ \t]/ { account_block(); placed = 1 }
    { print }
    END {
      if (NR == 0) global_block()
      if (!placed) account_block()
    }
  '
}

# Writes the new sshd_config in place, so it keeps its owner and mode, and puts
# the old one back if sshd rejects the new one.
write_config() {
  local mode="$1" sshd="$2" new backup err
  new="$(mktemp)"
  if [ "$mode" = on ]; then
    strip_blocks < "$SSHD_CONFIG" | add_blocks > "$new"
  else
    strip_blocks < "$SSHD_CONFIG" > "$new"
  fi
  if cmp -s "$new" "$SSHD_CONFIG"; then
    rm -f "$new"
    return 0
  fi
  backup="$SSHD_CONFIG.bacalt-backup"
  cp -p "$SSHD_CONFIG" "$backup"
  cat "$new" > "$SSHD_CONFIG"
  rm -f "$new"
  if ! err="$("$sshd" -t 2>&1)"; then
    cat "$backup" > "$SSHD_CONFIG"
    rm -f "$backup"
    fail "sshd rejected the new settings, so $SSHD_CONFIG is unchanged: $err"
  fi
  rm -f "$backup"
}

# Stops on the README's example key, which people paste unchanged.
check_example() {
  local key
  for key in "$@"; do
    case "$key" in
      *'AAAA...'*) fail "this is the example key from the instructions, not a real one. Replace 'ssh-ed25519 AAAA... name' with the admin's public key: the one line from their .pub file, which starts with ssh-ed25519. Ask the admin to send it." ;;
    esac
  done
}

# Checks every key before anything changes, and shows each one's fingerprint.
check_keys() {
  local key one
  one="$(mktemp)"
  echo "Keys that can sign in:"
  for key in "$@"; do
    if ! [[ "$key" =~ $KEY_RE ]]; then
      rm -f "$one"
      fail "this isn't a public SSH key: '${key:0:40}'. Pass the one line from the admin's .pub file, in quotes."
    fi
    printf '%s\n' "$key" > "$one"
    if command -v ssh-keygen >/dev/null 2>&1; then
      if ! ssh-keygen -l -f "$one" > "$one.print" 2>/dev/null; then
        rm -f "$one" "$one.print"
        fail "ssh-keygen can't read this key: '${key:0:40}'."
      fi
      echo "  $(cat "$one.print")"
    else
      echo "  ${key:0:60}..."
    fi
  done
  rm -f "$one" "$one.print"
}

write_keys() {
  local new
  new="$(mktemp)"
  printf '%s\n' "$@" > "$new"
  chown root "$new"
  chmod 644 "$new"
  mv -f "$new" "$KEYS_FILE"
}

write_sudoers() {
  local new
  new="$(mktemp)"
  printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$ACCOUNT" > "$new"
  if ! visudo -cf "$new" >/dev/null; then
    rm -f "$new"
    fail "visudo rejected the sudo rule for $ACCOUNT."
  fi
  mkdir -p "$(dirname "$SUDOERS_FILE")"
  chown root "$new"
  chmod 440 "$new"
  mv -f "$new" "$SUDOERS_FILE"
}

add_account() {
  if [ "$OS" = mac ]; then
    if ! id "$ACCOUNT" >/dev/null 2>&1; then
      sysadminctl -addUser "$ACCOUNT" -fullName "BacAlt remote access" -password "$(random_password)" -admin >/dev/null 2>&1 || true
      id "$ACCOUNT" >/dev/null 2>&1 || fail "macOS didn't create the $ACCOUNT account."
      createhomedir -c -u "$ACCOUNT" >/dev/null 2>&1 || true
    fi
    dseditgroup -o edit -a "$ACCOUNT" -t user admin >/dev/null
    # When Remote Login is limited to some accounts, add this one.
    if dseditgroup -o read com.apple.access_ssh >/dev/null 2>&1; then
      dseditgroup -o edit -a "$ACCOUNT" -t user com.apple.access_ssh >/dev/null
    fi
  else
    if ! id "$ACCOUNT" >/dev/null 2>&1; then
      useradd -m -s /bin/bash -c "BacAlt remote access" "$ACCOUNT"
    fi
    printf '%s:%s\n' "$ACCOUNT" "$(random_password)" | chpasswd
  fi
}

remove_account() {
  if ! id "$ACCOUNT" >/dev/null 2>&1; then
    return 0
  fi
  pkill -KILL -u "$ACCOUNT" 2>/dev/null || true
  if [ "$OS" = mac ]; then
    sysadminctl -deleteUser "$ACCOUNT" >/dev/null 2>&1 || true
  else
    userdel -r "$ACCOUNT" 2>/dev/null || userdel "$ACCOUNT" 2>/dev/null || true
  fi
  if id "$ACCOUNT" >/dev/null 2>&1; then
    fail "couldn't delete the $ACCOUNT account."
  fi
}

install_sshd() {
  echo "Installing the OpenSSH server..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y -qq openssh-server >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq openssh-server >/dev/null; }
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q openssh-server >/dev/null
  elif command -v pacman >/dev/null 2>&1; then
    pacman -S --noconfirm --needed openssh >/dev/null
  elif command -v zypper >/dev/null 2>&1; then
    zypper -n -q install openssh-server >/dev/null
  else
    fail "install the OpenSSH server with this computer's package manager, then run this again."
  fi
}

ssh_unit() {
  if systemctl cat ssh.service >/dev/null 2>&1; then echo ssh; else echo sshd; fi
}

# Starts sshd, or restarts it so it reads the new settings.
start_sshd() {
  if [ "$OS" = mac ]; then
    # macOS starts sshd for each connection, so it reads the new settings.
    launchctl enable system/com.openssh.sshd
    launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist 2>/dev/null || true
    launchctl print system/com.openssh.sshd >/dev/null 2>&1 ||
      fail "macOS didn't turn on Remote Login. Turn it on in System Settings, General, Sharing, then run this again."
    return 0
  fi
  command -v systemctl >/dev/null 2>&1 || fail "this computer doesn't use systemd. Start sshd yourself, then run this again."
  local unit
  unit="$(ssh_unit)"
  if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
    # Ubuntu 22.10 and later start sshd when the first connection comes in.
    systemctl try-restart ssh.service
  else
    systemctl enable --now "$unit.service" >/dev/null
    systemctl restart "$unit.service"
  fi
}

ufw_active() {
  command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

ufw_remove_rules() {
  local n
  if ! command -v ufw >/dev/null 2>&1; then
    return 0
  fi
  for n in $(ufw status numbered 2>/dev/null | sed -n 's/^\[ *\([0-9][0-9]*\)\].*bacalt-remote-access.*/\1/p' | sort -rn); do
    ufw --force delete "$n" >/dev/null
  done
}

cmd_on() {
  [ $# -gt 0 ] || { usage; fail "give at least one public SSH key."; }
  local cidrs c sshd was_on installed host
  [ -n "$FROM" ] || fail "BACALT_SSH_FROM is empty."
  IFS=, read -r -a cidrs <<< "$FROM"
  for c in "${cidrs[@]}"; do
    [[ "$c" =~ $CIDR_RE ]] || fail "BACALT_SSH_FROM has '$c', which isn't an address range like 100.64.0.0/10."
  done
  check_example "$@"
  check_keys "$@"

  # Remember how the SSH server was, once, so "off" can put it back.
  if [ ! -f "$STATE_FILE" ]; then
    was_on=0
    installed=0
    if [ "$OS" = mac ]; then
      if launchctl print system/com.openssh.sshd >/dev/null 2>&1; then was_on=1; fi
    elif ! find_sshd >/dev/null; then
      installed=1
    fi
    mkdir -p "$(dirname "$STATE_FILE")"
    printf 'remote_login_was_on=%s\ninstalled_sshd=%s\n' "$was_on" "$installed" > "$STATE_FILE"
  fi

  if ! sshd="$(find_sshd)"; then
    [ "$OS" = linux ] || fail "this Mac has no sshd."
    install_sshd
    sshd="$(find_sshd)" || fail "the OpenSSH server didn't install."
  fi
  if [ "$OS" = linux ]; then mkdir -p /run/sshd; fi
  ssh-keygen -A >/dev/null

  write_keys "$@"
  add_account
  write_sudoers
  write_config on "$sshd"
  start_sshd
  if [ "$OS" = linux ] && ufw_active; then
    ufw_remove_rules
    for c in "${cidrs[@]}"; do
      ufw allow proto tcp from "$c" to any port 22 comment bacalt-remote-access >/dev/null
    done
  fi

  host="$(hostname -s | tr '[:upper:]' '[:lower:]')"
  echo ""
  echo "Remote access is on. From a computer on the BacAlt network, connect with:"
  echo ""
  echo "  ssh $ACCOUNT@$host"
  echo ""
  echo "Use this computer's name from the Tailscale menu if it differs from $host."
  echo "It accepts only the keys above, only from $FROM."
  echo "Password sign-in over SSH is off for every account on this computer."
  echo "To turn remote access off, run the same command with off instead of on and the key."
}

cmd_off() {
  if [ "${SUDO_USER:-}" = "$ACCOUNT" ]; then
    fail "you're signed in as $ACCOUNT, and removing it would end this session. Run this from another admin account."
  fi
  local sshd was_on installed
  was_on="$(state_get remote_login_was_on)"
  installed="$(state_get installed_sshd)"
  if sshd="$(find_sshd)" && [ -f "$SSHD_CONFIG" ]; then
    write_config off "$sshd"
  fi
  rm -f "$KEYS_FILE" "$SUDOERS_FILE"
  remove_account
  ufw_remove_rules
  if [ "$OS" = mac ]; then
    if [ "$was_on" = 0 ]; then
      launchctl bootout system/com.openssh.sshd 2>/dev/null || true
      launchctl disable system/com.openssh.sshd
    fi
  elif command -v systemctl >/dev/null 2>&1 && [ -n "${sshd:-}" ]; then
    if [ "$installed" = 1 ]; then
      systemctl disable --now ssh.socket >/dev/null 2>&1 || true
      systemctl disable --now "$(ssh_unit).service" >/dev/null 2>&1 || true
    else
      systemctl try-restart "$(ssh_unit).service" || true
    fi
  fi
  rm -f "$STATE_FILE"
  echo "Remote access is off. The $ACCOUNT account, its keys and the SSH settings this script added are gone."
}

main() {
  case "$MODE" in
    on|off) ;;
    *) usage; exit 2 ;;
  esac
  if [ "$(id -u)" -ne 0 ]; then
    fail "this changes the computer's SSH settings, so it needs sudo. Paste the command again with sudo before bash."
  fi
  if [ "$MODE" = on ]; then cmd_on "$@"; else cmd_off; fi
}

main "$@"; exit $?
