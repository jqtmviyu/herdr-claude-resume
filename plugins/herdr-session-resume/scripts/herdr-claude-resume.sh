#!/bin/sh
# SessionStart/UserPromptSubmit hook: tell herdr-core how to resume this Claude
# conversation when its terminal is lost to a reboot or a core crash (OSC 7577).
#
# It acts only inside a herdr-core terminal (OSC7577_TOKEN). The report goes to
# Claude's own tty: hooks have no controlling terminal, so writing /dev/tty
# fails with ENXIO.
set -u

[ -n "${OSC7577_TOKEN:-}" ] || exit 0

# Claude Code runs hooks under Git Bash on Windows. The precompiled helper reads
# the hook JSON on stdin and writes the report to claude.exe's console.
case $(uname -s 2>/dev/null) in
  MINGW* | MSYS* | CYGWIN*)
    exe=$(dirname "$0")/herdr-claude-resume.exe
    [ -f "$exe" ] || exit 0
    "$exe" >/dev/null 2>&1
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
# args with spaces, so read them via KERN_PROCARGS2 with the system perl instead;
# that returns the NUL-separated argv vector and keeps spaces inside one arg.
args_file=
cleanup_args=
if [ -n "${HERDR_CLAUDE_RESUME_CMDLINE_FILE:-}" ]; then
  args_file=$HERDR_CLAUDE_RESUME_CMDLINE_FILE
elif [ -r "/proc/$owner/cmdline" ]; then
  args_file=$(mktemp "${TMPDIR:-/tmp}/herdr-claude-resume.XXXXXX") || exit 0
  cleanup_args=$args_file
  tr '\0' '\n' <"/proc/$owner/cmdline" >"$args_file" 2>/dev/null || :
fi

if [ -z "$args_file" ] && [ "$(uname -s 2>/dev/null)" = Darwin ]; then
  perl_bin=/usr/bin/perl
  [ -x "$perl_bin" ] || perl_bin=$(command -v perl 2>/dev/null || true)
  if [ -n "$perl_bin" ]; then
    tmp_args=$(mktemp "${TMPDIR:-/tmp}/herdr-claude-resume.XXXXXX") || exit 0
    if "$perl_bin" - "$owner" >"$tmp_args" 2>/dev/null <<'EOF'
use strict;
use warnings;
# SYS_sysctl is 202 on both x86_64 and arm64 macOS; KERN_PROCARGS2 is (1, 49).
my $mib = pack("iii", 1, 49, $ARGV[0]);
my $lenbuf = pack("Q", 0);
syscall(202, $mib, 3, 0, $lenbuf, 0, 0) == 0 or exit 1;
my $len = unpack("Q", $lenbuf);
$len > 4 && $len < 4194304 or exit 1;
my $buf = "\0" x $len;
syscall(202, $mib, 3, $buf, $lenbuf, 0, 0) == 0 or exit 1;
$len = unpack("Q", $lenbuf);
my $nargc = unpack("i", substr($buf, 0, 4));
$nargc >= 1 && $nargc < 65536 or exit 1;
# After argc comes exec_path NUL, NUL padding, then argc NUL-terminated args.
my $tail = substr($buf, 4, $len - 4);
my $nul = index($tail, "\0");
$nul >= 0 or exit 1;
my $rest = substr($tail, $nul + 1);
$rest =~ s/^\0+//;
my @parts = split(/\0/, $rest, -1);
@parts >= $nargc or exit 1;
my @argv = @parts[0 .. $nargc - 1];
# Newline-separated output cannot round-trip an arg that itself has a newline.
for my $arg (@argv) { index($arg, "\n") < 0 or exit 1; }
print "$_\n" for @argv;
EOF
    then
      args_file=$tmp_args
      cleanup_args=$tmp_args
    else
      rm -f "$tmp_args"
    fi
  fi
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
