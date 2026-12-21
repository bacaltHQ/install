#!/bin/bash
# Tests tailscale.sh against a fake Tailscale, on a Mac or Linux. It never
# touches the real Tailscale app, its settings or its network: the fake app,
# its CLI and both preference files live in a throwaway folder.
#
#   test/tailscale.sh

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
export BACALT_NO_OPEN=1
unset BACALT_LOGIN_SERVER
APP="$TMP/Tailscale.app"
FAKE_STATE="$TMP/fake-state"
FAKE_LOG="$TMP/fake-calls.log"
OUT="$TMP/out.log"
FAILED=0
mkdir -p "$HOME/Library/Preferences" "$APP/Contents/MacOS"

case "$(uname -s)" in
  Darwin)
    OS=mac
    CLI="$APP/Contents/MacOS/Tailscale"
    export BACALT_TAILSCALE_APP="$APP"
    export BACALT_TAILSCALE_APPSTORE_PREFS="$HOME/Library/Preferences/io.tailscale.ipn.macos.plist"
    ;;
  Linux)
    OS=linux
    CLI="$TMP/tailscale"
    export BACALT_TAILSCALE_CLI="$CLI"
    ;;
  *) echo "Run this on a Mac or Linux."; exit 1 ;;
esac

# The fake CLI keeps "state control-url" in $FAKE_STATE. Its paths are written
# in, because sudo drops the environment on Linux.
cat >"$CLI" <<EOF
#!/bin/bash
read -r state url <"$FAKE_STATE"
echo "\$*" >>"$FAKE_LOG"
case "\$1" in
  status)
    [ "\$state" != down ] || exit 1
    printf '{\n  "Version": "1.90.0",\n  "BackendState": "%s",\n  "Self": {\n    "HostName": "test-host"\n  },\n  "Peer": {\n    "x": {\n      "HostName": "peer"\n    }\n  }\n}\n' "\$state"
    ;;
  debug) printf '{\n\t"ControlURL": "%s",\n\t"WantRunning": true\n}\n' "\$url" ;;
  ip) echo 100.64.0.9 ;;
  version) echo 1.90.0 ;;
  login)
    server="\${2#--login-server=}"
    [ ! -e "$TMP/login-fails" ] || { echo "backend error: timed out" >&2; exit 1; }
    printf 'To authenticate, visit:\n\n\t%s/register/abc\n\n' "\$server" >&2
    echo "Running \$server" >"$FAKE_STATE"
    echo "Success." >&2
    ;;
esac
EOF
chmod +x "$CLI"
cat >"$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleShortVersionString</key>
  <string>1.90.0</string>
</dict>
</plist>
EOF

