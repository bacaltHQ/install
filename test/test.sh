#!/bin/bash
# Tests install.sh end to end in a throwaway home folder, on a Mac or Linux.
# It never touches your own ~/.claude, ~/.agents, ~/.bacalt, launchd, systemd
# or crontab.
#
#   test/test.sh        Uses fake downloads and a fake tool layer. Needs no network.
#   test/test.sh real   Also downloads the GitHub CLI, the pinned Node.js and a
#                       real snapshot of BACALT_REPO (default bacaltHQ/tooling).
#                       Needs GH_TOKEN with read access to that repo.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
export BACALT_NO_SCHEDULE=1
export BACALT_INSTALLER_URL="file://$ROOT/install.sh"
export XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state"
ARCHIVES="$TMP/archives"
export BACALT_ARCHIVE_DIR="$ARCHIVES"
mkdir -p "$HOME"

BASE="$HOME/.bacalt"
SKILLS="$BASE/tooling/skills"
SELF="$BASE/install.sh"
TOOLS_LOG="$HOME/fake-tools.log"
NODE_PIN="24.24.0"
FAILED=0

case "$(uname -s)" in
  Darwin) JOB_FILE="$HOME/Library/LaunchAgents/bio.bacalt.tooling-update.plist" ;;
  *) JOB_FILE="$XDG_CONFIG_HOME/systemd/user/bacalt-tooling-update.service" ;;
esac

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
logged() { grep -q -- "$1" "$TOOLS_LOG" 2>/dev/null; }

# Makes the fake GitHub serve commit $1 holding the skills named after it, and
# a fake tool layer that records each call in ~/fake-tools.log.
make_archive() {
  local sha="$1" name top
  shift
  rm -rf "$ARCHIVES"
  top="$ARCHIVES/src/bacaltHQ-tooling-$sha"
  mkdir -p "$top/skills" "$top/scripts/tools" "$top/tools"
  for name in "$@"; do
    mkdir -p "$top/skills/$name"
    printf -- '---\nname: %s\ndescription: Test skill %s.\n---\n\nBody.\n' "$name" "$name" >"$top/skills/$name/SKILL.md"
  done
  cat >"$top/scripts/tools/main.mjs" <<'EOF'
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
const line = `${process.argv[2]} installer=${process.env.BACALT_INSTALLER} node=${process.env.BACALT_NODE} version=${process.version}\n`;
fs.appendFileSync(path.join(os.homedir(), "fake-tools.log"), line);
process.exit(process.env.FAKE_TOOLS_FAIL ? 1 : 0);
EOF
  printf '{\n  "version": "%s",\n  "minimum": "%s"\n}\n' "$NODE_PIN" "${NODE_MINIMUM:-0.0.1}" >"$top/tools/node.json"
  tar -czf "$ARCHIVES/snapshot.tar.gz" -C "$ARCHIVES/src" "bacaltHQ-tooling-$sha"
  echo "$sha" >"$ARCHIVES/sha"
}

# A staff member already has a skill called "taken", and the first version of
# the installer left its snapshot and a link behind.
mkdir -p "$HOME/.claude/skills/taken" "$BASE/skills/skills/old"
echo "mine" >"$HOME/.claude/skills/taken/SKILL.md"
echo "v1" >"$BASE/skills/.bacalt-sha"
printf -- '---\nname: old\ndescription: Old.\n---\n' >"$BASE/skills/skills/old/SKILL.md"
ln -s "$BASE/skills/skills/old" "$HOME/.claude/skills/old"
make_archive aaaa alpha taken

echo "== setup through curl | bash"
curl -fsSL "$BACALT_INSTALLER_URL" | bash >"$TMP/setup.log"
check "setup downloads the snapshot" test -f "$SKILLS/alpha/SKILL.md"
check "setup records the commit" equals "$(cat "$BASE/tooling/.bacalt-sha")" aaaa
check "alpha is linked for Claude Code" points_to "$HOME/.claude/skills/alpha" "$SKILLS/alpha"
check "alpha is linked for Codex" points_to "$HOME/.agents/skills/alpha" "$SKILLS/alpha"
check "the user's own taken skill stays" equals "$(cat "$HOME/.claude/skills/taken/SKILL.md")" mine
check "taken is linked where the name is free" points_to "$HOME/.agents/skills/taken" "$SKILLS/taken"
check "setup saves the installer" cmp -s "$SELF" "$ROOT/install.sh"
check "setup writes the hourly job" test -f "$JOB_FILE"
check "the job runs the saved installer" grep -q "$SELF" "$JOB_FILE"
if [ "$(uname -s)" = "Darwin" ]; then
  check "the launchd job file is valid" plutil -lint -s "$JOB_FILE"
