#!/bin/bash
# Tests install.sh end to end in a throwaway home folder. It never touches your
# own ~/.claude, ~/.agents, ~/.bacalt or launchd.
#
#   test/test.sh        Uses fake skill downloads. Needs no network.
#   test/test.sh real   Also downloads the GitHub CLI and a real snapshot of
#                       BACALT_SKILLS_REPO (default bacaltHQ/skills).
#                       Needs GH_TOKEN with read access to that repo.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
export BACALT_SKILLS_NO_SCHEDULE=1
export BACALT_INSTALLER_URL="file://$ROOT/install.sh"
ARCHIVES="$TMP/archives"
export BACALT_SKILLS_ARCHIVE_DIR="$ARCHIVES"
mkdir -p "$HOME"

BASE="$HOME/.bacalt"
SKILLS="$BASE/skills/skills"
SELF="$BASE/install.sh"
PLIST="$HOME/Library/LaunchAgents/bio.bacalt.skills-update.plist"
FAILED=0

pass() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILED=1; }
check() {
  local description="$1"
  shift
  if "$@"; then pass "$description"; else fail "$description"; fi
}
points_to() { [ "$(readlink "$1" 2>/dev/null)" = "$2" ]; }
not_there() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
equals() { [ "$1" = "$2" ]; }

# Makes the fake GitHub serve commit $1 holding the skills named after it.
make_archive() {
  local sha="$1" name dir
  shift
  rm -rf "$ARCHIVES"
  mkdir -p "$ARCHIVES/src/bacaltHQ-skills-$sha/skills"
  for name in "$@"; do
    dir="$ARCHIVES/src/bacaltHQ-skills-$sha/skills/$name"
    mkdir -p "$dir"
    printf -- '---\nname: %s\ndescription: Test skill %s.\n---\n\nBody.\n' "$name" "$name" >"$dir/SKILL.md"
  done
  tar -czf "$ARCHIVES/skills.tar.gz" -C "$ARCHIVES/src" "bacaltHQ-skills-$sha"
  echo "$sha" >"$ARCHIVES/sha"
}

# A staff member already has a skill called "taken".
mkdir -p "$HOME/.claude/skills/taken"
echo "mine" >"$HOME/.claude/skills/taken/SKILL.md"
make_archive aaaa alpha taken

echo "== setup through curl | bash"
curl -fsSL "$BACALT_INSTALLER_URL" | bash >"$TMP/setup.log"
check "setup downloads the skills" test -f "$SKILLS/alpha/SKILL.md"
check "setup records the commit" equals "$(cat "$BASE/skills/.bacalt-sha")" aaaa
check "alpha is linked for Claude Code" points_to "$HOME/.claude/skills/alpha" "$SKILLS/alpha"
check "alpha is linked for Codex" points_to "$HOME/.agents/skills/alpha" "$SKILLS/alpha"
check "the user's own taken skill stays" equals "$(cat "$HOME/.claude/skills/taken/SKILL.md")" mine
check "taken is linked where the name is free" points_to "$HOME/.agents/skills/taken" "$SKILLS/taken"
check "setup saves the installer" cmp -s "$SELF" "$ROOT/install.sh"
check "the launchd job file is valid" plutil -lint -s "$PLIST"
check "the launchd job runs the saved installer" grep -q "<string>$SELF</string>" "$PLIST"
check "setup says what it installed" grep -q "Installed skills: alpha" "$TMP/setup.log"

echo "== setup again"
curl -fsSL "$BACALT_INSTALLER_URL" | bash >/dev/null
check "running setup twice keeps the links" points_to "$HOME/.claude/skills/alpha" "$SKILLS/alpha"

echo "== update"
make_archive bbbb beta taken
bash "$SELF" update >"$TMP/update.log"
check "update adds beta" points_to "$HOME/.claude/skills/beta" "$SKILLS/beta"
check "update removes the alpha link" not_there "$HOME/.claude/skills/alpha"
check "update removes the alpha link for Codex" not_there "$HOME/.agents/skills/alpha"
check "update records the new commit" equals "$(cat "$BASE/skills/.bacalt-sha")" bbbb
check "update logs with timestamps" grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} .*Updated the skills to bbbb' "$TMP/update.log"
check "update leaves no temporary folders" not_there "$(find "$BASE" -maxdepth 1 -name '.download.*' | head -n 1)"

