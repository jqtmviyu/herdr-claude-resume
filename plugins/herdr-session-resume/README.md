# herdr-session-resume

Bring Claude Code sessions in herdr-core terminals back after a reboot, a
crash, or a core restart.

herdr-core keeps terminals, but a lost terminal normally comes back as a plain
shell in its last folder: it never re-runs the original command, because that
would start a new conversation. This plugin installs a Claude Code
`SessionStart` / `UserPromptSubmit` hook that sends the signed OSC 7577 report
`claude --resume <id>` to the core. On the next start the core runs that command
in the same pane, in the same conversation.

**Upstream status:** [herdr-core#510](https://github.com/herdrdev/herdr-core/issues/510)
tracks the native Claude integration. Once the core reports the resume command
itself, this plugin can be uninstalled.

## Install

```sh
claude plugin marketplace add https://github.com/jqtmviyu/herdr-claude-resume
claude plugin install herdr-session-resume@jqtmviyu
```

Install it in each Claude Code environment: WSL, native Windows, and macOS have
separate `~/.claude` folders. Restart Claude sessions that are already open.

## Requirements

- herdr-core 0.1.23+ (OSC 7577 support).
- A terminal created after that core version; older terminals have no
  `OSC7577_TOKEN`.
- Claude Code with plugin support.

## How it works

A `SessionStart` / `UserPromptSubmit` hook:

1. Stops outside a herdr-core terminal (no `OSC7577_TOKEN`).
2. Skips subagents, which share the parent's terminal.
3. Finds the long-lived `claude` process and its tty. Hooks have no controlling
   terminal, so `/dev/tty` fails; the report goes to Claude's own tty instead.
4. Writes one signed OSC 7577 report to that tty:
   `ESC ] 7577 ; pid=…:time=…:argv=<base64 argv>:cwd=<base64 cwd>:mac=… ESC \`.
5. Labels the terminal `claude.session=<id>` for `hc get`.

The core drops the record about two seconds after the named process exits, so
quitting Claude stays final. A new session with no first prompt is reported as
plain `claude`; the first prompt updates it to `--resume <id>`.

## Launch flags

- Linux/WSL: the exact argv is read from `/proc`, so `--permission-mode`,
  `--model`, `--settings`, and similar flags survive.
- Windows: the helper reads the command line from `claude.exe` and splits it
  with `CommandLineToArgvW`, so the same flags survive.
- macOS: the hook reads the exact argv through `sysctl(KERN_PROCARGS2)` using
  the built-in `/usr/bin/perl` (no extra dependencies), so the same flags
  survive there too.

Only a small whitelist of launch flags is kept; prompts, old session ids, and
`-r` / `--resume` / `--continue` are dropped before `--resume <id>` is added.

## Verify

Start Claude in a herdr-core terminal, then check the record instead of
rebooting:

```sh
hc get <terminal> --json | jq .labels
```

It should show `claude.session=<id>`. The core's `terminals.json` should show
`resume.words.<claude_pid>.record.argv` with `claude --resume <id>`.

## Limitations

- OSC 7577 cannot carry environment variables. `settings.json` applies; shell
  exports do not.
- A core restart within seconds while the agent is still exiting can lose the
  agent ([herdr-core#550](https://github.com/herdrdev/herdr-core/issues/550)).
- Exiting Claude, closing a pane, and `hc kill` are final.
- Windows requires Git Bash for Claude Code hooks and the .NET Framework 4
  runtime, which ships with Windows 10/11; the helper writes through
  `AttachConsole` / `CONOUT$`.

## Debug

The hook honors three variables for tests and local debugging; they are not
needed in normal use:

- `HERDR_CLAUDE_RESUME_DEVICE`: write the report to this file instead of the tty.
- `HERDR_CLAUDE_RESUME_OWNER`: use this pid instead of finding `claude`.
- `HERDR_CLAUDE_RESUME_CMDLINE_FILE`: read a newline-separated argv from this
  file instead of `/proc` or `sysctl(KERN_PROCARGS2)`.

## Uninstall

```sh
claude plugin uninstall herdr-session-resume
```

## License

MIT.
