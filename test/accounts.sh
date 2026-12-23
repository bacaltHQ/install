#!/bin/bash
# Tests setup's questions: signing in, wrong accounts, wrong team keys, waiting
# for access and running setup again. It answers them through a pseudo-terminal,
# against a fake GitHub CLI, Tailscale and team proxy, in throwaway home folders.
# Needs python3 and node, and no network.
#
#   test/accounts.sh
#
# The scenarios don't share anything, so they run at the same time.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
PROXY_PID=""
trap '[ -z "$PROXY_PID" ] || kill "$PROXY_PID" 2>/dev/null; rm -rf "$TMP"' EXIT

export BACALT_NO_SCHEDULE=1 BACALT_NO_OPEN=1 BACALT_POLL_SECONDS=2
export BACALT_INSTALLER_URL="file://$ROOT/install.sh"
unset FAIRSHARE_KEY GH_TOKEN GITHUB_TOKEN BACALT_ARCHIVE_DIR XDG_CONFIG_HOME XDG_STATE_HOME DISPLAY WAYLAND_DISPLAY

mkdir -p "$TMP/proxy" "$TMP/fairshare" "$TMP/snapshot/tooling/skills/alpha"
printf -- '---\nname: alpha\ndescription: Test.\n---\n' >"$TMP/snapshot/tooling/skills/alpha/SKILL.md"
tar -czf "$TMP/snapshot.tar.gz" -C "$TMP/snapshot" tooling
echo "https://raw.githubusercontent.com/isinghmitesh/cli-proxy-plugins/fairshare-v0.14.0/fairshare/" >"$TMP/proxy/scripts"
node "$ROOT/test/fake-proxy.mjs" "$TMP/proxy" &
PROXY_PID=$!
for _ in $(seq 100); do [ -s "$TMP/proxy/port" ] && break; sleep 0.1; done
FAIRSHARE_URL="http://127.0.0.1:$(cat "$TMP/proxy/port")"
export FAIRSHARE_URL BACALT_FAIRSHARE_SCRIPTS="file://$TMP/fairshare/"
cat >"$TMP/fairshare/setup.sh" <<'EOF'
mkdir -p "$HOME/.config/fairshare"
printf '%s' "$FAIRSHARE_KEY" >"$HOME/.config/fairshare/key"
EOF

# The fake gh keeps the signed-in account in ~/gh/login. ~/gh/next holds the
# accounts the next sign-ins use, one per line, where "fail" is a failed one.
# ~/gh/<account> holds "yes" for an account with access, or its membership.
cat >"$TMP/gh" <<'EOF'
#!/bin/bash
login="$(cat "$HOME/gh/login" 2>/dev/null)"
state="$(cat "$HOME/gh/$login" 2>/dev/null)"
case "$1 $2" in
  "auth login")
    [ "${3:-}" != --help ] || { echo "      --no-expiring[=true|false]"; exit 0; }
    echo "$*" >>"$HOME/gh/logins"
    next="$(head -n 1 "$HOME/gh/next")"
    sed '1d' "$HOME/gh/next" >"$HOME/gh/rest" && mv "$HOME/gh/rest" "$HOME/gh/next"
    [ "$next" != fail ] || exit 1
    echo "$next" >"$HOME/gh/login"
    rm -f "$HOME/gh/expiring"
    ;;
  "auth status") [ ! -f "$HOME/gh/expiring" ] || echo "  - Expiring token that gh refreshes automatically" ;;
  "api user") [ -n "$login" ] && echo "$login" || { echo '{"message":"Bad credentials"}'; exit 1; } ;;
  "api user/memberships/orgs/bacaltHQ")
    # Someone accepts the invitation while setup waits.
    if [ "$state" = pending ]; then echo yes >"$HOME/gh/$login"; fi
    [ -n "$state" ] && echo "$state" || { echo '{"message":"Not Found"}'; exit 1; }
    ;;
  "api repos/bacaltHQ/tooling") [ "$state" = yes ] ;;
  "api repos/bacaltHQ/tooling/commits/main") [ "$state" = yes ] && echo 0123456789 ;;
  "api repos/bacaltHQ/tooling/tarball/"*) [ "$state" = yes ] && cat "__TMP__/snapshot.tar.gz" ;;
  *) exit 1 ;;
esac
EOF
sed "s|__TMP__|$TMP|" "$TMP/gh" >"$TMP/gh2" && mv "$TMP/gh2" "$TMP/gh"

