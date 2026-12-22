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
PROXY_PID=""
trap '[ -z "$PROXY_PID" ] || kill "$PROXY_PID" 2>/dev/null; rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
export BACALT_NO_SCHEDULE=1
# Only the team proxy tests below run Fair Share, against a fake proxy.
export BACALT_SKIP_FAIRSHARE=1
# test/accounts.sh and test/tailscale.sh cover the network step.
export BACALT_SKIP_NETWORK=1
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
not_logged() { ! logged "$1"; }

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
if (process.env.FAKE_TOOLS_RTK && process.argv[2] === "update") {
  const bin = path.join(os.homedir(), ".bacalt", "bin");
  fs.mkdirSync(bin, { recursive: true });
  fs.writeFileSync(path.join(bin, "rtk"), "#!/bin/sh\n", { mode: 0o755 });
}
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

echo "== the BacAlt team proxy"
export HOME="$TMP/fshome"
BASE="$HOME/.bacalt"
SELF="$BASE/install.sh"
TOOLS_LOG="$HOME/fake-tools.log"
mkdir -p "$HOME" "$TMP/proxy" "$TMP/fairshare"
FS_V13="https://raw.githubusercontent.com/isinghmitesh/cli-proxy-plugins/fairshare-v0.13.0/fairshare/"
FS_V14="https://raw.githubusercontent.com/isinghmitesh/cli-proxy-plugins/fairshare-v0.14.0/fairshare/"
echo "$FS_V13" >"$TMP/proxy/scripts"
node "$ROOT/test/fake-proxy.mjs" "$TMP/proxy" &
PROXY_PID=$!
for _ in $(seq 100); do [ -s "$TMP/proxy/port" ] && break; sleep 0.1; done
PORT="$(cat "$TMP/proxy/port")"
# Fair Share's setup.sh, faked: it records how it ran and saves the key, as the
# real one does.
cat >"$TMP/fairshare/setup.sh" <<'FAKE'
#!/bin/sh
printf 'fairshare args=%s url=%s key=%s model=%s models=%s t3=%s rtk=%s\n' "$*" "$FAIRSHARE_URL" "$FAIRSHARE_KEY" "$FAIRSHARE_AGY_MODEL" "$FAIRSHARE_AGY_MODELS" "${FAIRSHARE_ENABLE_T3_ANTIGRAVITY:-}" "$(command -v rtk || true)" >>"$HOME/fake-tools.log"
[ -z "${FAKE_FS_FAIL:-}" ] || { echo "fairshare setup: failed on purpose" >&2; exit 1; }
case "${1:-}" in
  --undo) rm -rf "$HOME/.config/fairshare" ;;
  *) mkdir -p "$HOME/.config/fairshare" && printf '%s' "$FAIRSHARE_KEY" >"$HOME/.config/fairshare/key" && echo "base=$FAIRSHARE_URL" >"$HOME/.config/fairshare/setup-state" ;;
esac
FAKE
FS=(env -u BACALT_SKIP_FAIRSHARE FAIRSHARE_URL="http://127.0.0.1:$PORT" BACALT_FAIRSHARE_SCRIPTS="file://$TMP/fairshare/")
make_archive ffff alpha

"${FS[@]}" bash "$ROOT/install.sh" >"$TMP/fs-nokey.log" 2>&1 && status=0 || status=$?
check "setup without a team key says so" grep -qi "there's no team key" "$TMP/fs-nokey.log"
check "setup without a team key says what's left" grep -q "Step 3, the team key: ask a BacAlt admin" "$TMP/fs-nokey.log"
check "setup without a team key exits with an error" [ "$status" = 1 ]
check "setup without a team key still installs the skills" points_to "$HOME/.claude/skills/alpha" "$BASE/tooling/skills/alpha"
check "setup without a team key doesn't run Fair Share" not_logged "^fairshare"

FAIRSHARE_KEY=sk-team-bad "${FS[@]}" bash "$SELF" setup >"$TMP/fs-bad.log" 2>&1 && status=0 || status=$?
check "setup says when the proxy refuses the key" grep -q "didn't accept that team key" "$TMP/fs-bad.log"
check "setup with a refused key says what's left" grep -q "Step 3, the team key" "$TMP/fs-bad.log"
check "setup with a refused key exits with an error" [ "$status" = 1 ]
check "setup with a refused key doesn't run Fair Share" not_logged "^fairshare"