pass() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILED=1; }
check() {
  local description="$1"
  shift
  if "$@"; then pass "$description"; else fail "$description"; fi
}
said() { grep -qF -- "$1" "$OUT"; }
called() { grep -qF -- "$1" "$FAKE_LOG" 2>/dev/null; }
not_called() { ! called "$1"; }
pref() { defaults read "$1" LoginURL 2>/dev/null; }
equals() { [ "$1" = "$2" ]; }
fresh() {
  echo "$1 $2" >"$FAKE_STATE"
  rm -f "$FAKE_LOG" "$TMP/login-fails"
}
run() { bash "$ROOT/tailscale.sh" "$@" >"$OUT" 2>&1; }
run_with_env() { BACALT_LOGIN_SERVER=https://hs.example.org run; }
run_fails() { ! run "$@"; }
run_piped() { bash <"$ROOT/tailscale.sh" >"$OUT" 2>&1; }

if [ "$OS" = mac ]; then
  APPSTORE="$BACALT_TAILSCALE_APPSTORE_PREFS"
  STANDALONE="$HOME/Library/Preferences/io.tailscale.ipn.macsys.plist"
  steps=4
  machine="This Mac"
else
  steps=3
  machine="This computer"
fi

echo "== setup on a fresh install ($OS)"
fresh NeedsLogin ""
check "setup succeeds" run
check "it shows each step" said "[$steps/$steps] Signing in to the BacAlt network"
check "it signs in at hs.bacalt.ai" called "login --login-server=https://hs.bacalt.ai --timeout=15m"
check "it shows the sign-in link" said "https://hs.bacalt.ai/register/abc"
check "it reports the machine name and address" said "Done. $machine is on the BacAlt network as test-host (100.64.0.9)."
if [ "$OS" = mac ]; then
  check "it sets LoginURL for the App Store app" equals "$(pref "$APPSTORE")" "https://hs.bacalt.ai"
  check "it sets LoginURL for the Standalone app" equals "$(pref "$STANDALONE")" "https://hs.bacalt.ai"
  check "it finds the app version" said "Found Tailscale 1.90.0."
fi

echo "== setup again"
rm -f "$FAKE_LOG"
check "setup succeeds" run
check "it sees it's already signed in" said "Already signed in to https://hs.bacalt.ai"
check "it doesn't sign in twice" not_called "login"

echo "== setup while signed in to another network"
fresh Running https://controlplane.tailscale.com
check "setup succeeds" run
check "it says the other account stays" said "Tailscale is signed in to another network (https://controlplane.tailscale.com)."
check "it adds the BacAlt account" called "login --login-server=https://hs.bacalt.ai"

echo "== setup with another server"
fresh NeedsLogin ""
check "setup succeeds" run setup https://hs.example.com/
check "it drops the trailing slash" called "login --login-server=https://hs.example.com --timeout"
[ "$OS" != mac ] || check "it saves the other server" equals "$(pref "$STANDALONE")" "https://hs.example.com"
fresh NeedsLogin ""
check "setup takes the server from BACALT_LOGIN_SERVER" run_with_env
check "it signs in there" called "login --login-server=https://hs.example.org"

echo "== failures"
fresh NeedsLogin ""
touch "$TMP/login-fails"
check "a failed sign-in fails setup" run_fails
check "it says how to retry" said "Setup stopped: signing in didn't finish."
fresh NeedsLogin ""
check "a non-https server is refused" run_fails setup http://hs.example.com
check "an unknown command is refused" run_fails install

echo "== piped into bash, like the README command"
fresh NeedsLogin ""
check "setup succeeds from a pipe" run_piped
check "it finishes" said "Done."

echo "== reset"
check "reset succeeds" run reset
if [ "$OS" = mac ]; then
  check "it removes LoginURL for the App Store app" equals "$(pref "$APPSTORE")" ""
  check "it removes LoginURL for the Standalone app" equals "$(pref "$STANDALONE")" ""
  check "reset again succeeds" run reset
else
  check "it explains how to leave on Linux" said "sudo tailscale logout"
fi

echo "== the Windows bundle"
BUNDLE="$ROOT/tailscale-windows-setup"
crlf_only() { ! LC_ALL=C grep -q $'[^\r]$' "$1" && [ "$(tail -c 2 "$1" | od -An -c | tr -d ' ')" = '\r\n' ]; }
ascii_only() { ! LC_ALL=C grep -q $'[^\t\r -~]' "$1"; }
for file in Setup-Tailscale-Server.reg Reset-Tailscale-Server.reg README.txt; do
  check "$file uses CRLF on every line" crlf_only "$BUNDLE/$file"
  check "$file is ASCII" ascii_only "$BUNDLE/$file"
done
for file in Setup-Tailscale-Server.reg Reset-Tailscale-Server.reg; do
  check "$file starts with the Registry Editor header" equals "$(head -n 1 "$BUNDLE/$file")" $'Windows Registry Editor Version 5.00\r'
done
check "the setup file sets LoginURL" grep -qF '"LoginURL"="https://hs.bacalt.ai"' "$BUNDLE/Setup-Tailscale-Server.reg"
check "the reset file removes LoginURL" grep -qF '"LoginURL"=-' "$BUNDLE/Reset-Tailscale-Server.reg"
check "tailscale.ps1 is ASCII" ascii_only "$ROOT/tailscale.ps1"

echo ""
if [ "$FAILED" = 0 ]; then
  echo "All tests passed."
else
  echo "Some tests failed."
  exit 1
fi