# The fake Tailscale works like the fake gh, with its files in ~/ts.
cat >"$TMP/tailscale" <<'EOF'
#!/bin/bash
dir="__DIR__"
login="$(cat "$dir/login" 2>/dev/null)"
case "$1" in
  status)
    state=Running; [ -n "$login" ] || state=NeedsLogin
    printf '{\n  "BackendState": "%s",\n  "Self": {\n    "HostName": "test-host",\n    "UserID": 7\n  },\n  "User": {\n    "7": {\n      "ID": 7,\n      "LoginName": "%s"\n    }\n  }\n}\n' "$state" "$login"
    ;;
  debug) printf '{\n\t"ControlURL": "https://hs.bacalt.ai"\n}\n' ;;
  ip) echo 100.64.0.9 ;;
  version) echo 1.106.5 ;;
  login)
    next="$(head -n 1 "$dir/next")"
    sed '1d' "$dir/next" >"$dir/rest" && mv "$dir/rest" "$dir/next"
    [ "$next" != fail ] || exit 1
    printf 'To authenticate, visit:\n\n\thttps://hs.bacalt.ai/register/abc\n' >&2
    echo "$next" >"$dir/login"
    touch "__TMP__/proxy/joined"
    ;;
esac
EOF

FAILED=0
pass() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILED=1; }
check() {
  local description="$1"
  shift
  if "$@"; then pass "$description"; else fail "$description"; fi
}
said() { grep -qF -- "$1" "$LOG"; }
not_said() { ! said "$1"; }
is() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }

# Gives a scenario its own home folder, with a GitHub account "me" that has access and
# a signed-in BacAlt network account.
new_home() {
  export HOME="$TMP/$1"
  LOG="$HOME/setup.log"
  mkdir -p "$HOME/.bacalt/bin" "$HOME/gh" "$HOME/ts" "$HOME/Library/Preferences" "$HOME/Tailscale.app/Contents/MacOS"
  cp "$TMP/gh" "$HOME/.bacalt/bin/gh"
  sed "s|__DIR__|$HOME/ts|; s|__TMP__/proxy/joined|$TMP/proxy/$1|" "$TMP/tailscale" >"$HOME/tailscale"
  # Signing in uses sudo on Linux, which would wait for a real password.
  printf '#!/bin/sh\nexec "$@"\n' >"$HOME/.bacalt/bin/sudo"
  chmod +x "$HOME/.bacalt/bin/gh" "$HOME/.bacalt/bin/sudo" "$HOME/tailscale"
  export BACALT_TAILSCALE_CLI="$HOME/tailscale" BACALT_TAILSCALE_APP="$HOME/Tailscale.app"
  export BACALT_TAILSCALE_APPSTORE_PREFS="$HOME/Library/Preferences/io.tailscale.ipn.macos.plist"
  echo yes >"$HOME/gh/me"
  echo me >"$HOME/gh/login"
  echo me@bacalt.bio >"$HOME/ts/login"
  : >"$HOME/gh/next"
  : >"$HOME/ts/next"
}

save_key() { mkdir -p "$HOME/.config/fairshare" && printf '%s' "$1" >"$HOME/.config/fairshare/key"; }

# Runs setup the way the README does, with the answers on stdin.
run_setup() {
  cat >"$HOME/answers"
  STATUS=0
  # Bash in the pseudo-terminal expands $0.
  # shellcheck disable=SC2016
  python3 -I "$ROOT/test/answer.py" "$LOG" "$HOME/answers" bash -c 'cat "$0" | bash' "$ROOT/install.sh" || STATUS=$?
}

KEEP_NETWORK="Press Return to keep this account, or type new to use another one: => "
KEEP_GITHUB="$KEEP_NETWORK"

first_run() {
  new_home first
  FAIRSHARE_URL="$FAIRSHARE_URL/when/first"
  : >"$HOME/ts/login"
  : >"$HOME/gh/login"
  printf 'fail\nme@gmail.com\nme@bacalt.bio\n' >"$HOME/ts/next"
  printf 'fail\nme\n' >"$HOME/gh/next"
  run_setup <<EOF
Press Return to try again with a new link => 
Press Return to try again with a new link => 
Press Return to try again, or type later => 
Team key: => sk-team-wrong-0000
Team key: => curl | bash
Team key: => Hi! Your key:\nsk-team-other-0002.\nBye\n
Press Return to keep this key => new
New team key: => sk-team-good
Press Return to keep this key => 
EOF
  check "first run: setup finishes after every mistake" [ "$STATUS" = 0 ]
  check "first run: a personal Google account is refused" said "you signed in as me@gmail.com, which isn't a bacalt.bio account"
  check "first run: a failed GitHub sign-in gets another try" said "The GitHub sign-in didn't finish."
  check "first run: a wrong key is refused" said "didn't accept that team key. It ends in 0000"
  check "first run: something else pasted as a key is refused" said "That doesn't look like a team key"
  check "first run: a key is found in a pasted message" said "It belongs to Other Person and ends in 0002"
  check "first run: someone else's key can be replaced" is "$HOME/.config/fairshare/key" sk-team-good
  check "first run: no key shows on screen" not_said "sk-team-good"
  check "first run: the skills are installed" test -f "$HOME/.claude/skills/alpha/SKILL.md"
  check "first run: it lists the accounts" said "  BacAlt network: me@bacalt.bio"
  check "first run: it says Done" said "Done. Installed skills: alpha"
}

