#!/bin/bash
# Installs the BacAlt skills on a Mac and keeps them up to date.
#
# To install, repair or sign in again, paste this into Terminal:
#
#   curl -fsSL https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh | bash
#
# After that, ~/.bacalt/install.sh takes one of these commands:
#
#   setup      Same as the line above.
#   update     Download new skills and a new installer, then relink. The hourly job runs this.
#   uninstall  Remove the skills, the hourly job and ~/.bacalt.
#
# Everything lives in ~/.bacalt:
#
#   bin/gh       The GitHub CLI, downloaded only when gh isn't installed. It signs
#                in through the browser and keeps the sign-in in the login keychain.
#   skills/      The latest snapshot of the private bacaltHQ/skills repo.
#   install.sh   This script, refreshed from GitHub on every update.
#
# Each folder in ~/.bacalt/skills/skills is linked into ~/.claude/skills (Claude
# Code) and ~/.agents/skills (Codex), which T3 Code reads. A launchd job runs
# update every hour. No step needs admin rights or git.
#
# test/test.sh sets BACALT_SKILLS_ARCHIVE_DIR, BACALT_INSTALLER_URL,
# BACALT_SKILLS_NO_SCHEDULE, BACALT_SKILLS_REPO and BACALT_GH_DOWNLOAD.

set -euo pipefail

INSTALLER_URL="${BACALT_INSTALLER_URL:-https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh}"
SKILLS_REPO="${BACALT_SKILLS_REPO:-bacaltHQ/skills}"
ARCHIVE_DIR="${BACALT_SKILLS_ARCHIVE_DIR:-}"
BRANCH="main"
GH_FALLBACK_VERSION="2.108.0"

BASE="$HOME/.bacalt"
SELF="$BASE/install.sh"
SNAPSHOT="$BASE/skills"
SKILLS_DIR="$SNAPSHOT/skills"
SHA_FILE="$SNAPSHOT/.bacalt-sha"
BIN="$BASE/bin"
LABEL="bio.bacalt.skills-update"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/bacalt-skills.log"
TARGETS=("$HOME/.claude/skills" "$HOME/.agents/skills")

export PATH="$BIN:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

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

# Downloads the GitHub CLI into ~/.bacalt/bin.
install_gh() {
  local arch version tmp found
  case "$(uname -m)" in
    arm64) arch="arm64" ;;
    *) arch="amd64" ;;
  esac
  version="$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/cli/cli/releases/latest 2>/dev/null || true)"
  version="${version##*/v}"
  case "$version" in
    [0-9]*) ;;
    *) version="$GH_FALLBACK_VERSION" ;;
  esac

  say "Downloading the GitHub CLI $version..."
  tmp="$(mktemp -d "$BASE/.gh.XXXXXX")" || return 1
  if ! curl -fsSL -o "$tmp/gh.zip" "https://github.com/cli/cli/releases/download/v$version/gh_${version}_macOS_${arch}.zip" ||
    ! unzip -q -o "$tmp/gh.zip" -d "$tmp"; then
    rm -rf "$tmp"
    return 1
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

ensure_gh() {
  if [ -n "${BACALT_GH_DOWNLOAD:-}" ] || ! command -v gh >/dev/null 2>&1; then
    install_gh || die "couldn't download the GitHub CLI. Check your internet connection and run the command again."
  fi
}

can_read() {
  gh api "repos/$SKILLS_REPO" --silent >/dev/null 2>&1
}

sign_in() {
  say ""
  say "Sign in to GitHub:"
  say "  1. Your browser opens the GitHub device page."
  say "  2. The code shown below is already copied. Paste it there with Command and V."
  say "  3. Click Continue, then Authorize GitHub CLI."
  say "Terminal waits here until you're done."
  say ""
  open "https://github.com/login/device" >/dev/null 2>&1 || true
  # No terminal input, so gh prints the code and waits instead of asking questions.
  gh auth login --hostname github.com --git-protocol https --web --clipboard </dev/null
}

# Makes sure this Mac's GitHub sign-in can read the skills repo.
ensure_access() {
  if can_read; then
    return 0
  fi
  if ! gh auth status --hostname github.com >/dev/null 2>&1; then
    sign_in || die "the GitHub sign-in didn't finish. Run the command again to retry."
    if can_read; then
      return 0
    fi
  fi
  local login
  login="$(gh api user --jq .login 2>/dev/null || true)"
  die "the GitHub account ${login:-you signed in with} can't open $SKILLS_REPO yet.
  - If a bacaltHQ admin invited you, accept the invitation at https://github.com/orgs/bacaltHQ/invitation, then run the command again.
  - If not, send your GitHub username (${login:-shown on github.com}) to a bacaltHQ admin and ask for access.
  - To sign in with a different account, run this, then the command again:
      \"$(command -v gh)\" auth logout --hostname github.com"
}

