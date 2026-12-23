#!/bin/bash
# Sets up a Mac or a Linux machine for BacAlt, and keeps the skills and tools up
# to date.
#
# To install, repair, or change an account or the team key, paste this into a
# terminal:
#
#   curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh | bash
#
# Setup has four steps: the BacAlt network (tailscale.sh), GitHub, the team key,
# and the install. Every run goes through all four. A step that's already done
# shows which account it uses, and the person can keep or change it. A step that
# waits for an admin says who to ask and what to send. The person can leave it
# for later, and the steps that don't need it still run. Setup keeps no record of
# its progress: each step checks the real state, so a rerun can start anywhere.
#
# After that, ~/.bacalt/install.sh takes one of these commands:
#
#   setup      Same as the line above.
#   update     Download a new installer and a new snapshot, relink the skills
#              and update the tools. The hourly job and `bacalt update` run this.
#   uninstall  Remove the skills, the tools, the hourly job and ~/.bacalt.
#
# Everything lives in ~/.bacalt:
#
#   bin/gh       The GitHub CLI, downloaded only when gh isn't installed. It signs
#                in through the browser and keeps the sign-in in the keychain.
#   tooling/     The latest snapshot of the private bacaltHQ/tooling repo.
#   runtime/     Node.js for the tools, downloaded only when the one on PATH is
#                too old, and checked against nodejs.org's checksums.
#   install.sh   This script, refreshed from GitHub on every update.
#
# Each folder in ~/.bacalt/tooling/skills is linked into ~/.claude/skills
# (Claude Code) and ~/.agents/skills (Codex), which T3 Code reads. Setup then
# runs Fair Share's setup.sh, which installs Claude Code, Codex and the
# Antigravity CLI if they're missing and connects them to the BacAlt team proxy
# with the person's team key. Then the snapshot's scripts/tools/main.mjs
# installs and checks the tools listed in its tools/tools.json. An hourly job
# runs update: a launchd agent on a Mac, and a systemd user timer, or a crontab
# line, on Linux. No step needs git. Only Tailscale needs admin rights.
#
# test/test.sh sets BACALT_ARCHIVE_DIR, BACALT_INSTALLER_URL, BACALT_REPO,
# BACALT_NO_SCHEDULE, BACALT_GH_DOWNLOAD, BACALT_IGNORE_SYSTEM_NODE,
# FAIRSHARE_URL, FAIRSHARE_KEY and BACALT_FAIRSHARE_SCRIPTS, which serves
# setup.sh from somewhere else. BACALT_SKIP_TOOLS=1 installs the skills
# without the tools, BACALT_SKIP_FAIRSHARE=1 without the team proxy, and
# BACALT_SKIP_NETWORK=1 leaves the BacAlt network alone. test/accounts.sh answers
# setup's questions through a pseudo-terminal, and sets BACALT_POLL_SECONDS and
# BACALT_NO_OPEN, which keeps the browser closed.

set -euo pipefail

INSTALLER_URL="${BACALT_INSTALLER_URL:-https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh}"
INSTALL_LINE="curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh | bash"
REPO="${BACALT_REPO:-bacaltHQ/tooling}"
ORG="bacaltHQ"
# Who people ask for access. This repo is public, so think before naming someone.
ADMIN="${BACALT_ADMIN_CONTACT:-a BacAlt admin}"
ARCHIVE_DIR="${BACALT_ARCHIVE_DIR:-}"
BRANCH="main"
GH_FALLBACK_VERSION="2.108.0"

BASE="$HOME/.bacalt"
SELF="$BASE/install.sh"
SNAPSHOT="$BASE/tooling"
SKILLS_DIR="$SNAPSHOT/skills"
SHA_FILE="$SNAPSHOT/.bacalt-sha"
BIN="$BASE/bin"
RUNTIME="$BASE/runtime"
LABEL="bio.bacalt.tooling-update"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UNIT="bacalt-tooling-update"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
CRON_MARK="# bacalt-tooling-update"
TARGETS=("$HOME/.claude/skills" "$HOME/.agents/skills")
# The BacAlt team proxy, which runs Fair Share. It's on the BacAlt network only.
PROXY="${FAIRSHARE_URL:-https://proxy.tail.bacalt.ai}"
PROXY="${PROXY%/}"
FS_DIR="$HOME/.config/fairshare"
FS_SCRIPTS_FILE="$BASE/fairshare-scripts"
FS_T3_FILE="$BASE/fairshare-t3"
T3_HOME="${T3CODE_HOME:-$HOME/.t3}"
FS_SCRIPTS_PATTERN='^https://raw\.githubusercontent\.com/isinghmitesh/cli-proxy-plugins/fairshare-v[0-9]+\.[0-9]+\.[0-9]+/fairshare/$'

case "$(uname -s)" in
  Darwin)
    OS="mac"
    MACHINE="This Mac"
    LOG="$HOME/Library/Logs/bacalt-tooling.log"
    ;;
  Linux)
    OS="linux"
    MACHINE="This computer"
    LOG="${XDG_STATE_HOME:-$HOME/.local/state}/bacalt/tooling.log"
    ;;
  *)
    OS="other"
    MACHINE="This computer"
    LOG="$BASE/tooling.log"
    ;;
esac

export PATH="$BIN:/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

say() {
  if [ -t 1 ]; then
    printf '%s\n' "$*"
  else
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
  fi
}

die() {
  say ""
  say "Setup stopped: $*"
  exit 1
}

# ---- Questions ----
# Questions go to /dev/tty, because stdin is this script when curl pipes it into
# bash. Without a person at a terminal, as in the hourly job, in tests or when an
# agent runs setup, every question fails and the caller carries on without one.

can_ask() {
  [ -t 1 ] && { : </dev/tty; } 2>/dev/null
}

# Shows the question $1 and reads one line into ANSWER, in lower case. Returns 1
# when nobody can answer.
ask() {
  ANSWER=""
  can_ask || return 1
  printf '%s ' "$1" >/dev/tty
  IFS= read -r ANSWER </dev/tty || { printf '\n' >/dev/tty; return 1; }
  ANSWER="$(printf '%s' "$ANSWER" | tr -d '[:space:]"' | tr '[:upper:]' '[:lower:]')"
}

# Waits up to $1 seconds for a line, and reads it into ANSWER like ask. ANSWER is
# "timeout" when nothing came. Returns 1 when nobody can answer.
ask_for_seconds() {
  local started="$SECONDS"
  ANSWER=""
  can_ask || return 1
  if IFS= read -r -t "$1" ANSWER </dev/tty; then
    ANSWER="$(printf '%s' "$ANSWER" | tr -d '[:space:]"' | tr '[:upper:]' '[:lower:]')"
  elif [ $((SECONDS - started)) -lt $(($1 - 1)) ]; then
    # Bash 3.2 returns the same status for a timeout and a closed terminal.
    return 1
  else
    ANSWER="timeout"
  fi
}