keep_everything() {
  new_home keep
  save_key sk-team-good
  run_setup <<EOF
$KEEP_NETWORK
$KEEP_GITHUB
Press Return to keep this key => 
EOF
  check "rerun: it says the key was kept" said "Kept this team key."
  check "rerun: it names an agent that is missing" said "these didn't install: "
  check "rerun: Return keeps every account" [ "$STATUS" = 0 ]
  check "rerun: it asks about the saved key" said "It belongs to test and ends in good"
  check "rerun: the key stays" is "$HOME/.config/fairshare/key" sk-team-good
  run_setup <<EOF
$KEEP_NETWORK
$KEEP_GITHUB
Press Return to keep this key => maybe
Press Return to keep this key => No
EOF
  check "rerun: an unclear answer gets asked again, and no keeps the key" [ "$STATUS" = 0 ]
  run_setup <<EOF
$KEEP_NETWORK
$KEEP_GITHUB
Press Return to keep this key => YES
New team key: => 
EOF
  check "rerun: Return alone after yes finishes" [ "$STATUS" = 0 ]
  check "rerun: the key still stays" is "$HOME/.config/fairshare/key" sk-team-good
}

change_everything() {
  new_home change
  save_key sk-team-good
  echo yes >"$HOME/gh/other"
  echo other >"$HOME/gh/next"
  echo other@bacalt.bio >"$HOME/ts/next"
  run_setup <<EOF
${KEEP_NETWORK}new
${KEEP_GITHUB}NEW
When your browser shows the right account, press Return => 
Press Return to keep this key => new
New team key: => sk-team-nope-1111
Press Return to keep this key => new
New team key: => sk-team-other-0002
Press Return to keep this key => 
EOF
  check "change: setup finishes" [ "$STATUS" = 0 ]
  check "change: the network account changes" is "$HOME/ts/login" other@bacalt.bio
  check "change: the GitHub account changes" is "$HOME/gh/login" other
  check "change: a wrong new key goes back to the working one" said "didn't accept that team key. It ends in 1111"
  check "change: the key changes" is "$HOME/.config/fairshare/key" sk-team-other-0002
}

invited() {
  new_home invited
  save_key sk-team-good
  echo pending >"$HOME/gh/me"
  touch "$HOME/gh/expiring"
  echo me >"$HOME/gh/next"
  run_setup <<EOF
$KEEP_NETWORK
Press Return to keep this key => 
EOF
  check "invited: setup goes on once the invitation is accepted" [ "$STATUS" = 0 ]
  check "invited: it replaces a sign-in that expires" [ ! -f "$HOME/gh/expiring" ]
  check "invited: it says to accept the invitation" said "https://github.com/orgs/bacaltHQ/invitation and click Join"
}

wrong_github() {
  new_home wronggithub
  save_key sk-team-good
  echo stranger >"$HOME/gh/login"
  echo me >"$HOME/gh/next"
  run_setup <<EOF
$KEEP_NETWORK
Type later and press Return => new
When your browser shows the right account, press Return => 
Press Return to keep this key => 
EOF
  check "wrong GitHub account: setup finishes with another one" [ "$STATUS" = 0 ]
  check "wrong GitHub account: it gives the message for the admin" said "Please invite me to bacaltHQ on GitHub. My username is stranger."
}

later_then_back() {
  new_home later
  echo stranger >"$HOME/gh/login"
  run_setup <<EOF
$KEEP_NETWORK
Type later and press Return => later
Team key: => 
EOF
  check "later: setup says it isn't finished" [ "$STATUS" = 1 ]
  check "later: it lists GitHub" said "Step 2, GitHub: ask a BacAlt admin to invite stranger to bacaltHQ"
  check "later: it lists the team key" said "Step 3, the team key: ask a BacAlt admin"
  check "later: it repeats the command" said "curl -fsSL --connect-timeout 10 https://raw.githubusercontent.com/bacaltHQ/install/main/install.sh | bash"
  check "later: it doesn't say Done" not_said "Done."
  echo yes >"$HOME/gh/stranger"
  run_setup <<EOF
$KEEP_NETWORK
$KEEP_GITHUB
Team key: => sk-team-good
Press Return to keep this key => 
EOF
  check "later: running it again finishes" [ "$STATUS" = 0 ]
  check "later: the skills are installed" test -f "$HOME/.claude/skills/alpha/SKILL.md"
}