remote_sha() {
  if [ -n "$ARCHIVE_DIR" ]; then
    cat "$ARCHIVE_DIR/sha"
  else
    gh api "repos/$SKILLS_REPO/commits/$BRANCH" --jq .sha
  fi
}

current_sha() {
  cat "$SHA_FILE" 2>/dev/null || true
}

# Downloads the skills at commit $1 and swaps them in for the current copy.
install_snapshot() {
  local sha="$1" tmp top
  tmp="$(mktemp -d "$BASE/.download.XXXXXX")" || return 1
  if [ -n "$ARCHIVE_DIR" ]; then
    cp "$ARCHIVE_DIR/skills.tar.gz" "$tmp/skills.tar.gz" || { rm -rf "$tmp"; return 1; }
  else
    gh api "repos/$SKILLS_REPO/tarball/$sha" >"$tmp/skills.tar.gz" || { rm -rf "$tmp"; return 1; }
  fi
  mkdir "$tmp/new"
  if ! tar -xzf "$tmp/skills.tar.gz" -C "$tmp/new"; then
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

# Saves the latest installer as ~/.bacalt/install.sh. Prints nothing and
# returns 1 when the download fails or isn't valid bash.
fetch_installer() {
  local tmp
  tmp="$(mktemp "$BASE/.install.XXXXXX")" || return 1
  if curl -fsSL -o "$tmp" "$INSTALLER_URL" 2>/dev/null && bash -n "$tmp" 2>/dev/null; then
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
        "$SKILLS_DIR"/*)
          if [ ! -e "$dest" ]; then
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

schedule() {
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
  if [ -n "${BACALT_SKILLS_NO_SCHEDULE:-}" ]; then
    return 0
  fi
  launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
}

unschedule() {
  if [ -z "${BACALT_SKILLS_NO_SCHEDULE:-}" ]; then
    launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  fi
  rm -f "$PLIST"
}

trim_log() {
  if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 512000 ]; then
    tail -n 200 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

cmd_setup() {
  [ "$(uname -s)" = "Darwin" ] || die "this installer is for Mac. On Windows, use the PowerShell command from https://github.com/bacaltHQ/install."

  say "Installing the BacAlt skills..."
  mkdir -p "$BASE"
  if [ -z "$ARCHIVE_DIR" ]; then
    ensure_gh
    ensure_access
  fi

  local sha
  sha="$(remote_sha)" || die "couldn't look up the latest skills. Check your internet connection and run the command again."
  if [ "$sha" != "$(current_sha)" ]; then
    say "Downloading the skills..."
    install_snapshot "$sha" || die "couldn't download the skills. Check your internet connection and run the command again."
  fi

  local saved=0
  fetch_installer || saved=$?
  if [ "$saved" = 1 ] && [ ! -f "$SELF" ]; then
    die "couldn't save the installer for hourly updates. Run the command again."
  fi

  link_all verbose
  schedule

  local names
  names="$(installed_names)"
  say ""
  if [ -n "$names" ]; then
    say "Done. Installed skills: $names"
  else
    say "Done. There are no skills yet. They arrive by themselves once they're added."
  fi
  say "This Mac checks for new and changed skills every hour."
  say "Start a new thread in T3 Code to use them."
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
    if [ -z "$ARCHIVE_DIR" ] && ! gh auth status --hostname github.com >/dev/null 2>&1; then
      say "Signed out of GitHub, so no updates. Run the install command again to sign in."
    else
      say "Couldn't reach GitHub. Will try again in an hour."
    fi
    link_all
    exit 0
  fi
  if [ "$sha" != "$(current_sha)" ]; then
    if install_snapshot "$sha"; then
      say "Updated the skills to ${sha:0:7}"
    else
      say "Couldn't download the skills. Will try again in an hour."
    fi
  fi
  link_all
}

cmd_uninstall() {
  unschedule
  local target entry dest
  for target in "${TARGETS[@]}"; do
    for entry in "$target"/*; do
      dest="$(link_target "$entry")"
      case "$dest" in
        "$SKILLS_DIR"/*)
          rm "$entry"
          say "Removed $(basename "$entry") from $target"
          ;;
      esac
    done
  done
  rm -rf "$SNAPSHOT" "$BIN" "$SELF" "$BASE"/.download.* "$BASE"/.install.* "$BASE"/.gh.*
  rmdir "$BASE" 2>/dev/null || true
  say ""
  say "The BacAlt skills and the hourly update are removed."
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
