#!/bin/bash
# Connects a Mac or a Linux computer to the BacAlt network, the private
# Tailscale network (tailnet) run by BacAlt's own login server.
#
# To set up, paste this into a terminal:
#
#   curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.sh | bash
#
# To go back to Tailscale's own login server:
#
#   curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.sh | bash -s -- reset
#
# Commands:
#
#   setup [URL]  Point Tailscale at the login server, start Tailscale and sign
#                in. URL defaults to $BACALT_LOGIN_SERVER, then https://hs.bacalt.ai.
#   reset        Remove the login server setting. Signed-in accounts stay.
#
# On a Mac it sets Tailscale's LoginURL system policy, the same setting an MDM
# profile would set, for both the App Store and the Standalone app. The policy
# needs no admin rights, and the Tailscale app's own "Log in" button then uses
# the BacAlt server too. On Linux it runs `tailscale login --login-server`.
# Running it again is safe.
#
# test/tailscale.sh sets BACALT_TAILSCALE_APP, BACALT_TAILSCALE_CLI,
# BACALT_TAILSCALE_APPSTORE_PREFS and BACALT_NO_OPEN so it never touches the
# real Tailscale app.

set -euo pipefail

DEFAULT_SERVER="https://hs.bacalt.ai"
MODE="${1:-setup}"
SERVER="${2:-${BACALT_LOGIN_SERVER:-$DEFAULT_SERVER}}"
SERVER="${SERVER%/}"
APP="${BACALT_TAILSCALE_APP:-/Applications/Tailscale.app}"
# The App Store app reads its preferences by bundle id, the Standalone app
# from this plist path. Tailscale's MDM docs give both forms.
APPSTORE_PREFS="${BACALT_TAILSCALE_APPSTORE_PREFS:-io.tailscale.ipn.macos}"
STANDALONE_PREFS="$HOME/Library/Preferences/io.tailscale.ipn.macsys.plist"
WAIT_INSTALL_SECONDS=1200
WAIT_START_SECONDS=300

STEP=0
STEPS=0
CLI=()

step() {
  STEP=$((STEP + 1))
  printf '\n[%d/%d] %s\n' "$STEP" "$STEPS" "$*"
}

info() {
  printf '      %s\n' "$*"
}

die() {
  printf '\nSetup stopped: %s\n' "$*"
  exit 1
}

open_url() {
  [ -z "${BACALT_NO_OPEN:-}" ] || return 0
  if command -v open >/dev/null 2>&1; then
    open "$1" >/dev/null 2>&1 || true
  elif command -v xdg-open >/dev/null 2>&1 && [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    xdg-open "$1" >/dev/null 2>&1 || true
  fi
}

# Prints the first string field named $1 from Tailscale's indented JSON, one
# field per line. `status --json` indents with spaces, `debug prefs` with tabs.
json_field() {
  sed -n "s/^[[:space:]]*\"$1\": *\"\\([^\"]*\\)\".*/\\1/p" | head -n 1
}

# These print nothing, and still succeed, while Tailscale isn't running.
backend_state() {
  { "${CLI[@]}" status --json 2>/dev/null || true; } | json_field BackendState
}

control_url() {
  local url
  url="$({ "${CLI[@]}" debug prefs 2>/dev/null || true; } | json_field ControlURL)"
  printf '%s' "${url%/}"
}

connected_here() {
  [ "$(backend_state)" = "Running" ] && [ "$(control_url)" = "$SERVER" ]
}

# Waits until Tailscale answers. Returns 1 if it doesn't within $1 seconds.
wait_for_tailscale() {
  local limit="$1" waited=0 hinted=0
  until [ -n "$(backend_state)" ]; do
    if [ "$waited" -ge "$limit" ]; then
      [ "$hinted" = 0 ] || printf '\n'
      return 1
    fi
    if [ "$waited" -ge 10 ] && [ "$hinted" = 0 ]; then
      hinted=1
      info "Waiting for Tailscale to start. If it asks you to allow a VPN"
      info "configuration or a system extension, click Allow."
      printf '      '
    elif [ "$hinted" = 1 ]; then
      printf '.'
    fi
    sleep 2
    waited=$((waited + 2))
  done
  [ "$hinted" = 0 ] || printf '\n'
}

# Runs `tailscale login`, shows its output and opens the sign-in link.
sign_in() {
  local current state rc=0
  state="$(backend_state)"
  current="$(control_url)"
  if [ "$state" = "Running" ] && [ "$current" = "$SERVER" ]; then
    info "Already signed in to $SERVER. Nothing to do."
    return 0
  fi
  if [ "$state" = "Running" ] && [ -n "$current" ]; then
    info "Tailscale is signed in to another network ($current)."
    info "The BacAlt network is added as a second account. You can switch"
    info "between them from the Tailscale menu."
  fi
  info "Your browser opens a sign-in page. Sign in with your bacalt.bio"
  info "Google account. This window waits until you're done."
  printf '\n'
  "$@" login --login-server="$SERVER" --timeout=15m 2>&1 | {
    opened=0
    while IFS= read -r line; do
      line="${line#"${line%%[![:space:]]*}"}"
      [ -n "$line" ] || continue
      info "$line"
      case "$line" in
        https://*)
          if [ "$opened" = 0 ]; then
            opened=1
            open_url "${line%%[[:space:]]*}"
          fi
          ;;
      esac
    done
  } || rc=$?
  [ "$rc" = 0 ] || die "signing in didn't finish. Run the command again to retry."
  connected_here || die "Tailscale still isn't connected to $SERVER. Run the command again, or ask IT."
}

finish() {
  local name ip
  # Self comes before Peer in the JSON, so the first HostName is this machine's.
  name="$({ "${CLI[@]}" status --json 2>/dev/null || true; } | json_field HostName)"
  ip="$({ "${CLI[@]}" ip -4 2>/dev/null || true; } | head -n 1)"
  printf '\nDone. %s is on the BacAlt network' "$1"
  if [ -n "$name" ] && [ -n "$ip" ]; then
    printf ' as %s (%s)' "$name" "$ip"
  fi
  printf '.\n'
}

setup_mac() {
  STEPS=4
  CLI=("${BACALT_TAILSCALE_CLI:-$APP/Contents/MacOS/Tailscale}")
  printf 'Connecting this Mac to the BacAlt network (%s)...\n' "$SERVER"

  step "Checking for the Tailscale app"
  if [ ! -d "$APP" ]; then
    info "Tailscale isn't installed. Your browser opens its download page."
    info "Download Tailscale for Mac, either version, and install it."
    info "This window waits until it's installed."
    open_url "https://tailscale.com/download/mac"
    local waited=0
    printf '      '
    until [ -d "$APP" ]; do
      [ "$waited" -lt "$WAIT_INSTALL_SECONDS" ] || { printf '\n'; die "Tailscale wasn't installed within 20 minutes. Install it, then run the command again."; }
      printf '.'
      sleep 5
      waited=$((waited + 5))
    done
    printf '\n'
  fi
  local version
  version="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist" 2>/dev/null || true)"
  info "Found Tailscale${version:+ $version}."

  step "Setting the BacAlt login server"
  local prefs
  for prefs in "$APPSTORE_PREFS" "$STANDALONE_PREFS"; do
    defaults write "$prefs" LoginURL -string "$SERVER" || die "couldn't save the login server setting."
    [ "$(defaults read "$prefs" LoginURL 2>/dev/null)" = "$SERVER" ] || die "the login server setting didn't stick. Ask IT."
  done
  info "Tailscale now signs in at $SERVER."

  step "Starting Tailscale"
  [ -n "${BACALT_NO_OPEN:-}" ] || open "$APP" || die "couldn't start Tailscale. Open it from your Applications folder, then run the command again."
  wait_for_tailscale "$WAIT_START_SECONDS" || die "Tailscale didn't start. Open it from your Applications folder, finish its first-run steps, then run the command again."
  info "Tailscale is running."

  step "Signing in to the BacAlt network"
  sign_in "${CLI[@]}"
  finish "This Mac"
}

