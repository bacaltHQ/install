#!/bin/bash
# Connects a Mac or a Linux computer to the BacAlt network, the private
# Tailscale network (tailnet) run by BacAlt's own login server.
#
# install.sh runs this as its first step, so most people never run it by hand.
# To run only this step, paste this into a terminal:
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
#   connected    Succeed and print the signed-in account when this computer is on
#                the BacAlt network. Fail otherwise. It changes nothing.
#
# On a Mac it sets Tailscale's LoginURL system policy, the same setting an MDM
# profile would set, for both the App Store and the Standalone app. The policy
# needs no admin rights, and the Tailscale app's own "Log in" button then uses
# the BacAlt server too. On Linux it runs `tailscale login --login-server`.
# Running it again is safe. It then shows the signed-in account, and a person at
# the terminal can keep it or sign in with another one.
#
# install.sh sets BACALT_FROM_INSTALLER, which drops the step numbers here, and
# BACALT_ADMIN_CONTACT, who to ask for help. test/tailscale.sh sets BACALT_TAILSCALE_APP, BACALT_TAILSCALE_CLI,
# BACALT_TAILSCALE_APPSTORE_PREFS and BACALT_NO_OPEN so it never touches the
# real Tailscale app.

set -euo pipefail

DEFAULT_SERVER="https://hs.bacalt.ai"
MODE="${1:-setup}"
SERVER="${2:-${BACALT_LOGIN_SERVER:-$DEFAULT_SERVER}}"
SERVER="${SERVER%/}"
EMAIL_DOMAIN="${BACALT_EMAIL_DOMAIN:-bacalt.bio}"
ADMIN="${BACALT_ADMIN_CONTACT:-a BacAlt admin}"
NESTED="${BACALT_FROM_INSTALLER:-}"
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
  if [ -n "$NESTED" ]; then
    printf '  %s\n' "$*"
  else
    printf '\n[%d/%d] %s\n' "$STEP" "$STEPS" "$*"
  fi
}

info() {
  printf '      %s\n' "$*"
}

die() {
  if [ -n "$NESTED" ]; then
    printf '\nNot connected yet: %s\n' "$*"
  else
    printf '\nSetup stopped: %s\n' "$*"
  fi
  exit 1
}

can_ask() {
  [ -t 1 ] && { : </dev/tty; } 2>/dev/null
}

# Shows the question $1 and reads one line into ANSWER, in lower case. Returns 1
# when nobody is at the terminal to answer.
ask() {
  ANSWER=""
  can_ask || return 1
  printf '      %s ' "$1" >/dev/tty
  IFS= read -r ANSWER </dev/tty || { printf '\n' >/dev/tty; return 1; }
  ANSWER="$(printf '%s' "$ANSWER" | tr -d '[:space:]"' | tr '[:upper:]' '[:lower:]')"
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

# Prints the account this computer is signed in with, usually an email address.
# Self comes before User in the JSON, and names its account by UserID. A machine
# that an admin added has no person's account, and Tailscale calls it
# "tagged-devices", so this prints nothing.
account() {
  { "${CLI[@]}" status --json --peers=false 2>/dev/null || true; } | awk '
    done { next }
    /"UserID":/ && id == "" { id = $0; gsub(/[^0-9]/, "", id); next }
    id != "" && index($0, "\"" id "\":") { found = 1 }
    found && /"LoginName":/ { sub(/.*"LoginName": *"/, ""); sub(/".*/, ""); if ($0 != "tagged-devices") print; done = 1 }'
}

# True for an email address outside BacAlt. A name without @ belongs to a
# shared machine that an admin added, so it passes.
wrong_account() {
  case "$1" in
    *@"$EMAIL_DOMAIN") return 1 ;;
    *@*) return 0 ;;
    *) return 1 ;;
  esac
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
login_once() {
  info "Your browser opens a sign-in page. Pick your $EMAIL_DOMAIN Google account,"
  info "not a personal Gmail one."
  info "  - If the page says you can't sign in, you picked the wrong account. Copy"
  info "    the link below into a private browser window and pick the right one."
  info "  - If you don't have a $EMAIL_DOMAIN account, ask $ADMIN for one."
  info "This window waits until you're done."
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
  }
}