# Like ask, without showing what's typed. It also takes the rest of a pasted
# message, so its other lines don't answer the next question.
ask_hidden() {
  local more
  ANSWER=""
  can_ask || return 1
  printf '%s ' "$1" >/dev/tty
  trap 'stty echo </dev/tty 2>/dev/null; printf "\n" >/dev/tty; exit 130' INT TERM
  stty -echo </dev/tty 2>/dev/null || true
  IFS= read -r ANSWER </dev/tty || true
  while IFS= read -r -t 1 more </dev/tty; do ANSWER="$ANSWER $more"; done
  stty echo </dev/tty 2>/dev/null || true
  trap - INT TERM
  printf '\n' >/dev/tty
}

# Offers another try after a problem. Returns 1 to go on without this step.
try_again() {
  ask "Press Return to try again, or type later to leave this step for another time:" || return 1
  [ "$ANSWER" != later ]
}

step() {
  say ""
  say "Step $1 of 4: $2"
}

# ---- Step 1: the BacAlt network ----

NETWORK_ACCOUNT=""

proxy_answers() {
  curl -fsS -m 10 -o /dev/null "$PROXY/v0/resource/plugins/fairshare/usage" 2>/dev/null
}

# The proxy can take a few seconds to answer after a computer joins the network.
wait_for_proxy() {
  local tries=0
  until proxy_answers; do
    tries=$((tries + 1))
    [ "$tries" -lt 5 ] || return 1
    sleep 2
  done
}

# Joins the BacAlt network with tailscale.sh, which sits next to this script.
# Returns 1 when that has to wait.
step_network() {
  local script="$BASE/.tailscale.$$.sh" status
  while ! curl -fsSL --connect-timeout 10 -o "$script" "${INSTALLER_URL%/*}/tailscale.sh" 2>/dev/null; do
    say "Couldn't download the network setup. Check your internet connection."
    try_again || { rm -f "$script"; return 1; }
  done
  # Leave Tailscale alone on a computer that reaches the proxy some other way.
  if ! bash "$script" connected >/dev/null 2>&1 </dev/null && proxy_answers; then
    say "This computer already reaches the BacAlt team proxy, so there's nothing to do."
    rm -f "$script"
    return 0
  fi
  while :; do
    status=0
    BACALT_FROM_INSTALLER=1 BACALT_ADMIN_CONTACT="$ADMIN" bash "$script" setup </dev/null || status=$?
    if [ "$status" = 0 ]; then
      if wait_for_proxy; then
        NETWORK_ACCOUNT="$(bash "$script" connected 2>/dev/null </dev/null || true)"
        rm -f "$script"
        return 0
      fi
      say "This computer is on the BacAlt network, but the team proxy at $PROXY doesn't answer."
      say "If Tailscale's menu shows another account as the active one, pick your BacAlt account there. If not, tell $ADMIN that the team proxy doesn't answer."
    elif [ "$status" = 3 ]; then
      # The person already chose to do this later.
      rm -f "$script"
      return 1
    fi
    try_again || { rm -f "$script"; return 1; }
  done
}

# ---- Step 2: GitHub ----

# Downloads the GitHub CLI into ~/.bacalt/bin.
install_gh() {
  local os arch ext version tmp found
  case "$OS" in
    mac) os="macOS" ext="zip" ;;
    linux) os="linux" ext="tar.gz" ;;
    *) return 1 ;;
  esac
  case "$(uname -m)" in
    arm64 | aarch64) arch="arm64" ;;
    x86_64 | amd64) arch="amd64" ;;
    *) return 1 ;;
  esac
  version="$(curl -fsSLI --connect-timeout 10 -o /dev/null -w '%{url_effective}' https://github.com/cli/cli/releases/latest 2>/dev/null || true)"
  version="${version##*/v}"
  case "$version" in
    [0-9]*) ;;
    *) version="$GH_FALLBACK_VERSION" ;;
  esac

  say "Downloading the GitHub CLI $version..."
  tmp="$(mktemp -d "$BASE/.gh.XXXXXX")" || return 1
  if ! curl -fsSL --connect-timeout 10 -o "$tmp/gh.$ext" "https://github.com/cli/cli/releases/download/v$version/gh_${version}_${os}_${arch}.$ext"; then
    rm -rf "$tmp"
    return 1
  fi
  if [ "$ext" = "zip" ]; then
    unzip -q -o "$tmp/gh.$ext" -d "$tmp" || { rm -rf "$tmp"; return 1; }
  else
    tar -xzf "$tmp/gh.$ext" -C "$tmp" || { rm -rf "$tmp"; return 1; }
  fi
  found="$(find "$tmp" -type f -path '*/bin/gh' | head -n 1)"
  if [ -z "$found" ]; then
    rm -rf "$tmp"
    return 1
  fi
  mkdir -p "$BIN"
  mv "$found" "$BIN/gh"
  chmod +x "$BIN/gh"
  rm -rf "$tmp"
}

GITHUB_LOGIN=""
# What's left to do for GitHub, for the list at the end.
GITHUB_TODO="sign in with your own GitHub account when setup asks."

ensure_gh() {
  if [ -n "${BACALT_GH_DOWNLOAD:-}" ] || ! command -v gh >/dev/null 2>&1; then
    until install_gh; do
      say "Couldn't download the GitHub CLI. Check your internet connection."
      try_again || return 1
    done
  fi
}

# Prints one field of a GitHub API answer, or nothing when the call fails. gh
# prints GitHub's error message on stdout, which must not pass for the field.
gh_field() {
  local value
  value="$(gh api "$1" --jq "$2" 2>/dev/null)" || return 0
  printf '%s' "$value"
}

can_read() {
  gh api "repos/$REPO" --silent >/dev/null 2>&1
}

has_clipboard() {
  [ "$OS" = "mac" ] && return 0
  command -v wl-copy >/dev/null 2>&1 || command -v xclip >/dev/null 2>&1 || command -v xsel >/dev/null 2>&1
}

