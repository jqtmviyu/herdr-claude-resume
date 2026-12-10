#!/bin/sh
# SessionStart/UserPromptSubmit hook: tell herdr-core how to resume this Claude
# conversation when its terminal is lost to a reboot or a core crash (OSC 7577).
#
# It acts only inside a herdr-core terminal (OSC7577_TOKEN). The report goes to
# Claude's own tty: hooks have no controlling terminal, so writing /dev/tty
# fails with ENXIO.
set -u

[ -n "${OSC7577_TOKEN:-}" ] || exit 0

# Claude Code runs hooks under Git Bash on Windows. ps cannot see claude.exe's
# console there, so PowerShell attaches to that console and writes the report.
case $(uname -s 2>/dev/null) in
  MINGW* | MSYS* | CYGWIN*)
    command -v powershell.exe >/dev/null 2>&1 || exit 0
    ps1=$(cygpath -w "$(dirname "$0")/herdr-claude-resume.ps1" 2>/dev/null) || exit 0
    powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$ps1" >/dev/null 2>&1
    exit 0
    ;;
esac

input=$(cat) || exit 0
# Hooks send compact JSON today; drop line breaks so a pretty-printed one still
# matches the flat sed reads below.
input=$(printf '%s' "$input" | tr -d '\n')

# A subagent shares its parent's terminal; it must not replace the parent's
# session id with its own.
case $input in *'"agent_id"'*) exit 0 ;; esac

json_str() {
  printf '%s' "$input" | sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"\\\\]*\)\".*/\1/p"
}

sid=$(json_str session_id)
case $sid in '' | *[!0-9A-Fa-f-]*) exit 0 ;; esac

event=$(json_str hook_event_name)
cwd=$(json_str cwd)
case $cwd in /*) ;; *) cwd=$(pwd -P) ;; esac
transcript=$(json_str transcript_path)

# The record names the long-lived claude process. herdr-core drops it about two
# seconds after that pid exits, so the hook's own pid would be worthless.
find_owner() {
  if [ -n "${HERDR_CLAUDE_RESUME_OWNER:-}" ]; then
    printf '%s' "$HERDR_CLAUDE_RESUME_OWNER"
    return 0
  fi
  pid=$PPID
  i=0
  while [ "$i" -lt 16 ] && [ "${pid:-0}" -gt 1 ]; do
    name=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
    name=${name##*/}
    case $name in
      claude | claude.exe) printf '%s' "$pid"; return 0 ;;
    esac
    # npm/bun installs run Claude as node/bun; the nearest one above the hook is
    # the agent, not the shell that started it.
    case $name in
      node | bun | node.exe | bun.exe)
        args=$(ps -o args= -p "$pid" 2>/dev/null) || args=
        case $args in *claude*) printf '%s' "$pid"; return 0 ;; esac
        ;;
    esac
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    i=$((i + 1))
  done
  return 1
}

owner=$(find_owner) || exit 0

if [ -n "${HERDR_CLAUDE_RESUME_DEVICE:-}" ]; then
  dev=$HERDR_CLAUDE_RESUME_DEVICE
else
  tty=$(ps -o tty= -p "$owner" 2>/dev/null | tr -d ' ')
  case $tty in '' | '?' | '??' | -) exit 0 ;; esac
  dev=/dev/$tty
  [ -w "$dev" ] || exit 0
fi

bin=$(command -v claude 2>/dev/null) || bin=
case $bin in /*) ;; *) bin=${bin:-claude} ;; esac

b64() { printf '%s' "$1" | base64 | tr -d '\r\n'; }
sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1
  else
    return 1
  fi
}

# Only these launch flags survive a resume. Everything else, including a prompt,
# an old session id, and -r/--resume/--continue, is dropped.
spec=' --dangerously-skip-permissions:0 --allow-dangerously-skip-permissions:0 --permission-mode:1 --model:1 --effort:1 --fallback-model:1 --agent:1 --add-dir:1 --chrome:0 --no-chrome:0 --ide:0 --settings:1 --mcp-config:1 --strict-mcp-config:0 --verbose:0 '

argv_b64=
add_arg() {
  encoded=$(b64 "$1") || exit 0
  argv_b64=${argv_b64:+$argv_b64,}$encoded
}

add_arg "$bin"

# Linux/WSL exposes the exact argv in /proc. macOS has no /proc and ps joins the
# args, so flags are not kept there; settings.json still applies on resume.
args_file=
cleanup_args=
if [ -n "${HERDR_CLAUDE_RESUME_CMDLINE_FILE:-}" ]; then
  args_file=$HERDR_CLAUDE_RESUME_CMDLINE_FILE
elif [ -r "/proc/$owner/cmdline" ]; then
  args_file=$(mktemp "${TMPDIR:-/tmp}/herdr-claude-resume.XXXXXX") || exit 0
  cleanup_args=$args_file
  tr '\0' '\n' <"/proc/$owner/cmdline" >"$args_file" 2>/dev/null || :
fi

if [ -n "$args_file" ]; then
  first=1
  while IFS= read -r arg; do
    if [ "$first" = 1 ]; then
      first=0
      continue
    fi
    case $arg in
      --*=*)
        name=${arg%%=*}
        case $spec in *" $name:1 "*) add_arg "$arg" ;; esac
        ;;
      *)
        case $spec in
          *" $arg:0 "*) add_arg "$arg" ;;
          *" $arg:1 "*)
            if IFS= read -r value; then
              add_arg "$arg"
              add_arg "$value"
            fi
            ;;
        esac
        ;;
    esac
  done <"$args_file"
fi
[ -z "$cleanup_args" ] || rm -f "$cleanup_args"

# A brand-new session has no transcript until its first prompt, and
# claude --resume cannot open it. Report plain claude now; the next prompt
# updates the record to --resume <id>.
resume=1
if [ "$event" = SessionStart ]; then
  if [ -z "$transcript" ] || [ ! -s "$transcript" ]; then
    resume=0
  fi
fi
if [ "$resume" = 1 ]; then
  add_arg --resume
  add_arg "$sid"
fi

cwd_b64=$(b64 "$cwd") || exit 0
body="pid=$owner:time=$(date +%s):argv=$argv_b64:cwd=$cwd_b64"
mac=$(sha256_hex "$body:$OSC7577_TOKEN") || exit 0

printf '\033]7577;%s:mac=%s\033\\' "$body" "$mac" >>"$dev" 2>/dev/null || exit 0

if [ -n "${HC_TERMINAL_ID:-}" ] && command -v hc >/dev/null 2>&1; then
  hc label "$HC_TERMINAL_ID" "claude.session=$sid" >/dev/null 2>&1 || :
fi

exit 0