staff_team() {
  new_home staffteam
  save_key sk-team-good
  echo active >"$HOME/gh/me"
  run_setup <<EOF
$KEEP_NETWORK
Type later and press Return => later
Press Return to keep this key => 
EOF
  check "not in the staff team: the list says to join it" said "Step 2, GitHub: ask a BacAlt admin to add me to the staff team"
  # T3 Code gets opened while the person waits for access.
  mkdir -p "$HOME/.t3/userdata"
  : >"$HOME/.config/fairshare/key"
  FAIRSHARE_KEY=sk-team-good bash "$HOME/.bacalt/install.sh" update >"$HOME/update.log" 2>&1
  check "not in the staff team: the hourly update still sets up T3 Code" is "$HOME/.config/fairshare/key" sk-team-good
}

expiring_sign_in() {
  new_home expiring
  save_key sk-team-good
  touch "$HOME/gh/expiring"
  printf 'fail\nme\n' >"$HOME/gh/next"
  run_setup <<EOF
$KEEP_NETWORK
Press Return to keep this key => 
EOF
  check "expiring sign-in: setup goes on when the new one fails" [ "$STATUS" = 0 ]
  check "expiring sign-in: it says the old one stays" said "so the old one stays"
  run_setup <<EOF
$KEEP_NETWORK
Press Return to keep this key => 
EOF
  check "expiring sign-in: running it again replaces it" [ ! -f "$HOME/gh/expiring" ]
  check "expiring sign-in: the new one doesn't expire" grep -q -- --no-expiring "$HOME/gh/logins"
}

shared_machine() {
  new_home shared
  save_key sk-team-good
  echo tagged-devices >"$HOME/ts/login"
  run_setup <<EOF
$KEEP_NETWORK
$KEEP_GITHUB
Press Return to keep this key => 
EOF
  check "shared machine: setup finishes" [ "$STATUS" = 0 ]
  check "shared machine: Tailscale's internal name doesn't show" not_said "tagged-devices"
}

old_key() {
  new_home oldkey
  save_key sk-team-revoked-9999
  run_setup <<EOF
$KEEP_NETWORK
$KEEP_GITHUB
Team key: => sk-team-good
Press Return to keep this key => 
EOF
  check "revoked key: setup asks for a new one" [ "$STATUS" = 0 ]
  check "revoked key: the new one replaces it" is "$HOME/.config/fairshare/key" sk-team-good
}

no_network() {
  new_home nonetwork
  save_key sk-team-good
  FAIRSHARE_URL="http://127.0.0.1:1"
  : >"$HOME/ts/login"
  echo fail >"$HOME/ts/next"
  run_setup <<EOF
Press Return to try again with a new link => later
$KEEP_GITHUB
EOF
  check "no network: setup says it isn't finished" [ "$STATUS" = 1 ]
  check "no network: the team key waits" said "so this waits for step 1"
  check "no network: the skills still install" test -f "$HOME/.claude/skills/alpha/SKILL.md"
  check "no network: the saved key stays" is "$HOME/.config/fairshare/key" sk-team-good
}

# An agent or a script runs setup without a terminal, so nothing may wait.
nobody_there() {
  new_home nobody
  echo stranger >"$HOME/gh/login"
  STATUS=0
  bash "$ROOT/install.sh" >"$LOG" 2>&1 </dev/null || STATUS=$?
  check "no terminal: setup ends without asking" [ "$STATUS" = 1 ]
  check "no terminal: it says what to ask for" said "Please invite me to bacaltHQ on GitHub. My username is stranger."
}

SCENARIOS="first_run keep_everything change_everything invited wrong_github later_then_back staff_team expiring_sign_in shared_machine old_key no_network nobody_there"
for scenario in $SCENARIOS; do
  (
    trap - EXIT
    "$scenario"
    [ "$FAILED" = 0 ] || sed 's/^/      | /' "$LOG"
    exit "$FAILED"
  ) >"$TMP/$scenario.out" 2>&1 &
  echo "$!" >"$TMP/$scenario.pid"
done
for scenario in $SCENARIOS; do
  wait "$(cat "$TMP/$scenario.pid")" || FAILED=1
  cat "$TMP/$scenario.out"
done

echo ""
if [ "$FAILED" = 0 ]; then
  echo "All tests passed."
else
  echo "Some tests failed."
  exit 1
fi