else
  check "setup writes the hourly systemd timer" grep -q "OnUnitActiveSec=1h" "${JOB_FILE%.service}.timer"
fi
check "setup says what it installed" grep -q "Installed skills: alpha" "$TMP/setup.log"
check "setup runs the tools' update" logged "^update installer=$SELF node=/"
check "setup uses the Node.js on PATH when it's new enough" not_there "$BASE/runtime/node"
check "setup removes the old version's link" not_there "$HOME/.claude/skills/old"
check "setup removes the old version's snapshot" not_there "$BASE/skills"

echo "== setup again"
curl -fsSL "$BACALT_INSTALLER_URL" | bash >/dev/null
check "running setup twice keeps the links" points_to "$HOME/.claude/skills/alpha" "$SKILLS/alpha"

echo "== tools that fail"
FAKE_TOOLS_FAIL=1 bash "$SELF" setup >"$TMP/failing.log" 2>&1
check "setup still finishes when a tool fails" grep -q "Done\." "$TMP/failing.log"
check "setup warns when a tool fails" grep -q "some BacAlt tools didn't install" "$TMP/failing.log"
check "the skills stay when a tool fails" points_to "$HOME/.claude/skills/alpha" "$SKILLS/alpha"

echo "== update"
: >"$TOOLS_LOG"
make_archive bbbb beta taken
bash "$SELF" update >"$TMP/update.log"
check "update adds beta" points_to "$HOME/.claude/skills/beta" "$SKILLS/beta"
check "update removes the alpha link" not_there "$HOME/.claude/skills/alpha"
check "update removes the alpha link for Codex" not_there "$HOME/.agents/skills/alpha"
check "update records the new commit" equals "$(cat "$BASE/tooling/.bacalt-sha")" bbbb
check "update logs with timestamps" grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} .*Updated the skills and tools to bbbb' "$TMP/update.log"
check "update runs the tools' update" logged "^update installer=$SELF"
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
BACALT_ARCHIVE_DIR="$TMP/missing" bash "$SELF" update >"$TMP/offline.log"
check "an offline update keeps the skills" points_to "$HOME/.claude/skills/beta" "$SKILLS/beta"
check "an offline update says it will retry" grep -q "try again" "$TMP/offline.log"

echo "== broken download"
make_archive cccc gamma
echo "not a tarball" >"$ARCHIVES/snapshot.tar.gz"
bash "$SELF" update >"$TMP/broken.log" 2>&1
check "a broken download keeps the skills" points_to "$HOME/.claude/skills/beta" "$SKILLS/beta"
check "a broken download keeps the commit" equals "$(cat "$BASE/tooling/.bacalt-sha")" bbbb
check "a broken download says it will retry" grep -q "Couldn't download" "$TMP/broken.log"

echo "== uninstall when a tool can't be removed"
FAKE_TOOLS_FAIL=1 bash "$SELF" uninstall >"$TMP/stuck.log" 2>&1 && stuck=0 || stuck=$?
check "uninstall fails when a tool can't be removed" [ "$stuck" = 1 ]
check "uninstall keeps ~/.bacalt for another try" test -f "$SELF"
check "uninstall says to try again" grep -q "Run the uninstall command again" "$TMP/stuck.log"

echo "== uninstall"
: >"$TOOLS_LOG"
bash "$SELF" uninstall >/dev/null
check "uninstall removes the tools" logged "^remove installer=$SELF"
check "uninstall removes beta" not_there "$HOME/.claude/skills/beta"
check "uninstall removes taken from Codex" not_there "$HOME/.agents/skills/taken"
check "uninstall keeps the user's own skill" equals "$(cat "$HOME/.claude/skills/taken/SKILL.md")" mine
check "uninstall removes ~/.bacalt" not_there "$BASE"
check "uninstall removes the hourly job" not_there "$JOB_FILE"
check "uninstall removes the hourly timer" not_there "${JOB_FILE%.service}.timer"