sign_in() {
  local paste="Command and V" flags=() copies="" help
  [ "$OS" = "mac" ] || paste="Ctrl and V"
  say ""
  say "Sign in to GitHub:"
  say "  1. Open https://github.com/login/device in your browser. It opens by itself on most computers."
  # An older gh already on the computer may lack either flag, and stops at one
  # it doesn't know. A newer one copies the code unless told not to.
  help="$(gh auth login --help 2>/dev/null || true)"
  case "$help" in
    *--clipboard*)
      if has_clipboard; then
        copies=1
        flags+=(--clipboard)
      else
        flags+=(--clipboard=false)
      fi
      ;;
  esac
  if [ -n "$copies" ]; then
    say "  2. The code shown below is already copied. Paste it there with $paste."
  else
    say "  2. Type the code shown below there."
  fi
  say "  3. Check that the page shows your own GitHub account, the one you use for BacAlt."
  say "  4. Click Continue, then Authorize GitHub CLI."
  say "No GitHub account yet? Create one at https://github.com/signup first."
  say "This window waits here until you're done."
  say ""
  open_page "https://github.com/login/device"
  # Since gh 2.108 a new sign-in expires after 8 hours unless gh renews it. When
  # a renewal fails, the hourly updates stop until the person signs in again.
  case "$help" in
    *--no-expiring*) flags+=(--no-expiring) ;;
  esac
  # No terminal input, so gh prints the code and waits instead of asking questions.
  gh auth login --hostname github.com --git-protocol https --web ${flags[@]+"${flags[@]}"} </dev/null
}

# Whether the GitHub sign-in is the kind gh has to renew every 8 hours.
sign_in_expires() {
  case "$(gh auth status --active --hostname github.com 2>&1 || true)" in
    *"Expiring token"*) return 0 ;;
  esac
  return 1
}

# Prints "active" for a member of the BacAlt organization on GitHub, "pending"
# for someone who hasn't accepted the invitation, and nothing for anyone else.
membership() {
  gh_field "user/memberships/orgs/$ORG" .state
}

# Whether the GitHub sign-in is gone, rather than GitHub out of reach. `gh auth
# status` can't tell: offline, as in the seconds after a computer wakes up, it
# calls a good sign-in invalid.
signed_out() {
  gh auth token --hostname github.com >/dev/null 2>&1 || return 0
  case "$(gh api user --silent 2>&1 || true)" in
    *"HTTP 401"*) return 0 ;;
  esac
  return 1
}

open_page() {
  [ -z "${BACALT_NO_OPEN:-}" ] || return 0
  if [ "$OS" = "mac" ]; then
    open "$1" >/dev/null 2>&1 || true
  elif [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$1" >/dev/null 2>&1 || true
  fi
}

# Signs in with another GitHub account. gh keeps the old one, but stops using it.
switch_github() {
  say ""
  say "Your browser may still be signed in to GitHub as ${GITHUB_LOGIN:-the other account}. It opens GitHub's sign-out page now."
  say "Sign out there, then sign in with the right account: https://github.com/logout"
  open_page "https://github.com/logout"
  ask "When your browser shows the right account, press Return:" || return 1
  sign_in
}

# Says what the account $GITHUB_LOGIN is waiting for, given its membership $1.
explain_access() {
  say ""
  say "You're signed in to GitHub as $GITHUB_LOGIN, but that account can't open the BacAlt files yet."
  case "$1" in
    pending)
      say "You've been invited, and the invitation is waiting for you:"
      say "  Open https://github.com/orgs/$ORG/invitation and click Join."
      GITHUB_TODO="accept your invitation at https://github.com/orgs/$ORG/invitation"
      ;;
    active)
      say "You're a member of $ORG, but not of its staff team. Send this to $ADMIN:"
      say "  \"Please add my GitHub account to the staff team in $ORG. My username is $GITHUB_LOGIN.\""
      GITHUB_TODO="ask $ADMIN to add $GITHUB_LOGIN to the staff team in $ORG."
      ;;
    *)
      say "Send this to $ADMIN:"
      say "  \"Please invite me to $ORG on GitHub. My username is $GITHUB_LOGIN.\""
      say "GitHub then emails you an invitation. Open it and click Join."
      GITHUB_TODO="ask $ADMIN to invite $GITHUB_LOGIN to $ORG, then accept at https://github.com/orgs/$ORG/invitation"
      ;;
  esac
}

# Waits until the signed-in account can read the tooling repo, and says so again
# when what it waits for changes. Returns 1 to go on without GitHub, and 2 to
# sign in with another account.
wait_for_access() {
  local state shown="unset" seconds="${BACALT_POLL_SECONDS:-15}"
  while :; do
    state="$(membership)"
    if [ "$state" != "$shown" ]; then
      explain_access "$state"
      shown="$state"
      can_ask || return 1
      [ "$state" != pending ] || open_page "https://github.com/orgs/$ORG/invitation"
      say ""
      say "This window checks every $seconds seconds and goes on by itself once you have access."
      say "  - Wrong GitHub account? Type new and press Return."
      say "  - Don't want to wait? Type later and press Return. Setup does the other steps now."
    fi
    ask_for_seconds "$seconds" || return 1
    case "$ANSWER" in
      new) return 2 ;;
      later) return 1 ;;
    esac
    ! can_read || return 0
  done
}

# Signs this machine in to GitHub with an account that can read the tooling repo.
# Returns 1 when that has to wait.
step_github() {
  local fresh="" waited="" status
  ensure_gh || return 1
  while :; do
    GITHUB_LOGIN="$(gh_field user .login)"
    if can_read; then
      say "Signed in to GitHub${GITHUB_LOGIN:+ as $GITHUB_LOGIN}. This account can open the BacAlt files."
      [ -z "$fresh" ] || return 0
      if sign_in_expires; then
        say "This computer's GitHub sign-in expires after 8 hours, which can stop the hourly updates. Sign in once more to get one that doesn't expire."
        if sign_in; then fresh=1; continue; fi
        say "WARNING: the new GitHub sign-in didn't finish, so the old one stays. Run the command again to retry."
        return 0
      fi
      [ -z "$waited" ] || return 0
      ask "Press Return to keep this account, or type new to use another one:" || return 0
      [ "$ANSWER" = new ] || return 0
      if switch_github; then fresh=1; else say "The GitHub sign-in didn't finish."; fi
    elif [ -n "$GITHUB_LOGIN" ]; then
      status=0
      wait_for_access || status=$?
      case "$status" in
        0) waited=1 ;;
        2) if switch_github; then fresh=1; else say "The GitHub sign-in didn't finish."; fi ;;
        *) return 1 ;;
      esac
    elif ! signed_out; then
      say "Couldn't reach GitHub. Check your internet connection."
      try_again || return 1
    elif sign_in; then
      # A sign-in that gh can't use afterwards would otherwise loop forever.
      if [ -z "$(gh_field user .login)" ]; then
        say "GitHub signed you in, but the sign-in doesn't work. Tell $ADMIN."
        try_again || return 1
      fi
      fresh=1
    else
      say ""
      say "The GitHub sign-in didn't finish. A code works for 15 minutes, and a new try gives you a new one."
      try_again || return 1
    fi
  done
}

# ---- The skills and the update job ----

remote_sha() {
  if [ -n "$ARCHIVE_DIR" ]; then
    cat "$ARCHIVE_DIR/sha"
  else
    gh api "repos/$REPO/commits/$BRANCH" --jq .sha
  fi
}

