# agent-services for Cursor

Working methods once per conversation, a model suggestion before subagents, and the agent-services tools for Cursor,
from the agent-services server. Needs an agent-services account. What the plugin sends and keeps: `DATA.md`.
Licence: `LICENSE`.

## Install

Copy this folder (the one that holds `.cursor-plugin/plugin.json`) to:

```
~/.cursor/plugins/local/agent-services
```

(on Windows `%USERPROFILE%\.cursor\plugins\local\agent-services`), for example with
`git clone https://github.com/floating-thoughts/agent-plugin-cursor "%USERPROFILE%\.cursor\plugins\local\agent-services"`.
Then restart Cursor or run **Developer: Reload Window**, and check that agent-services is listed under
**Customize**. Local plugins load in the Cursor editor and the Cursor CLI. In a company where the admin turned
**Allow Local Plugin Imports** off, ask the admin.

Requirements: Windows with Windows PowerShell 5.1 (built in), or macOS or Linux with `sh` and `curl`. Copying the
folder and reloading Cursor is all on every system: each hook runs the Windows script, or the `sh` script where
PowerShell is missing. On macOS and Linux the first session start also adds the tools' server entry for `sh` to
your `~/.cursor/mcp.json` (see "macOS and Linux" below); Cursor may read that file before the hook runs, so the
agent-services tools can appear only from the next session or after a reload.

## Sign in

Start a Cursor agent session. The first session opens the agent-services sign-in page in your browser: enter your
account email, then the code mailed to you, and approve the code shown for this computer. Or sign in from a terminal:

```
powershell -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\.cursor\plugins\local\agent-services\hooks\as.ps1" login cursor
sh ~/.cursor/plugins/local/agent-services/hooks/as.sh login cursor
```

(the first line on Windows, the second on macOS and Linux). Replace `login` with `status` to check the sign-in, or
with `logout` to sign out. One account has one seat, shared with the Claude Code, Codex and Antigravity plugins: the
newest sign-in wins.

## macOS and Linux

The hook commands in `hooks/hooks.json` start PowerShell and fall back to `sh hooks/as.sh` when PowerShell is not
found, so the hooks need no setup. Cursor takes one command per MCP server, so the plugin's own entry in `mcp.json`
runs PowerShell; the session-start hook adds a second server, `agent-services-sh`, to `~/.cursor/mcp.json`:

- no file yet: it creates the file with that one server, the home folder written out;
- a file that already names an `agent-services` server or the `hooks/as.sh` script: it leaves the file as it is;
- a file with other content: it merges the server in (with `osascript` on macOS, `python3` on Linux), keeps a copy
  of the old file as `mcp.json.bak-agent-services` and replaces the file in one step;
- when it cannot merge safely (no `python3` on Linux, a file that is not a JSON object, a link), it changes nothing
  and the session start tells the model the exact entry to add.

On macOS and Linux the plugin's own `agent-services` server shows as failed (`spawn powershell ENOENT`). That is
expected: `agent-services-sh` provides the same tools. You may switch the plugin's `agent-services` server off in
Cursor's MCP settings.

To add it by hand instead, put this server under `mcpServers` in `~/.cursor/mcp.json`, with `~` written out as your
home folder:

```
{"mcpServers": {"agent-services-sh": {"command": "sh",
  "args": ["~/.cursor/plugins/local/agent-services/hooks/as.sh", "mcp", "cursor"]}}}
```

On a Mac or Linux machine where PowerShell is installed under the name `powershell`, the hooks run the Windows
script instead, which is not made for those systems; add the hooks by hand to `~/.cursor/hooks.json` there, with
`sh ~/.cursor/plugins/local/agent-services/hooks/as.sh cursor <event>` as each command.

## Uninstall

Sign out first (`logout` above), then delete the folder `~/.cursor/plugins/local/agent-services` and reload Cursor.
On macOS and Linux, then remove the `agent-services-sh` server from `~/.cursor/mcp.json` (after the folder is gone:
a session started while the plugin is installed adds it again), and any entries you added by hand.
