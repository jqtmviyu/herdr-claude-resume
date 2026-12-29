#!/bin/sh
# End-to-end test against a real, isolated herdr-core: the hook writes a report,
# the core stores it, and a stop/start runs the reported resume command.
#
# Requires herdr-core 0.1.23+ on PATH and jq. It never touches the default
# session: it uses its own HC_SESSION, HC_SOCKET, and XDG_STATE_HOME.
set -eu

HC=${HC:-hc}
command -v "$HC" >/dev/null 2>&1 || { printf 'SKIP: hc not found\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf 'SKIP: jq not found\n'; exit 0; }

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
HOOK="$ROOT/plugins/herdr-session-resume/scripts/herdr-claude-resume.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/herdr-e2e.XXXXXX")
SESSION="resume-e2e-$$"

export XDG_STATE_HOME="$TMP/state"
export XDG_CONFIG_HOME="$TMP/config"
export HC_SESSION="$SESSION"
export HC_SOCKET="$TMP/hc.sock"
export PATH="$TMP/bin:$PATH"

cleanup() {
  "$HC" server stop >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mkdir -p "$TMP/bin" "$TMP/state" "$TMP/config" "$TMP/work"
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
exec -a claude /bin/sh "$@"
EOF
chmod +x "$TMP/bin/claude"
printf 'x\n' >"$TMP/transcript"
SID=0d6f3c4e-8a1b-4c2d-9e3f-5a6b7c8d9e0f
printf '{"session_id":"%s","hook_event_name":"SessionStart","cwd":"%s","transcript_path":"%s"}' \
  "$SID" "$TMP/work" "$TMP/transcript" >"$TMP/hook.json"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok: %s\n' "$*"; }

"$HC" server start >/dev/null
pass "isolated core started"

# The fake claude runs the hook, then stays alive: the core drops the record
# about two seconds after its owner exits, and we need it for the stop.
"$HC" run --bg --keep --name e2e -- "$TMP/bin/claude" -c \
  "'$HOOK' < '$TMP/hook.json'; echo HC_READY; sleep 30" sh >/dev/null
"$HC" wait e2e --output HC_READY --timeout 15 >/dev/null
pass "hook reported HC_READY"

STATE="$TMP/state/herdr-core/$SESSION/terminals.json"
jq -e --arg bin "$TMP/bin/claude" --arg sid "$SID" \
  '[.terminals[] | .resume.words[]?.record.argv] | any(. == [$bin, "--resume", $sid])' \
  "$STATE" >/dev/null || fail "core did not store the resume record"
pass "core stored claude --resume <id>"

"$HC" server stop >/dev/null
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
# Keep printing so a wait started after recovery still sees the argv.
while :; do echo "RESUMED:$*"; sleep 1; done
EOF
chmod +x "$TMP/bin/claude"
"$HC" server start >/dev/null

# The core recovers a stopped kept terminal after a grace delay. Wait for the
# replacement pid, then for its first output.
i=0
pid=
while [ "$i" -lt 150 ]; do
  pid=$("$HC" get e2e --json 2>/dev/null | jq -r '.pid // empty')
  [ -n "$pid" ] && break
  i=$((i + 1))
  sleep 0.1
done
[ -n "$pid" ] || fail "the terminal did not come back"
"$HC" wait e2e --output RESUMED --timeout 15 >/dev/null
"$HC" read e2e --lines 30 2>/dev/null | grep -F -e "--resume $SID" >/dev/null \
  || fail "recovery did not run the reported command"
pass "stop/start ran claude --resume <id>"

printf 'all e2e tests passed\n'