current_sha() {
  cat "$SHA_FILE" 2>/dev/null || true
}

# Downloads the repo at commit $1 and swaps it in for the current snapshot.
install_snapshot() {
  local sha="$1" tmp top
  tmp="$(mktemp -d "$BASE/.download.XXXXXX")" || return 1
  if [ -n "$ARCHIVE_DIR" ]; then
    cp "$ARCHIVE_DIR/snapshot.tar.gz" "$tmp/snapshot.tar.gz" || { rm -rf "$tmp"; return 1; }
  else
    gh api "repos/$REPO/tarball/$sha" >"$tmp/snapshot.tar.gz" || { rm -rf "$tmp"; return 1; }
  fi
  mkdir "$tmp/new"
  if ! tar -xzf "$tmp/snapshot.tar.gz" -C "$tmp/new"; then
    rm -rf "$tmp"
    return 1
  fi
  top="$(find "$tmp/new" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  if [ -z "$top" ]; then
    rm -rf "$tmp"
    return 1
  fi
  printf '%s\n' "$sha" >"$top/.bacalt-sha"
  if [ -d "$SNAPSHOT" ]; then
    mv "$SNAPSHOT" "$tmp/old"
  fi
  mv "$top" "$SNAPSHOT"
  rm -rf "$tmp"
}

# Saves the latest installer as ~/.bacalt/install.sh. Returns 0 when it changed,
# 2 when it's the same, and 1 when the download fails or isn't valid bash.
fetch_installer() {
  local tmp
  tmp="$(mktemp "$BASE/.install.XXXXXX")" || return 1
  if curl -fsSL --connect-timeout 10 -o "$tmp" "$INSTALLER_URL" 2>/dev/null && bash -n "$tmp" 2>/dev/null; then
    if [ -f "$SELF" ] && cmp -s "$tmp" "$SELF"; then
      rm -f "$tmp"
      return 2
    fi
    chmod +x "$tmp"
    mv "$tmp" "$SELF"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

link_target() {
  if [ -L "$1" ]; then readlink "$1"; fi
}

# Adds a link for every skill, removes links to skills that left the repo and
# leaves alone anything the user installed under the same name.
link_all() {
  local verbose="${1:-}" target entry dest src name
  for target in "${TARGETS[@]}"; do
    mkdir -p "$target"

    for entry in "$target"/*; do
      dest="$(link_target "$entry")"
      case "$dest" in
        "$BASE"/*/skills/*)
          # A link into the first version's snapshot stays until this
          # version's snapshot exists, so an offline machine keeps its skills.
          if [ ! -e "$dest" ] || { [ -f "$SHA_FILE" ] && [ "${dest#"$SKILLS_DIR"/}" = "$dest" ]; }; then
            rm "$entry"
            say "Removed $(basename "$entry") from $target"
          fi
          ;;
      esac
    done

    for src in "$SKILLS_DIR"/*/; do
      src="${src%/}"
      [ -f "$src/SKILL.md" ] || continue
      name="$(basename "$src")"
      entry="$target/$name"
      dest="$(link_target "$entry")"
      if [ "$dest" = "$src" ]; then
        continue
      elif [ -e "$entry" ] || [ -L "$entry" ]; then
        if [ -n "$verbose" ]; then
          say "Skipped $name: you already have your own skill called $name in $target. Yours stays."
        fi
      else
        ln -s "$src" "$entry"
        if [ -n "$verbose" ] || [ ! -t 1 ]; then
          say "Added $name to $target"
        fi
      fi
    done
  done
}

installed_names() {
  local src names=""
  for src in "$SKILLS_DIR"/*/; do
    src="${src%/}"
    [ -f "$src/SKILL.md" ] || continue
    if [ "$(link_target "$HOME/.claude/skills/$(basename "$src")")" = "$src" ]; then
      names="$names, $(basename "$src")"
    fi
  done
  printf '%s' "${names#, }"
}

json_field() {
  sed -n "s/.*\"$2\": *\"\([^\"]*\)\".*/\1/p" "$1" | head -n 1
}

# True when the Node.js at $1 is at least version $2.
node_at_least() {
  "$1" -e 'const [a,b]=[process.versions.node,process.argv[1]].map(v=>v.split(".").map(Number));process.exit(((a[0]-b[0])||(a[1]-b[1])||(a[2]-b[2]))>=0?0:1)' "$2" >/dev/null 2>&1
}

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    sha256sum "$1" | cut -d' ' -f1
  fi
}

# Sets NODE to a Node.js the tools can use: the one on PATH when it's new
# enough, otherwise the pinned version downloaded into ~/.bacalt/runtime.
ensure_node() {
  local spec="$SNAPSHOT/tools/node.json" version minimum os arch name url work expected actual system
  version="$(json_field "$spec" version)"
  minimum="$(json_field "$spec" minimum)"
  [ -n "$version" ] && [ -n "$minimum" ] || { say "Can't read $spec."; return 1; }

  system="$(command -v node 2>/dev/null || true)"
  if [ -z "${BACALT_IGNORE_SYSTEM_NODE:-}" ] && [ -n "$system" ] && node_at_least "$system" "$minimum"; then
    NODE="$system"
    return 0
  fi
  NODE="$RUNTIME/node/bin/node"
  if [ -x "$NODE" ] && "$NODE" --version 2>/dev/null | grep -qx "v$version"; then
    return 0
  fi

  case "$OS" in mac) os="darwin" ;; linux) os="linux" ;; *) return 1 ;; esac
  case "$(uname -m)" in
    arm64 | aarch64) arch="arm64" ;;
    x86_64 | amd64) arch="x64" ;;
    *) say "No Node.js download for $(uname -m)."; return 1 ;;
  esac
  name="node-v$version-$os-$arch"
  url="https://nodejs.org/dist/v$version"
  say "Downloading Node.js $version, which the tools need..."
  work="$(mktemp -d "$BASE/.node.XXXXXX")" || return 1
  if ! curl -fsSL --connect-timeout 10 "$url/$name.tar.gz" -o "$work/$name.tar.gz" || ! curl -fsSL --connect-timeout 10 "$url/SHASUMS256.txt" -o "$work/SHASUMS256.txt"; then
    rm -rf "$work"
    say "Couldn't download Node.js from nodejs.org."
    return 1
  fi
  expected="$(grep " $name.tar.gz\$" "$work/SHASUMS256.txt" | cut -d' ' -f1)"
  actual="$(sha256_of "$work/$name.tar.gz")"
  if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
    rm -rf "$work"
    say "The Node.js download failed its checksum check, so it wasn't installed."
    return 1
  fi
  mkdir -p "$RUNTIME"
  # The runtime link moves only to a Node.js that unpacked and runs, so a
  # failed download never replaces a working one.
  if ! tar -xzf "$work/$name.tar.gz" -C "$RUNTIME" ||
    ! "$RUNTIME/$name/bin/node" --version 2>/dev/null | grep -qx "v$version"; then
    rm -rf "$work" "${RUNTIME:?}/$name"
    say "Couldn't unpack Node.js $version."
    return 1
  fi
  rm -rf "$work"
  # -n replaces the old link itself. mv would follow it into the old folder.
  ln -sfn "$RUNTIME/$name" "$RUNTIME/node"
  "$NODE" --version 2>/dev/null | grep -qx "v$version"
}