echo "== first update of an old install, offline"
export HOME="$TMP/oldhome"
mkdir -p "$HOME/.bacalt/skills/skills/old" "$HOME/.claude/skills"
cp "$ROOT/install.sh" "$HOME/.bacalt/install.sh"
echo "v1" >"$HOME/.bacalt/skills/.bacalt-sha"
printf -- '---\nname: old\ndescription: Old.\n---\n' >"$HOME/.bacalt/skills/skills/old/SKILL.md"
ln -s "$HOME/.bacalt/skills/skills/old" "$HOME/.claude/skills/old"
BACALT_ARCHIVE_DIR="$TMP/missing" bash "$HOME/.bacalt/install.sh" update >/dev/null 2>&1
check "an offline first update keeps the old link" points_to "$HOME/.claude/skills/old" "$HOME/.bacalt/skills/skills/old"
make_archive eeee old
echo "not a tarball" >"$ARCHIVES/snapshot.tar.gz"
bash "$HOME/.bacalt/install.sh" update >/dev/null 2>&1
check "a failed first download keeps the old link" points_to "$HOME/.claude/skills/old" "$HOME/.bacalt/skills/skills/old"
check "a failed first download keeps the old snapshot" test -f "$HOME/.bacalt/skills/skills/old/SKILL.md"
make_archive eeee old
bash "$HOME/.bacalt/install.sh" update >/dev/null 2>&1
check "the first good update moves the link to the new snapshot" points_to "$HOME/.claude/skills/old" "$HOME/.bacalt/tooling/skills/old"
check "the first good update removes the old snapshot" not_there "$HOME/.bacalt/skills"

if [ "${1:-}" = "real" ]; then
  : "${GH_TOKEN:?test/test.sh real needs GH_TOKEN}"

  echo "== real download of the pinned Node.js $NODE_PIN"
  export HOME="$TMP/nodehome"
  TOOLS_LOG="$HOME/fake-tools.log"
  mkdir -p "$HOME"
  NODE_MINIMUM="99.0.0" make_archive dddd delta
  # An older pinned runtime is already there, as after a version bump.
  mkdir -p "$HOME/.bacalt/runtime/node-v1.0.0/bin"
  printf '#!/bin/sh\necho v1.0.0\n' >"$HOME/.bacalt/runtime/node-v1.0.0/bin/node"
  chmod +x "$HOME/.bacalt/runtime/node-v1.0.0/bin/node"
  ln -s "$HOME/.bacalt/runtime/node-v1.0.0" "$HOME/.bacalt/runtime/node"
  BACALT_IGNORE_SYSTEM_NODE=1 bash "$ROOT/install.sh" >"$TMP/node.log" 2>&1 || true
  check "setup downloads Node.js $NODE_PIN" equals "$("$HOME/.bacalt/runtime/node/bin/node" --version 2>/dev/null)" "v$NODE_PIN"
  check "the tools run on the downloaded Node.js" logged "node=$HOME/.bacalt/runtime/node/bin/node version=v$NODE_PIN"
  bash "$HOME/.bacalt/install.sh" uninstall >/dev/null

  echo "== real download of the GitHub CLI and ${BACALT_REPO:-bacaltHQ/tooling}"
  unset BACALT_ARCHIVE_DIR
  export BACALT_GH_DOWNLOAD=1
  export HOME="$TMP/realhome"
  mkdir -p "$HOME"
  curl -fsSL "$BACALT_INSTALLER_URL" | bash >"$TMP/real.log" 2>&1 || true
  sed 's/^/      /' "$TMP/real.log"
  check "setup downloads the GitHub CLI" "$HOME/.bacalt/bin/gh" --version
  check "setup records a real commit" grep -qE '^[0-9a-f]{40}$' "$HOME/.bacalt/tooling/.bacalt-sha"
  check "setup finishes" grep -q "Done\." "$TMP/real.log"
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