echo "== update with nothing new"
bash "$SELF" update >"$TMP/quiet.log"
check "a quiet update logs nothing" [ ! -s "$TMP/quiet.log" ]

echo "== installer update"
cp "$ROOT/install.sh" "$TMP/new-install.sh"
echo "# A newer installer." >>"$TMP/new-install.sh"
BACALT_INSTALLER_URL="file://$TMP/new-install.sh" bash "$SELF" update >"$TMP/self.log"
check "update replaces the saved installer" cmp -s "$SELF" "$TMP/new-install.sh"
check "update logs the installer update" grep -q "Updated the installer" "$TMP/self.log"
echo "this is not bash (" >"$TMP/broken-install.sh"
BACALT_INSTALLER_URL="file://$TMP/broken-install.sh" bash "$SELF" update >/dev/null
check "update ignores an installer with syntax errors" cmp -s "$SELF" "$TMP/new-install.sh"
cp "$ROOT/install.sh" "$SELF"

echo "== update without network"
BACALT_SKILLS_ARCHIVE_DIR="$TMP/missing" bash "$SELF" update >"$TMP/offline.log"
check "an offline update keeps the skills" points_to "$HOME/.claude/skills/beta" "$SKILLS/beta"
check "an offline update says it will retry" grep -q "try again" "$TMP/offline.log"

echo "== broken download"
make_archive cccc gamma
echo "not a tarball" >"$ARCHIVES/skills.tar.gz"
bash "$SELF" update >"$TMP/broken.log"
check "a broken download keeps the skills" points_to "$HOME/.claude/skills/beta" "$SKILLS/beta"
check "a broken download keeps the commit" equals "$(cat "$BASE/skills/.bacalt-sha")" bbbb
check "a broken download says it will retry" grep -q "Couldn't download" "$TMP/broken.log"

echo "== uninstall"
bash "$SELF" uninstall >/dev/null
check "uninstall removes beta" not_there "$HOME/.claude/skills/beta"
check "uninstall removes taken from Codex" not_there "$HOME/.agents/skills/taken"
check "uninstall keeps the user's own skill" equals "$(cat "$HOME/.claude/skills/taken/SKILL.md")" mine
check "uninstall removes ~/.bacalt" not_there "$BASE"
check "uninstall removes the launchd job file" not_there "$PLIST"

if [ "${1:-}" = "real" ]; then
  echo "== real download of the GitHub CLI and ${BACALT_SKILLS_REPO:-bacaltHQ/skills}"
  : "${GH_TOKEN:?test/test.sh real needs GH_TOKEN}"
  unset BACALT_SKILLS_ARCHIVE_DIR
  export BACALT_GH_DOWNLOAD=1
  export HOME="$TMP/realhome"
  mkdir -p "$HOME"
  curl -fsSL "$BACALT_INSTALLER_URL" | bash >"$TMP/real.log" 2>&1 || true
  sed 's/^/      /' "$TMP/real.log"
  check "setup downloads the GitHub CLI" "$HOME/.bacalt/bin/gh" --version
  check "setup records a real commit" grep -qE '^[0-9a-f]{40}$' "$HOME/.bacalt/skills/.bacalt-sha"
  check "setup finishes" grep -q "^Done\.\|Done\." "$TMP/real.log"
  bash "$HOME/.bacalt/install.sh" update >"$TMP/real-update.log" 2>&1
  check "a real update with nothing new logs nothing" [ ! -s "$TMP/real-update.log" ]
  bash "$HOME/.bacalt/install.sh" uninstall >/dev/null
  check "uninstall removes the real install" not_there "$HOME/.bacalt"
fi

echo ""
if [ "$FAILED" = 0 ]; then
  echo "All tests passed."
else
  echo "Some tests failed."
  exit 1
fi