reset_mac() {
  printf 'Removing the BacAlt login server setting from Tailscale...\n'
  local prefs
  for prefs in "$APPSTORE_PREFS" "$STANDALONE_PREFS"; do
    defaults delete "$prefs" LoginURL >/dev/null 2>&1 || true
    ! defaults read "$prefs" LoginURL >/dev/null 2>&1 || die "couldn't remove the setting from $prefs. Ask IT."
  done
  printf '\nDone. Tailscale signs in at its own server again.\n'
  printf 'Your BacAlt account stays in the Tailscale menu. To remove it, pick it there and click Log out.\n'
}

setup_linux() {
  STEPS=3
  local sudo=()
  [ "$(id -u)" = 0 ] || sudo=(sudo)
  local cli="${BACALT_TAILSCALE_CLI:-tailscale}"
  CLI=("$cli")
  printf 'Connecting this computer to the BacAlt network (%s)...\n' "$SERVER"

  step "Checking for Tailscale"
  command -v "$cli" >/dev/null 2>&1 || die "Tailscale isn't installed. Install it with
      curl -fsSL https://tailscale.com/install.sh | sh
then run this command again."
  info "Found $("$cli" version 2>/dev/null | head -n 1)."

  step "Starting Tailscale"
  if [ -z "$(backend_state)" ] && command -v systemctl >/dev/null 2>&1; then
    info "Starting the Tailscale service. It may ask for your password."
    "${sudo[@]}" systemctl enable --now tailscaled >/dev/null 2>&1 || true
  fi
  wait_for_tailscale 30 || die "the Tailscale service isn't running. Start it with: sudo systemctl enable --now tailscaled"
  info "Tailscale is running."

  step "Signing in to the BacAlt network"
  [ "${#sudo[@]}" = 0 ] || info "Signing in needs admin rights, so it may ask for your password."
  sign_in "${sudo[@]}" "$cli"
  finish "This computer"
}

main() {
  case "$MODE" in
    setup | reset) ;;
    *) die "unknown command '$MODE'. Use setup or reset." ;;
  esac
  case "$SERVER" in
    https://*) ;;
    *) die "the login server must start with https:// (got '$SERVER')." ;;
  esac
  case "$(uname -s)" in
    Darwin)
      if [ "$MODE" = setup ]; then setup_mac; else reset_mac; fi
      ;;
    Linux)
      if [ "$MODE" = setup ]; then
        setup_linux
      else
        printf 'Linux keeps the login server with each account, so there is no setting to remove.\n'
        printf 'To leave the BacAlt network, run: sudo tailscale logout\n'
      fi
      ;;
    *) die "this script is for Mac and Linux. On Windows, use the PowerShell command from https://github.com/bacaltHQ/install." ;;
  esac
}

main; exit $?
