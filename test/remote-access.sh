#!/bin/bash
# Tests remote-access.sh on a Mac or Linux. It turns on the real SSH server,
# adds the bacalt-admin account and edits /etc/ssh/sshd_config, so it runs only
# on a throwaway machine: it refuses to run unless CI is true, as it is on
# GitHub Actions. It needs passwordless sudo.
#
#   test/remote-access.sh
#
# The script accepts keys only from the loopback addresses here, so the test
# can sign in from this machine.

set -uo pipefail

if [ "${CI:-}" != true ]; then
  echo "This test changes the computer's SSH settings and accounts. Run it on CI only."
  exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SCRIPT="$ROOT/remote-access.sh"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
OUT="$TMP/out.log"
FROM='127.0.0.1/32,::1/128'
CONFIG=/etc/ssh/sshd_config
FAILED=0

pass() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; FAILED=1; }
check() {
  local description="$1"
  shift
  if "$@"; then pass "$description"; else fail "$description"; fi
}
said() { grep -qF -- "$1" "$OUT"; }
# The output file belongs to this user, not root, on purpose.
# shellcheck disable=SC2024
run() { sudo env BACALT_SSH_FROM="$FROM" bash "$SCRIPT" "$@" >"$OUT" 2>&1; }
login() {
  ssh -i "$1" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR bacalt-admin@127.0.0.1 "$2"
}
cannot_login() { ! login "$1" true </dev/null >/dev/null 2>&1; }
sshd_bin() { for p in /usr/sbin/sshd /usr/bin/sshd; do if [ -x "$p" ]; then echo "$p"; return; fi; done; }
# The setting sshd uses for this user and address, in lower case.
setting() {
  sudo "$(sshd_bin)" -T -C "user=$1,host=test,addr=$2" 2>/dev/null |
    awk -v k="$3" 'tolower($1) == k { $1 = ""; sub(/^ /, ""); print tolower($0); exit }'
}
equals() { [ "$1" = "$2" ]; }
config_hash() { if [ -f "$CONFIG" ]; then sudo cat "$CONFIG" | shasum | cut -d' ' -f1; else echo none; fi; }
count_marks() { sudo grep -c "^# >>> bacalt:remote-access$1" "$CONFIG"; }
no_account() { ! id bacalt-admin >/dev/null 2>&1; }
remote_login_on() { sudo launchctl print system/com.openssh.sshd >/dev/null 2>&1; }

ssh-keygen -q -t ed25519 -N '' -C 'first test key' -f "$TMP/key1"
ssh-keygen -q -t ed25519 -N '' -C 'second test key' -f "$TMP/key2"
KEY1="$(cat "$TMP/key1.pub")"
KEY2="$(cat "$TMP/key2.pub")"
ME="$(id -un)"
CONFIG_BEFORE="$(config_hash)"
case "$(uname -s)" in
  Darwin) OS=mac; if remote_login_on; then LOGIN_BEFORE=on; else LOGIN_BEFORE=off; fi ;;
  *) OS=linux; if [ -n "$(sshd_bin)" ]; then SSHD_BEFORE=yes; else SSHD_BEFORE=no; fi ;;
esac

echo "== refusals"
bash "$SCRIPT" on "$KEY1" >"$OUT" 2>&1
check "on without sudo stops" equals "$?" 1
check "on without sudo says to use sudo" said "needs sudo"
run on 'command="echo hi" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA'
check "a key with options stops" equals "$?" 1
check "the bad key leaves sshd_config alone" equals "$(config_hash)" "$CONFIG_BEFORE"
check "the bad key creates no account" no_account
run on 'ssh-ed25519 AAAA... name'
check "the example key stops" equals "$?" 1
check "the example key says it's the example" said "example key"
check "the example key leaves sshd_config alone" equals "$(config_hash)" "$CONFIG_BEFORE"
run on
check "on without a key stops" equals "$?" 1

echo "== on"
run on "$KEY1"
check "on finishes" equals "$?" 0
check "on says it's on" said "Remote access is on."
check "on shows the key's fingerprint" said "first test key"
check "the key signs in as bacalt-admin" equals "$(login "$TMP/key1" 'id -un' </dev/null 2>/dev/null)" bacalt-admin
check "bacalt-admin has passwordless sudo" equals "$(login "$TMP/key1" 'sudo -n id -un' </dev/null 2>/dev/null)" root
check "another key can't sign in" cannot_login "$TMP/key2"
check "the key works from an allowed address" equals "$(setting bacalt-admin 127.0.0.1 pubkeyauthentication)" yes
check "the key file is BacAlt's own" equals "$(setting bacalt-admin 127.0.0.1 authorizedkeysfile)" /etc/ssh/bacalt_authorized_keys
check "keys don't work from other addresses" equals "$(setting bacalt-admin 192.0.2.10 pubkeyauthentication)" no
check "passwords are off for other accounts" equals "$(setting "$ME" 192.0.2.10 passwordauthentication)" no
check "other accounts keep their own key files" equals "$(setting "$ME" 192.0.2.10 authorizedkeysfile | cut -d' ' -f1)" .ssh/authorized_keys

echo "== on again, with another key"
run on "$KEY2"
check "on again finishes" equals "$?" 0
check "the new key signs in" equals "$(login "$TMP/key2" 'id -un' </dev/null 2>/dev/null)" bacalt-admin
check "the old key no longer signs in" cannot_login "$TMP/key1"
check "sshd_config has one account block" equals "$(count_marks ' >>>')" 1
check "sshd_config has one password block" equals "$(count_marks ' global')" 1

echo "== off"
login "$TMP/key2" 'sudo -n bash -s -- off' <"$SCRIPT" >"$OUT" 2>&1
check "off as bacalt-admin stops" equals "$?" 1
check "off as bacalt-admin says why" said "signed in as bacalt-admin"
run off
check "off finishes" equals "$?" 0
check "off says it's off" said "Remote access is off."
check "the key no longer signs in" cannot_login "$TMP/key2"
check "the account is gone" no_account
check "the key file is gone" test ! -e /etc/ssh/bacalt_authorized_keys
check "the sudo rule is gone" sudo test ! -e /etc/sudoers.d/bacalt-admin
if [ "$CONFIG_BEFORE" = none ]; then
  check "sshd_config has no BacAlt blocks" equals "$(count_marks '')" 0
else
  check "sshd_config is back to how it was" equals "$(config_hash)" "$CONFIG_BEFORE"
fi
if [ "$OS" = mac ]; then
  if remote_login_on; then LOGIN_AFTER=on; else LOGIN_AFTER=off; fi
  check "Remote Login is back to $LOGIN_BEFORE" equals "$LOGIN_AFTER" "$LOGIN_BEFORE"
elif [ "$SSHD_BEFORE" = no ]; then
  check "the SSH server it installed is off" sh -c '! systemctl is-active --quiet ssh.service && ! systemctl is-active --quiet sshd.service'
fi
run off
check "off twice is fine" equals "$?" 0

echo ""
if [ "$FAILED" = 0 ]; then
  echo "All tests passed."
else
  echo "Some tests failed."
  exit 1
fi
