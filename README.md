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

Requirements: Windows with Windows PowerShell 5.1 (built in), or macOS or Linux with `sh` and `curl`. To merge
entries into an existing `~/.cursor/mcp.json` or `~/.cursor/hooks.json`, macOS uses `osascript` (built in) and Linux
uses `python3`; without `python3` the file is left as it is. Copying the folder and reloading Cursor is all on every
system: each hook runs the Windows script, or the `sh` script where
PowerShell is missing. On macOS and Linux the first session start also adds the tools' server entry for `sh` to
your `~/.cursor/mcp.json`, and that server adds the hooks to your `~/.cursor/hooks.json` (see "macOS and Linux"
below); Cursor may read `mcp.json` before the hook runs, so the agent-services tools can appear only from the next
session or after a reload.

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

Cursor does not always run a plugin's hooks on macOS and Linux (for example in a window with no folder open), while
the `agent-services-sh` server starts in every window. So when that server starts, and at a session start, the
plugin also adds its two hooks to your user hooks file `~/.cursor/hooks.json`, which Cursor reloads by itself:
`sessionStart` and `preToolUse` (matcher `^Task$`, timeout 5), each running
`sh '<home>/.cursor/plugins/local/agent-services/hooks/as.sh' cursor <event> user`. It does this only when the
plugin is installed at `~/.cursor/plugins/local/agent-services`, with the same rules as for `mcp.json` (create a
missing file; leave a file that already names `agent-services/hooks/as.sh`; merge into other hooks, keeping them
and a copy as `hooks.json.bak-agent-services`; change nothing when it cannot merge safely). Where both the plugin's
hooks and these run, the plugin's copy steps aside, so each hook fires once. To add them by hand instead:

```
{"version": 1, "hooks": {
  "sessionStart": [{"command": "sh '~/.cursor/plugins/local/agent-services/hooks/as.sh' cursor sessionStart user", "timeout": 5}],
  "preToolUse": [{"command": "sh '~/.cursor/plugins/local/agent-services/hooks/as.sh' cursor preToolUse user", "matcher": "^Task$", "timeout": 5}]}}
```

with `~` written out as your home folder. On a Mac or Linux machine where PowerShell is installed under the name
`powershell`, the plugin's hooks run the Windows script, which is not made for those systems; the user hooks above
still run the `sh` script.

## Uninstall

Sign out first (`logout` above), then delete the folder `~/.cursor/plugins/local/agent-services` and reload Cursor.
On macOS and Linux, then remove the `agent-services-sh` server from `~/.cursor/mcp.json` and the two
`agent-services` hooks from `~/.cursor/hooks.json` (after the folder is gone: a session started while the plugin is
installed adds them again), and any entries you added by hand.