# Runs the snapshot's scripts/tools/main.mjs: update, repair, check or remove.
run_tools() {
  [ -z "${BACALT_SKIP_TOOLS:-}" ] || return 0
  [ -f "$SNAPSHOT/scripts/tools/main.mjs" ] || return 0
  if ! ensure_node; then
    say "WARNING: the BacAlt tools need Node.js $(json_field "$SNAPSHOT/tools/node.json" minimum) or later, and setup couldn't install it."
    return 1
  fi
  BACALT_NODE="$NODE" BACALT_INSTALLER="$SELF" "$NODE" "$SNAPSHOT/scripts/tools/main.mjs" "$@"
}

schedule_mac() {
  mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
  cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$SELF</string>
    <string>update</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>StartInterval</key>
  <integer>3600</integer>
  <key>StandardOutPath</key>
  <string>$LOG</string>
  <key>StandardErrorPath</key>
  <string>$LOG</string>
</dict>
</plist>
EOF
  if [ -n "${BACALT_NO_SCHEDULE:-}" ]; then
    return 0
  fi
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
}

has_systemd_user() {
  command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1
}

remove_unit_files() {
  rm -f "$UNIT_DIR/$UNIT.service" "$UNIT_DIR/$UNIT.timer"
}

remove_cron_lines() {
  if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q "$CRON_MARK"; then
    { crontab -l 2>/dev/null | grep -v "$CRON_MARK" || true; } | crontab -
  fi
}

# A systemd user timer where systemd runs a user session, which covers most
# desktops and servers. Otherwise an hourly crontab line.
schedule_linux() {
  mkdir -p "$UNIT_DIR" "$(dirname "$LOG")"
  cat >"$UNIT_DIR/$UNIT.service" <<EOF
[Unit]
Description=Download the latest BacAlt skills and tools

[Service]
Type=oneshot
ExecStart=/bin/bash $SELF update
StandardOutput=append:$LOG
StandardError=append:$LOG
EOF
  cat >"$UNIT_DIR/$UNIT.timer" <<EOF
[Unit]
Description=Run the BacAlt skills and tools update every hour

[Timer]
OnBootSec=2min
OnUnitActiveSec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  if [ -n "${BACALT_NO_SCHEDULE:-}" ]; then
    return 0
  fi
  if has_systemd_user; then
    systemctl --user daemon-reload
    systemctl --user enable --now "$UNIT.timer" >/dev/null 2>&1 || return 1
    # Without linger, systemd stops the timer when the person's last session
    # ends, such as SSH on a server. If it's refused, updates run only while
    # they're signed in.
    loginctl --no-ask-password enable-linger >/dev/null 2>&1 || true
    remove_cron_lines
    return 0
  fi
  remove_unit_files
  if command -v crontab >/dev/null 2>&1; then
    {
      crontab -l 2>/dev/null | grep -v "$CRON_MARK" || true
      printf '@hourly /bin/bash %s update >>%s 2>&1 %s\n' "$SELF" "$LOG" "$CRON_MARK"
      printf '@reboot /bin/bash %s update >>%s 2>&1 %s\n' "$SELF" "$LOG" "$CRON_MARK"
    } | crontab -
    return 0
  fi
  return 1
}

schedule() {
  case "$OS" in
    mac) schedule_mac ;;
    linux) schedule_linux ;;
    *) return 1 ;;
  esac
}

unschedule() {
  if [ "$OS" = "linux" ]; then
    if [ -z "${BACALT_NO_SCHEDULE:-}" ]; then
      if has_systemd_user; then
        systemctl --user disable --now "$UNIT.timer" >/dev/null 2>&1 || true
      fi
      remove_cron_lines
    fi
    remove_unit_files
    if [ -z "${BACALT_NO_SCHEDULE:-}" ] && has_systemd_user; then
      systemctl --user daemon-reload || true
    fi
    return 0
  fi
  if [ -z "${BACALT_NO_SCHEDULE:-}" ]; then
    launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  fi
  rm -f "$PLIST"
}

# The first version of this installer kept its snapshot in ~/.bacalt/skills
# and ran a job called bio.bacalt.skills-update. link_all re-points the links;
# this removes the rest. The old job stops only during setup, because the
# hourly update may be running as that job, and it runs this same script.
remove_old_layout() {
  if [ -f "$SHA_FILE" ] && [ -f "$BASE/skills/.bacalt-sha" ]; then
    rm -rf "${BASE:?}/skills"
  fi
  if [ "${1:-}" = "setup" ] && [ "$OS" = "mac" ]; then
    local old="$HOME/Library/LaunchAgents/bio.bacalt.skills-update.plist"
    if [ -f "$old" ]; then
      if [ -z "${BACALT_NO_SCHEDULE:-}" ]; then
        launchctl bootout "gui/$(id -u)/bio.bacalt.skills-update" >/dev/null 2>&1 || true
      fi
      rm -f "$old"
    fi
  fi
}

trim_log() {
  if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 512000 ]; then
    tail -n 200 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

# ---- The BacAlt team proxy ----
# Fair Share's setup.sh connects Claude Code, Codex and the Antigravity CLI to
# the team proxy. It installs any of them that's missing with the vendor's own
# installer, and saves the person's team key in ~/.config/fairshare/key. This
# part finds the key, asks the proxy which version of setup.sh to run, and
# runs it. ~/.bacalt/fairshare-scripts records that version.

TEAM_KEY=""
FS_RAN=""
FS_URL="$PROXY"
FS_NAME=""
FS_AGY_MODEL=""
FS_AGY_MODELS=""
MISSING_AGENTS=""

# Sets TEAM_KEY to FAIRSHARE_KEY or the saved key.
team_key() {
  TEAM_KEY="${FAIRSHARE_KEY:-}"
  if [ -z "$TEAM_KEY" ] && [ -f "$FS_DIR/key" ]; then
    TEAM_KEY="$(cat "$FS_DIR/key")"
  fi
  TEAM_KEY="$(clean_key "$TEAM_KEY")"
}