# Signs in, using the command in the arguments. Someone already signed in can
# keep that account. A failed sign-in or a wrong account gets another try while
# a person is there to answer.
sign_in() {
  local current who problem
  current="$(control_url)"
  if connected_here; then
    who="$(account)"
    if wrong_account "$who"; then
      info "You're signed in as $who, which isn't a $EMAIL_DOMAIN account."
      info "Sign in again with your $EMAIL_DOMAIN one."
    else
      info "Already signed in to $SERVER${who:+ as $who}."
      ask "Press Return to keep this account, or type new to use another one:" || return 0
      [ "$ANSWER" = new ] || return 0
    fi
  elif [ "$(backend_state)" = "Running" ] && [ -n "$current" ]; then
    info "Tailscale is signed in to another network ($current)."
    info "The BacAlt network is added as a second account. You can switch"
    info "between them from the Tailscale menu."
  fi
  while :; do
    if ! login_once "$@"; then
      problem="signing in didn't finish."
    elif ! connected_here; then
      problem="Tailscale still isn't connected to $SERVER."
    else
      who="$(account)"
      wrong_account "$who" || return 0
      problem="you signed in as $who, which isn't a $EMAIL_DOMAIN account."
    fi
    printf '\n'
    info "That didn't work: $problem"
    ask "Press Return to try again with a new link, or type later to stop here:" ||
      die "$problem Run the command again to retry."
    # 3 tells install.sh that the person chose to stop, so it doesn't ask again.
    [ "$ANSWER" != later ] || { info "Run the command again when you're ready."; exit 3; }
  done
}

finish() {
  local name ip who
  # Self comes before Peer in the JSON, so the first HostName is this machine's.
  name="$({ "${CLI[@]}" status --json 2>/dev/null || true; } | json_field HostName)"
  ip="$({ "${CLI[@]}" ip -4 2>/dev/null || true; } | head -n 1)"
  who="$(account)"
  if [ -n "$NESTED" ]; then
    printf '  %s is on the BacAlt network' "$1"
  else
    printf '\nDone. %s is on the BacAlt network' "$1"
  fi
  if [ -n "$name" ] && [ -n "$ip" ]; then
    printf ' as %s (%s)' "$name" "$ip"
  fi
  printf '.\n'
  [ -z "$who" ] || printf '%sSigned in as %s.\n' "${NESTED:+  }" "$who"
}

setup_mac() {
  STEPS=4
  [ -n "$NESTED" ] || printf 'Connecting this Mac to the BacAlt network (%s)...\n' "$SERVER"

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
    [ "$(defaults read "$prefs" LoginURL 2>/dev/null)" = "$SERVER" ] || die "the login server setting didn't stick. Ask $ADMIN."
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
    ! defaults read "$prefs" LoginURL >/dev/null 2>&1 || die "couldn't remove the setting from $prefs. Ask $ADMIN."
  done
  printf '\nDone. Tailscale signs in at its own server again.\n'
  printf 'Your BacAlt account stays in the Tailscale menu. To remove it, pick it there and click Log out.\n'
}

setup_linux() {
  STEPS=3
  local sudo=()
  [ "$(id -u)" = 0 ] || sudo=(sudo)
  local cli="${BACALT_TAILSCALE_CLI:-tailscale}"
  [ -n "$NESTED" ] || printf 'Connecting this computer to the BacAlt network (%s)...\n' "$SERVER"

  step "Checking for Tailscale"
  if ! command -v "$cli" >/dev/null 2>&1 && can_ask; then
    info "Tailscale isn't installed. Installing it with Tailscale's own installer."
    info "It may ask for your computer password. Nothing shows as you type it."
    curl -fsSL --connect-timeout 10 https://tailscale.com/install.sh | sh || info "Tailscale's installer stopped. The reason is above."
  fi
  command -v "$cli" >/dev/null 2>&1 || die "Tailscale isn't installed. Install it with
      curl -fsSL --connect-timeout 10 https://tailscale.com/install.sh | sh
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
  [ "${#sudo[@]}" = 0 ] || connected_here || info "Signing in needs admin rights, so it may ask for your computer password."
  sign_in ${sudo[@]+"${sudo[@]}"} "$cli"
  finish "This computer"
}

main() {
  case "$MODE" in
    setup | reset | connected) ;;
    *) die "unknown command '$MODE'. Use setup, reset or connected." ;;
  esac
  case "$SERVER" in
    https://*) ;;
    *) die "the login server must start with https:// (got '$SERVER')." ;;
  esac
  case "$(uname -s)" in
    Darwin) CLI=("${BACALT_TAILSCALE_CLI:-$APP/Contents/MacOS/Tailscale}") ;;
    *) CLI=("${BACALT_TAILSCALE_CLI:-tailscale}") ;;
  esac
  if [ "$MODE" = connected ]; then
    connected_here || exit 1
    account
    exit 0
  fi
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
