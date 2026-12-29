#!/bin/sh
# Positive tests for the report the hook writes. Run: sh tests/run.sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
HOOK="$ROOT/plugins/herdr-session-resume/scripts/herdr-claude-resume.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/herdr-resume-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

SID=0d6f3c4e-8a1b-4c2d-9e3f-5a6b7c8d9e0f
TOKEN=test-token
export OSC7577_TOKEN=$TOKEN
export HERDR_CLAUDE_RESUME_DEVICE="$TMP/device"

BIN="$TMP/bin"
mkdir -p "$BIN"
# A process named claude for the hook to find above it. exec -a sets comm to
# claude on macOS too, where a copied /bin/sh is killed on exec.
cat >"$BIN/claude" <<'EOF'
#!/bin/sh
exec -a claude /bin/sh "$@"
EOF
chmod +x "$BIN/claude"
cat >"$BIN/hc" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$HC_LOG"
EOF
chmod +x "$BIN/hc"
: >"$TMP/hc.log"
export HC_LOG="$TMP/hc.log"
export PATH="$BIN:$PATH"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

under_claude() {
  printf '%s' "$1" | "$BIN/claude" -c 'echo $$ >"$1"; "$2"; :' sh "$TMP/owner.pid" "$HOOK"
}

reset() {
  rm -f "$HERDR_CLAUDE_RESUME_DEVICE"
  : >"$TMP/hc.log"
}

body() { sed -e 's/^.*]7577;//' -e 's/:mac=.*$//' "$HERDR_CLAUDE_RESUME_DEVICE"; }
field() { body | tr ':' '\n' | sed -n "s/^$1=//p"; }
mac() { sed 's/^.*:mac=//' "$HERDR_CLAUDE_RESUME_DEVICE" | tr -cd '0-9a-f'; }
decode() { printf '%s' "$1" | base64 -d 2>/dev/null || printf '%s' "$1" | base64 -D 2>/dev/null; }
argv() {
  field argv | tr ',' '\n' | while IFS= read -r item; do decode "$item"; printf '\n'; done
}
sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -d' ' -f1
  else
    printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1
  fi
}

make_json() { # sid event cwd transcript
  printf '{"session_id":"%s","hook_event_name":"%s","cwd":"%s","transcript_path":"%s"}' \
    "$1" "$2" "$3" "$4"
}

printf 'x\n' >"$TMP/transcript"
printf 'claude\n--permission-mode\nbypassPermissions\n-r\n--resume\nold-id\n--model=opus\nprompt text\n' >"$TMP/cmdline"

# 1. A full report: kept flags, --resume, cwd, pid, mac, and a label.
reset
json=$(make_json "$SID" SessionStart /work/project "$TMP/transcript")
export HC_TERMINAL_ID=t7
out=$(HERDR_CLAUDE_RESUME_CMDLINE_FILE="$TMP/cmdline" under_claude "$json")
[ -z "$out" ] || fail "hook wrote to stdout: $out"
[ -f "$HERDR_CLAUDE_RESUME_DEVICE" ] || fail "no report written"
[ "$(field pid)" = "$(cat "$TMP/owner.pid")" ] || fail "pid is not the claude process"
[ "$(decode "$(field cwd)")" = /work/project ] || fail "cwd is wrong"
[ "$(mac)" = "$(sha "$(body):$TOKEN")" ] || fail "mac is wrong"
want=$(printf '%s\n--permission-mode\nbypassPermissions\n--model=opus\n--resume\n%s' "$BIN/claude" "$SID")
[ "$(argv)" = "$want" ] || fail "argv is wrong: $(argv | tr '\n' ' ')"
[ "$(tail -c 2 "$HERDR_CLAUDE_RESUME_DEVICE" | od -An -tx1 | tr -d ' \n')" = 1b5c ] || fail "missing ST"
grep -q "label t7 claude.session=$SID" "$TMP/hc.log" || fail "missing label"
pass "full report with kept flags"

# 2. A new session with no transcript must not ask for --resume.
reset
json=$(make_json "$SID" SessionStart /work/project "$TMP/missing")
HERDR_CLAUDE_RESUME_CMDLINE_FILE="$TMP/cmdline" under_claude "$json"
got=$(argv)
if printf '%s\n' "$got" | grep -qx -e '--resume'; then fail "--resume reported for an empty transcript"; fi
pass "new session reports plain claude"

