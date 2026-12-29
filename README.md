# herdr-claude-resume

A Claude Code plugin that makes herdr-core bring a pane's Claude conversation
back after a reboot, a crash, or a core restart.

herdr-core keeps terminals, but without a resume report it can only reopen the
terminal as a plain shell in the last folder. Claude Code's conversation is
still on disk; what is missing is the mapping from the pane to the session id.
This plugin ships a `SessionStart` / `UserPromptSubmit` hook that sends the
signed OSC 7577 report `claude --resume <id>` to the core, so the next start
runs the same conversation in the same pane.

**Upstream status:** herdr-core tracks the native Claude integration in
[herdr-core#510](https://github.com/herdrdev/herdr-core/issues/510). Once that
lands and Claude Code reports its own OSC 7577 resume command, uninstall this
plugin:

```sh
claude plugin uninstall herdr-session-resume
```

## Install

Add this repository as a marketplace, then install the plugin:

```sh
claude plugin marketplace add /path/to/herdr-claude-resume
claude plugin install herdr-session-resume@jqtmviyu
```

From another computer, push this repository to a Git host you trust (GitHub,
Gitea, or another), then use its URL instead of the local path:

```sh
claude plugin marketplace add https://github.com/jqtmviyu/herdr-claude-resume
claude plugin install herdr-session-resume@jqtmviyu
```

Install it in every Claude Code environment that should resume: WSL's
`~/.claude`, native Windows `~/.claude`, and macOS `~/.claude` are separate.
Restart Claude sessions that are already running so the hook registers.

## Requirements

- herdr-core 0.1.23 or newer (it implements OSC 7577).
- The terminal must be created after that core version: older terminals have no
  `OSC7577_TOKEN` and cannot report.
- Claude Code with plugin support.

## Per-OS behavior

- **Linux / WSL:** reads the exact argv from `/proc` and writes to
  `/dev/pts/N`. Launch flags such as `--permission-mode` and `--model` survive.
- **macOS:** reads the exact argv with the system `perl` via `sysctl`
  (`KERN_PROCARGS2`) and uses `shasum`. Launch flags such as `--settings` and
  `--model` survive, including paths containing spaces.
- **Windows:** Claude Code runs the hook under Git Bash; the hook runs a small
  precompiled helper (`herdr-claude-resume.exe`), which finds `claude.exe` up
  the process tree, attaches to its console and writes there. Launch flags
  survive through `CommandLineToArgvW`.

## Verify

Start a new Claude session in a herdr-core terminal, then check the record
instead of rebooting:

```sh
hc get <terminal> --json | jq .labels
```

The terminal should carry `claude.session=<id>`. The core's
`terminals.json` should also show `resume.words.<claude_pid>.record.argv`
containing `claude --resume <id>`.

## What comes back

Only a Claude that was running when the terminal was lost. Exiting Claude,
closing the pane, and `hc kill` stay final. A brand-new session with no first
prompt is reported as plain `claude`; after the first prompt the record updates
to `--resume <id>`.

## Limitations

- OSC 7577 cannot carry environment variables. Settings in
  `~/.claude/settings.json` still apply; exported shell variables do not.
- A core that stops and starts within a few seconds while an agent is still
  exiting can lose that agent ([herdr-core#550](https://github.com/herdrdev/herdr-core/issues/550)).
- The hook is a no-op outside herdr-core terminals (no `OSC7577_TOKEN`).

## Repository layout

```
.claude-plugin/marketplace.json
plugins/herdr-session-resume/
  .claude-plugin/plugin.json
  .claude-plugin/icon.png
  hooks/hooks.json
  scripts/herdr-claude-resume.sh
  scripts/herdr-claude-resume.cs
  scripts/herdr-claude-resume.exe
tests/run.sh
tests/e2e.sh
```

## Development

The unit tests run on Linux/macOS and need no Claude session or herdr-core:

```sh
sh tests/run.sh
```

They use a fake `claude` process, a fake `hc`, and a test device file.

The Windows helper is a C# console app built with the .NET Framework compiler
that ships with Windows 10/11 (from PowerShell):

```powershell
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /optimize+ /platform:anycpu `
  /out:plugins\herdr-session-resume\scripts\herdr-claude-resume.exe `
  plugins\herdr-session-resume\scripts\herdr-claude-resume.cs
```

The end-to-end test starts a real herdr-core in its own `HC_SESSION`,
`HC_SOCKET`, and `XDG_STATE_HOME`, so the default session is untouched. It
needs herdr-core 0.1.23+ and `jq`:

```sh
sh tests/e2e.sh
```

It checks that the core stores the report and that a stop/start runs the
reported `claude --resume <id>`.

## Uninstall

```sh
claude plugin uninstall herdr-session-resume
```

## License

MIT. See [LICENSE](LICENSE).