: >"$TOOLS_LOG"
FAIRSHARE_KEY=sk-team-good FAKE_TOOLS_RTK=1 "${FS[@]}" bash "$SELF" setup >"$TMP/fs.log" 2>&1
check "setup runs Fair Share before the tools" equals "$(head -n 2 "$TOOLS_LOG" | cut -d' ' -f1 | tr '\n' ' ')" "fairshare update "
check "Fair Share gets the key and the proxy's public address" logged "^fairshare args= url=http://127.0.0.1:$PORT key=sk-team-good "
check "Fair Share gets the agy models" logged "model=Gemini 4 Hydrogen (High) models=claude-opus-5-5 gpt-6.1-sol "
check "Fair Share turns Antigravity on in T3 Code" logged "^fairshare args= .* t3=1 "
check "setup says to open T3 Code once" grep -q "T3 Code hasn't been opened on this computer yet" "$TMP/fs.log"
# install.sh puts these folders on PATH, so a computer with rtk in one of
# them needs no second run.
if PATH="/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin:/usr/bin:/bin:$PATH" command -v rtk >/dev/null 2>&1; then
  check "Fair Share runs once when rtk is already installed" equals "$(grep -c '^fairshare' "$TOOLS_LOG")" 1
else
  check "Fair Share runs again without installing, once rtk is there" logged "^fairshare args=--no-install .* rtk=$BASE/bin/rtk\$"
  check "setup runs the tools step after that" equals "$(tail -n 1 "$TOOLS_LOG" | cut -d' ' -f1)" update
fi
check "setup records the Fair Share version" equals "$(cat "$BASE/fairshare-scripts")" "$FS_V13"
check "setup leaves no temporary Fair Share files" not_there "$(find "$BASE" -maxdepth 1 -name '.fairshare.*' | head -n 1)"

: >"$TOOLS_LOG"
"${FS[@]}" bash "$SELF" setup >"$TMP/fs-again.log" 2>&1
check "setup again uses the saved key" logged "^fairshare args= url=.* key=sk-team-good "
check "setup again runs Fair Share once" equals "$(grep -c '^fairshare' "$TOOLS_LOG")" 1

: >"$TOOLS_LOG"
"${FS[@]}" bash "$SELF" update >"$TMP/fs-update.log" 2>&1
check "the hourly update leaves Fair Share alone while its version stays" not_logged "^fairshare"

mkdir -p "$HOME/.t3/userdata"
"${FS[@]}" bash "$SELF" update >"$TMP/fs-t3.log" 2>&1
check "the hourly update reruns Fair Share once T3 Code has been opened" logged "^fairshare args=--no-install "
: >"$TOOLS_LOG"
"${FS[@]}" bash "$SELF" update >"$TMP/fs-t3-again.log" 2>&1
check "the hourly update runs it only once for that" not_logged "^fairshare"
mkdir -p "$HOME/.t3/caches"
echo '{"status":"ready","checkedAt":"2026-12-21T20:00:00.000Z","models":[{"slug":"gemini-4-neon","name":"Gemini 4 Neon"},{"slug":"gemini-4-hydrogen","name":"Gemini 4 Hydrogen"}]}' >"$HOME/.t3/caches/antigravity.json"
"${FS[@]}" bash "$SELF" update >"$TMP/fs-cache.log" 2>&1
check "the hourly update reruns Fair Share once T3 Code lists Antigravity's models" logged "^fairshare args=--no-install "
: >"$TOOLS_LOG"
# T3 Code rewrites the cache on every check, with a new time in it.
echo '{"status":"ready","checkedAt":"2026-12-21T21:00:00.000Z","models":[{"slug":"gemini-4-neon","name":"Gemini 4 Neon"},{"slug":"gemini-4-hydrogen","name":"Gemini 4 Hydrogen"}]}' >"$HOME/.t3/caches/antigravity.json"
"${FS[@]}" bash "$SELF" update >"$TMP/fs-cache-same.log" 2>&1
check "the hourly update leaves Fair Share alone while that list stays the same" not_logged "^fairshare"

echo "$FS_V14" >"$TMP/proxy/scripts"
"${FS[@]}" bash "$SELF" update >"$TMP/fs-moved.log" 2>&1
check "the hourly update runs the tools step after Fair Share" equals "$(tail -n 1 "$TOOLS_LOG" | cut -d' ' -f1)" update
check "the hourly update reruns Fair Share for a new version, installing nothing" logged "^fairshare args=--no-install url=http://127.0.0.1:$PORT key=sk-team-good "
check "the hourly update records the new version" equals "$(cat "$BASE/fairshare-scripts")" "$FS_V14"
check "the hourly update says so" grep -q "Updated the BacAlt team proxy setup to fairshare-v0.14.0" "$TMP/fs-moved.log"

echo "${FS_V14/0.14.0/0.15.0}" >"$TMP/proxy/scripts"
: >"$TOOLS_LOG"
BACALT_ARCHIVE_DIR="$TMP/missing" FAKE_FS_FAIL=1 "${FS[@]}" bash "$SELF" update >"$TMP/fs-failed.log" 2>&1
check "the tools step follows a failed rerun, with GitHub out of reach" equals "$(cut -d' ' -f1 "$TOOLS_LOG" | tr '\n' ' ')" "fairshare update "
check "a failed hourly rerun keeps the old version for another try" equals "$(cat "$BASE/fairshare-scripts")" "$FS_V14"
check "a failed hourly rerun says it will retry" grep -q "Couldn't update the BacAlt team proxy setup" "$TMP/fs-failed.log"