# 3. UserPromptSubmit updates the record once the session has a prompt.
reset
json=$(make_json "$SID" UserPromptSubmit /work/project "$TMP/missing")
HERDR_CLAUDE_RESUME_CMDLINE_FILE="$TMP/cmdline" under_claude "$json"
got=$(argv)
printf '%s\n' "$got" | grep -qx -e '--resume' || fail "UserPromptSubmit did not report --resume"
pass "prompt reports --resume"

# 4. Outside herdr-core there is no token and nothing happens.
reset
unset OSC7577_TOKEN
HERDR_CLAUDE_RESUME_CMDLINE_FILE="$TMP/cmdline" under_claude "$json"
[ ! -e "$HERDR_CLAUDE_RESUME_DEVICE" ] || fail "report written without a token"
export OSC7577_TOKEN=$TOKEN
pass "no token, no report"

# 5. A subagent shares the terminal and must not steal the parent's record.
reset
json=$(printf '{"session_id":"%s","agent_id":"a1","hook_event_name":"SessionStart","cwd":"/work","transcript_path":"%s"}' "$SID" "$TMP/transcript")
HERDR_CLAUDE_RESUME_CMDLINE_FILE="$TMP/cmdline" under_claude "$json"
[ ! -e "$HERDR_CLAUDE_RESUME_DEVICE" ] || fail "subagent wrote a report"
pass "subagent is ignored"

# 6. A bad session id is not put into argv.
reset
json=$(printf '{"session_id":"x$(id)","hook_event_name":"SessionStart","cwd":"/work","transcript_path":"%s"}' "$TMP/transcript")
HERDR_CLAUDE_RESUME_CMDLINE_FILE="$TMP/cmdline" under_claude "$json"
[ ! -e "$HERDR_CLAUDE_RESUME_DEVICE" ] || fail "bad session id wrote a report"
pass "bad session id is ignored"

# 7. An owner whose argv cannot be read still reports --resume without flags.
reset
json=$(make_json "$SID" SessionStart /work/project "$TMP/transcript")
unset HERDR_CLAUDE_RESUME_CMDLINE_FILE
export HERDR_CLAUDE_RESUME_OWNER=999999
under_claude "$json"
unset HERDR_CLAUDE_RESUME_OWNER
want=$(printf '%s\n--resume\n%s' "$BIN/claude" "$SID")
[ "$(argv)" = "$want" ] || fail "no-flag argv is wrong: $(argv | tr '\n' ' ')"
pass "unreadable argv still reports --resume"

# 8. Read argv from the live process (no CMDLINE_FILE): /proc on Linux,
#    KERN_PROCARGS2 via perl on macOS. Spaces inside a value must survive.
if [ "$(uname -s)" = Darwin ] || [ -r /proc/self/cmdline ]; then
  reset
  mkdir -p "$TMP/dir with space"
  cat >"$TMP/live-owner.pl" <<'EOF'
#!/usr/bin/perl
open(my $fh, '>', "$ARGV[0].pid") or die $!;
print $fh "$$\n";
close $fh;
shift @ARGV;
exec { '/usr/bin/perl' } 'claude', '-e', 'select undef, undef, undef, 30', '--', @ARGV;
EOF
  /usr/bin/perl "$TMP/live-owner.pl" "$TMP/live" --settings "$TMP/dir with space/settings.wb3.json" \
    --model=opus --add-dir "$TMP/extra dir" -r old-id >/dev/null 2>&1 &
  live_pid=$!
  trap 'kill "${live_pid:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$TMP/live.pid" ]; do sleep 0.1; i=$((i + 1)); done
  live_pid=$(cat "$TMP/live.pid" 2>/dev/null || true)
  [ -n "$live_pid" ] || fail "live process did not start"
  export HERDR_CLAUDE_RESUME_OWNER=$live_pid
  under_claude "$json"
  unset HERDR_CLAUDE_RESUME_OWNER
  kill "$live_pid" 2>/dev/null || true
  wait "$live_pid" 2>/dev/null || true
  want=$(printf '%s\n--settings\n%s\n--model=opus\n--add-dir\n%s\n--resume\n%s' \
    "$BIN/claude" "$TMP/dir with space/settings.wb3.json" "$TMP/extra dir" "$SID")
  [ "$(argv)" = "$want" ] || fail "live argv is wrong: $(argv | tr '\n' ' ')"
  pass "live process argv keeps --settings path with spaces"
fi

printf 'all tests passed\n'