# Prints the team key in the pasted text $1, which may be a whole message. Keys
# from the team proxy's page start with sk-team-.
clean_key() {
  local key
  key="$(printf '%s' "$1" | grep -oE 'sk-team-[A-Za-z0-9._-]+' | head -n 1 || true)"
  key="${key%.}"
  [ -n "$key" ] || key="$(printf '%s' "$1" | tr -d "[:space:]\"'")"
  printf '%s' "$key"
}

# The end of the team key, to tell keys apart without showing one.
key_end() {
  if [ "${#TEAM_KEY}" -ge 12 ]; then
    printf 'ends in %s' "${TEAM_KEY: -4}"
  else
    printf 'is %s characters long' "${#TEAM_KEY}"
  fi
}

# Checks the team key with the proxy, and asks for one while a person is there
# to answer. It shows whose key it is, and the person can keep it or type new to
# use another one. Leaves a working key in TEAM_KEY, or returns 1 without one.
step_team_key() {
  local working="" status
  team_key
  while :; do
    if [ -z "$TEAM_KEY" ]; then
      say "Your team key connects Claude Code, Codex and Antigravity to BacAlt's shared subscriptions."
      say "It starts with sk-team-. No key yet? Ask $ADMIN: \"Please create a team key for me.\""
      say "Nothing shows as you paste it. To skip this step for now, press Return without pasting anything."
      ask_hidden "Team key:" || {
        say "There's no team key on this computer yet."
        return 1
      }
      TEAM_KEY="$(clean_key "$ANSWER")"
      case "$TEAM_KEY" in
        "" | later | skip)
          TEAM_KEY=""
          say "Skipped. Setup goes on without a team key. To add it later, run the same command again."
          return 1
          ;;
      esac
    fi

    status=0
    case "$TEAM_KEY" in
      *[!A-Za-z0-9._-]*) status=3 ;;
      *) fs_settings || status=$? ;;
    esac
    case "$status" in
      0)
        working="$TEAM_KEY"
        say "Your team key works. It belongs to ${FS_NAME:-someone at BacAlt} and $(key_end)."
        ask "Press Return to keep this key, or type new to use another one:" || return 0
        case "$ANSWER" in
          "" | n | no)
            say "Kept this team key."
            return 0
            ;;
          new | y | yes) ;;
          *)
            say "To keep this key, press Return. To paste another one, type new first."
            continue
            ;;
        esac
        say "Nothing shows as you paste it. To keep the key that $(key_end), press Return without pasting anything."
        ask_hidden "New team key:" || return 0
        TEAM_KEY="$(clean_key "$ANSWER")"
        case "$TEAM_KEY" in
          "" | later | skip)
            TEAM_KEY="$working"
            say "Kept your current team key."
            return 0
            ;;
        esac
        continue
        ;;
      1)
        say "Couldn't reach the BacAlt team proxy at $PROXY to check your team key."
        try_again || { TEAM_KEY=""; return 1; }
        continue
        ;;
      2) say "The BacAlt team proxy didn't accept that team key. It $(key_end). Copy the whole key again, or ask $ADMIN for a new one." ;;
      3) say "That doesn't look like a team key. A team key starts with sk-team- and has no spaces." ;;
    esac
    # Go back to the key that worked, if there was one.
    TEAM_KEY="$working"
    can_ask || return 1
    say ""
  done
}

# Prints the folder of setup scripts for the Fair Share version the proxy runs,
# which the proxy's usage page names. Only Fair Share's own release tags on
# GitHub count, so a changed page can't send this anywhere else.
fs_scripts_url() {
  local page url
  page="$(mktemp "$BASE/.fairshare.XXXXXX")" || return 1
  if ! curl -fsS -m 20 -o "$page" "$PROXY/v0/resource/plugins/fairshare/usage" 2>/dev/null; then
    rm -f "$page"
    return 1
  fi
  url="$(sed -n 's/.*const SCRIPTS = "\([^"]*\)".*/\1/p' "$page" | head -n 1)"
  rm -f "$page"
  printf '%s\n' "$url" | grep -qE "$FS_SCRIPTS_PATTERN" || return 1
  printf '%s\n' "$url"
}

# Reads this person's name and settings from the proxy into FS_NAME, FS_URL,
# FS_AGY_MODEL and FS_AGY_MODELS, as the usage page does. Returns 2 when the proxy refuses the
# key, and 1 when it can't be reached.
fs_settings() {
  local body code
  FS_URL="$PROXY" FS_NAME="" FS_AGY_MODEL="" FS_AGY_MODELS=""
  body="$(mktemp "$BASE/.fairshare.XXXXXX")" || return 1
  # The key reaches curl on stdin, so it never shows in the process list.
  code="$(printf 'Authorization: Bearer %s\n' "$TEAM_KEY" | curl -sS -m 20 -o "$body" -w '%{http_code}' -H @- -H 'X-Fairshare-Usage: 1' "$PROXY/v1/models" 2>/dev/null || true)"
  case "$code" in
    200) ;;
    401) rm -f "$body"; return 2 ;;
    *) rm -f "$body"; return 1 ;;
  esac
  FS_NAME="$(json_field "$body" name)"
  FS_URL="$(json_field "$body" public_url)"
  FS_URL="${FS_URL%/}"
  [ -n "$FS_URL" ] || FS_URL="$PROXY"
  FS_AGY_MODEL="$(json_field "$body" agy_model)"
  FS_AGY_MODELS="$(sed -n 's/.*"agy_models": *\[\([^]]*\)\].*/\1/p' "$body" | head -n 1 | tr -d '"' | tr ',' ' ')"
  rm -f "$body"
}

# Downloads setup.sh from the scripts folder $1 and runs it with the other
# arguments. ~/.bacalt/bin comes first on PATH, so setup.sh finds rtk.
fs_run() {
  local scripts="$1" script status=0
  shift
  script="$(mktemp "$BASE/.fairshare.XXXXXX")" || return 1
  if ! curl -fsSL --connect-timeout 10 -o "$script" "${BACALT_FAIRSHARE_SCRIPTS:-$scripts}setup.sh" 2>/dev/null; then
    rm -f "$script"
    say "Couldn't download Fair Share's setup script from $scripts"
    return 1
  fi
  # FAIRSHARE_ENABLE_T3_ANTIGRAVITY turns Antigravity on in T3 Code, which
  # leaves it off by default. Fair Share versions before 0.14.0 ignore it.
  FAIRSHARE_URL="$FS_URL" FAIRSHARE_KEY="$TEAM_KEY" FAIRSHARE_AGY_MODEL="$FS_AGY_MODEL" FAIRSHARE_AGY_MODELS="$FS_AGY_MODELS" FAIRSHARE_ENABLE_T3_ANTIGRAVITY=1 \
    PATH="$BIN:$HOME/.local/bin:$PATH" sh "$script" "$@" </dev/null || status=$?
  rm -f "$script"
  return "$status"
}