: >"$TOOLS_LOG"
echo "https://example.com/isinghmitesh/cli-proxy-plugins/fairshare-v9.9.9/fairshare/" >"$TMP/proxy/scripts"
"${FS[@]}" bash "$SELF" update >"$TMP/fs-elsewhere.log" 2>&1
check "the hourly update ignores scripts from anywhere else" not_logged "^fairshare"

FAKE_FS_FAIL=1 "${FS[@]}" bash "$SELF" uninstall >"$TMP/fs-stuck.log" 2>&1 && stuck=0 || stuck=$?
check "uninstall fails when Fair Share's undo fails" [ "$stuck" = 1 ]
check "uninstall keeps ~/.bacalt to undo Fair Share later" test -f "$BASE/fairshare-scripts"
"${FS[@]}" bash "$SELF" uninstall >"$TMP/fs-uninstall.log" 2>&1
check "uninstall undoes Fair Share's setup" logged "^fairshare args=--undo "
check "uninstall removes ~/.bacalt with the team proxy" not_there "$BASE"
kill "$PROXY_PID" 2>/dev/null || true
PROXY_PID=""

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

echo "== an hourly update that gets no answer from GitHub"
export HOME="$TMP/offlinehome"
mkdir -p "$HOME/.bacalt/bin"
cp "$ROOT/install.sh" "$HOME/.bacalt/install.sh"
# Signed in, but every request fails with $FAKE_GH_ERROR.
cat >"$HOME/.bacalt/bin/gh" <<'EOF_GH'
#!/bin/sh
if [ "$1 $2" = "auth token" ]; then echo ghu_faketoken123; exit 0; fi
echo "$FAKE_GH_ERROR" >&2
exit 1
EOF_GH
chmod +x "$HOME/.bacalt/bin/gh"
env -u BACALT_ARCHIVE_DIR FAKE_GH_ERROR="error connecting to api.github.com" bash "$HOME/.bacalt/install.sh" update >"$TMP/offline.log" 2>&1 || true
check "an offline update says GitHub is out of reach" grep -q "Couldn't reach GitHub" "$TMP/offline.log"
env -u BACALT_ARCHIVE_DIR FAKE_GH_ERROR="gh: Bad credentials (HTTP 401)" bash "$HOME/.bacalt/install.sh" update >"$TMP/refused.log" 2>&1 || true
check "an update with a refused sign-in says to sign in again" grep -q "Signed out of GitHub" "$TMP/refused.log"

echo "== a GitHub sign-in that expires"
export HOME="$TMP/expiringhome"
mkdir -p "$HOME/.bacalt/bin"
# The repo opens, the sign-in is the 8-hour kind, and nothing downloads.
cat >"$HOME/.bacalt/bin/gh" <<'EOF_GH'
#!/bin/sh
case "$*" in
  "auth login --help") echo "$FAKE_GH_FLAGS" ;;
  "auth login "*) echo "$*" >>"$HOME/login.log" ;;
  "auth status "*) [ -f "$HOME/login.log" ] || echo "  - Expiring token that gh refreshes automatically" ;;
  *--silent*|--version) ;;
  *) exit 1 ;;
esac
EOF_GH
# Keeps the test from opening a browser.
printf '#!/bin/sh\n' >"$HOME/.bacalt/bin/open"
cp "$HOME/.bacalt/bin/open" "$HOME/.bacalt/bin/xdg-open"
chmod +x "$HOME/.bacalt/bin/"*
for _ in 1 2; do env -u BACALT_ARCHIVE_DIR FAKE_GH_FLAGS="--clipboard --no-expiring" bash "$ROOT/install.sh" >"$TMP/expiring.log" 2>&1 || true; done
copy="--clipboard"
if [ "$(uname)" != "Darwin" ] && ! command -v wl-copy >/dev/null && ! command -v xclip >/dev/null && ! command -v xsel >/dev/null; then copy="--clipboard=false"; fi
check "setup replaces a sign-in that expires, once" equals "$(cat "$HOME/login.log")" "auth login --hostname github.com --git-protocol https --web $copy --no-expiring"
rm "$HOME/login.log"
env -u BACALT_ARCHIVE_DIR FAKE_GH_FLAGS="" bash "$ROOT/install.sh" >"$TMP/oldgh.log" 2>&1 || true
check "an older gh gets no flags it doesn't know" equals "$(cat "$HOME/login.log")" "auth login --hostname github.com --git-protocol https --web"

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