# What Fair Share's setup found of T3 Code: "none" before T3 Code has been
# opened, then the Gemini models T3 Code has listed for Antigravity. Fair Share
# sets up T3 Code's Antigravity only once T3 Code exists, and hides the models
# the proxy doesn't serve only once T3 Code has listed them, so a change here
# calls for another run. T3 Code rewrites that cache on every check, with new
# times in it, so only the models count, read the way Fair Share reads them.
t3_state() {
  local models
  if [ ! -d "$T3_HOME/userdata" ]; then
    echo none
    return 0
  fi
  models="$(grep -o '"slug"[[:space:]]*:[[:space:]]*"gemini-[A-Za-z0-9._-]*"' "$T3_HOME/caches/antigravity.json" 2>/dev/null | sed 's/.*"\([^"]*\)"$/\1/' | LC_ALL=C sort -u | tr '\n' ' ' || true)"
  echo "models: ${models:-none}"
}

# Prints the agents that aren't installed, separated by commas. Fair Share's setup
# skips one whose installer fails, and still succeeds.
missing_agents() {
  local list="" pair PATH="$HOME/.local/bin:$PATH"
  for pair in "claude:Claude Code" "codex:Codex" "agy:the Antigravity CLI"; do
    command -v "${pair%%:*}" >/dev/null 2>&1 || list="${list:+$list, }${pair#*:}"
  done
  printf '%s' "$list"
}

# Connects the agents to the team proxy with the key from step_team_key. When it
# can't, it says why and returns 1, and setup goes on: the skills and tools
# don't need it.
setup_team_proxy() {
  local scripts t3
  if ! scripts="$(fs_scripts_url)"; then
    say "WARNING: the BacAlt team proxy didn't say which version of its setup to run. Run the command again later, or ask $ADMIN."
    return 1
  fi
  say "Connecting Claude Code, Codex and Antigravity to the BacAlt team proxy..."
  t3="$(t3_state)"
  if ! fs_run "$scripts"; then
    say "WARNING: connecting to the BacAlt team proxy stopped. The reason is above. Run the command again, or ask $ADMIN."
    return 1
  fi
  MISSING_AGENTS="$(missing_agents)"
  printf '%s\n' "$scripts" >"$FS_SCRIPTS_FILE" || return 1
  printf '%s\n' "$t3" >"$FS_T3_FILE"
  FS_RAN="$scripts"
  if [ "$t3" = none ]; then
    say "T3 Code hasn't been opened on this computer yet, so Antigravity isn't set up in it. Open T3 Code once. The hourly update then sets it up."
  fi
}

# Runs Fair Share's setup again, installing nothing, once the proxy moves to a
# new Fair Share version or t3_state changes. Every run backs up each file it
# changes, and those backups hold the key, so it doesn't run every hour. It can
# take the BacAlt tools out of Codex's settings, so the tools step goes after
# every run. FS_RAN says there was one.
refresh_team_proxy() {
  local scripts tag t3
  [ -z "${BACALT_SKIP_FAIRSHARE:-}" ] && [ -f "$FS_SCRIPTS_FILE" ] || return 0
  team_key
  [ -n "$TEAM_KEY" ] || return 0
  scripts="$(fs_scripts_url)" || return 0
  t3="$(t3_state)"
  if [ "$scripts" = "$(cat "$FS_SCRIPTS_FILE")" ] && [ "$t3" = "$(cat "$FS_T3_FILE" 2>/dev/null || true)" ]; then
    return 0
  fi
  fs_settings || return 0
  tag="${scripts%/fairshare/}"
  FS_RAN="$scripts"
  if fs_run "$scripts" --no-install; then
    printf '%s\n' "$scripts" >"$FS_SCRIPTS_FILE"
    printf '%s\n' "$t3" >"$FS_T3_FILE"
    say "Updated the BacAlt team proxy setup to ${tag##*/}"
  else
    say "Couldn't update the BacAlt team proxy setup to ${tag##*/}. Will try again in an hour."
  fi
}

# Removes what Fair Share's setup changed, if this installer ran it. The
# agents stay installed. Returns 1 when that fails.
undo_team_proxy() {
  local scripts
  [ -z "${BACALT_SKIP_FAIRSHARE:-}" ] && [ -f "$FS_SCRIPTS_FILE" ] && [ -f "$FS_DIR/setup-state" ] || return 0
  scripts="$(cat "$FS_SCRIPTS_FILE")"
  printf '%s\n' "$scripts" | grep -qE "$FS_SCRIPTS_PATTERN" || return 0
  fs_run "$scripts" --undo
}

cmd_setup() {
  [ "$OS" != "other" ] || die "this installer is for Mac and Linux. On Windows, use the PowerShell command from https://github.com/bacaltHQ/install."

  local network_ok=1 github_ok=1 key_ok=1
  mkdir -p "$BASE"
  say "Setting up $(printf '%s' "$MACHINE" | tr 'T' 't') for BacAlt."
  say ""
  say "You need three things, which $ADMIN can give you:"
  say "  - a bacalt.bio Google account"
  say "  - an invitation to $ORG on GitHub, for your own GitHub account"
  say "  - a team key"
  say "Missing one? Go ahead anyway. Setup tells you what to ask for. You can close this"
  say "window at any time and paste the same command again later."

  step 1 "connect to the BacAlt network"
  if [ -n "${BACALT_SKIP_NETWORK:-}" ]; then
    say "Skipped."
  else
    step_network || network_ok=0
  fi

  step 2 "sign in to GitHub"
  if [ -n "$ARCHIVE_DIR" ]; then
    say "Skipped."
  else
    step_github || github_ok=0
  fi

  step 3 "add your team key"
  if [ -n "${BACALT_SKIP_FAIRSHARE:-}" ]; then
    say "Skipped."
  elif [ "$network_ok" = 0 ]; then
    say "Your team key can be checked only on the BacAlt network, so this waits for step 1."
    key_ok=0
  else
    step_team_key || key_ok=0
  fi

  step 4 "install the agents, skills and tools"
  if [ "$github_ok" = 1 ]; then
    local sha
    sha="$(remote_sha)" || die "couldn't look up the latest version. Check your internet connection and run the command again."
    if [ "$sha" != "$(current_sha)" ]; then
      say "Downloading the skills and tools..."
      install_snapshot "$sha" || die "couldn't download the skills and tools. Check your internet connection and run the command again."
    fi
  else
    say "The skills and tools wait for step 2."
  fi

  local saved=0
  fetch_installer || saved=$?
  if [ "$saved" = 1 ] && [ ! -f "$SELF" ]; then
    die "couldn't save the installer for hourly updates. Run the command again."
  fi

  link_all verbose
  remove_old_layout setup

  # The team proxy step installs the agents, so it goes before the tools,
  # which need them.
  local tools_ok=1 scheduled=1 proxy_ok=1 had_rtk=0
  command -v rtk >/dev/null 2>&1 && had_rtk=1
  if [ "$key_ok" = 0 ]; then
    say "Connecting Claude Code, Codex and Antigravity waits for your team key."
  elif [ -z "${BACALT_SKIP_FAIRSHARE:-}" ]; then
    setup_team_proxy || proxy_ok=0
  fi
  run_tools update || tools_ok=0
  # Fair Share adds its savings report only when it finds rtk, which the tools
  # step may have just installed.
  if [ -n "$FS_RAN" ] && [ "$had_rtk" = 0 ] && [ -x "$BIN/rtk" ]; then
    fs_run "$FS_RAN" --no-install >/dev/null 2>&1 || true
    # That run can take the tools out of Codex's settings again.
    run_tools update || tools_ok=0
  fi
  # The hourly job also finishes the skills and tools by itself once GitHub
  # gives access.
  schedule || scheduled=0

  local names unfinished=0
  [ "$network_ok$github_ok$key_ok" = 111 ] || unfinished=1
  names="$(installed_names)"
  say ""
  if [ "$unfinished" = 1 ]; then
    say "Almost there. What's done stays done. Still to do:"
    [ "$network_ok" = 1 ] || say "  - Step 1, the BacAlt network: sign in with your bacalt.bio Google account. No account? Ask $ADMIN."
    [ "$github_ok" = 1 ] || say "  - Step 2, GitHub: $GITHUB_TODO"
    [ "$key_ok" = 1 ] || say "  - Step 3, the team key: ask $ADMIN for your key, and have it ready to paste."
    say "Then paste the same command again:"
    say "  $INSTALL_LINE"
  elif [ -n "$names" ]; then
    say "Done. Installed skills: $names"
  else
    say "Done. There are no skills yet. They arrive by themselves once they're added."
  fi
  if [ -n "$NETWORK_ACCOUNT$GITHUB_LOGIN$TEAM_KEY" ]; then
    say ""
    say "Your accounts on this computer:"
    [ -z "$NETWORK_ACCOUNT" ] || say "  BacAlt network: $NETWORK_ACCOUNT"
    [ -z "$GITHUB_LOGIN" ] || say "  GitHub: $GITHUB_LOGIN"
    [ -z "$TEAM_KEY" ] || say "  Team key: ${FS_NAME:-unknown name}, $(key_end)"
    say "Is one of them wrong? Paste the same command again and change it when setup asks."
    say ""
  fi
  if [ "$tools_ok" = 0 ]; then
    say "WARNING: some BacAlt tools didn't install. The reason is above. Run the command again, or run: bacalt repair"
  fi
  if [ "$proxy_ok" = 0 ]; then
    say "WARNING: Claude Code, Codex and Antigravity aren't connected to the BacAlt team proxy. The reason is above."
  fi
  if [ -n "$MISSING_AGENTS" ]; then
    say "WARNING: these didn't install: $MISSING_AGENTS. The reason is above. Run the command again, or send the text above to $ADMIN."
  fi
  if [ "$scheduled" = 1 ]; then
    say "$MACHINE checks for new and changed skills and tools every hour."
  else
    say "WARNING: couldn't set up the hourly update. Run the command again, or ask $ADMIN."
  fi
  [ "$unfinished" = 0 ] || exit 1
  # T3 Code reads PATH and the agents' settings only when it starts.
  if [ "$OS" = "mac" ]; then
    say "Quit T3 Code with Command and Q, open it again, then start a new thread to use them."
  else
    say "Quit T3 Code, open it again, then start a new thread to use them."
  fi
}

cmd_update() {
  trim_log
  mkdir -p "$BASE"

  if [ -z "${BACALT_REFRESHED:-}" ]; then
    local fetched=0
    fetch_installer || fetched=$?
    if [ "$fetched" = 0 ]; then
      say "Updated the installer"
      BACALT_REFRESHED=1 exec /bin/bash "$SELF" update
    fi
  fi

  local sha
  if ! sha="$(remote_sha 2>/dev/null)" || [ -z "$sha" ]; then
    if [ -z "$ARCHIVE_DIR" ] && signed_out; then
      say "Signed out of GitHub, so no updates. Run the install command again to sign in."
    elif [ -z "$ARCHIVE_DIR" ] && [ -n "$(gh_field user .login)" ] && ! can_read; then
      say "This GitHub account can't open $REPO yet, so no updates. Will try again in an hour."
    else
      say "Couldn't reach GitHub. Will try again in an hour."
    fi
    link_all
    # The team proxy doesn't need GitHub access.
    refresh_team_proxy || true
    [ -z "$FS_RAN" ] || run_tools update || true
    exit 0
  fi
  if [ "$sha" != "$(current_sha)" ]; then
    if install_snapshot "$sha"; then
      say "Updated the skills and tools to ${sha:0:7}"
    else
      say "Couldn't download the skills and tools. Will try again in an hour."
    fi
  fi
  link_all
  remove_old_layout
  refresh_team_proxy || true
  run_tools update || true
}

cmd_uninstall() {
  unschedule
  if [ "$OS" = "mac" ]; then
    if [ -z "${BACALT_NO_SCHEDULE:-}" ]; then
      launchctl bootout "gui/$(id -u)/bio.bacalt.skills-update" >/dev/null 2>&1 || true
    fi
    rm -f "$HOME/Library/LaunchAgents/bio.bacalt.skills-update.plist"
  fi
  if [ -d "$SNAPSHOT" ] && ! run_tools remove; then
    say ""
    say "Couldn't remove every tool, so $BASE stays for another try. The reason is above."
    say "Run the uninstall command again, or ask $ADMIN."
    exit 1
  fi
  if ! undo_team_proxy; then
    say ""
    say "Couldn't disconnect the agents from the BacAlt team proxy, so $BASE stays for another try. The reason is above."
    say "Run the uninstall command again, or ask $ADMIN."
    exit 1
  fi
  local target entry dest
  for target in "${TARGETS[@]}"; do
    for entry in "$target"/*; do
      dest="$(link_target "$entry")"
      case "$dest" in
        "$BASE"/*)
          rm "$entry"
          say "Removed $(basename "$entry") from $target"
          ;;
      esac
    done
  done
  rm -rf "${BASE:?}"
  say ""
  say "The BacAlt skills, tools and hourly update are removed."
}

main() {
  case "${1:-setup}" in
    setup) cmd_setup ;;
    update) cmd_update ;;
    uninstall) cmd_uninstall ;;
    *)
      say "Usage: install.sh [setup | update | uninstall]"
      exit 2
      ;;
  esac
}

# Keep this on one line. Bash then never reads past it, which matters when
# curl pipes this script in and when an update rewrites this file.
main "$@"; exit $?
