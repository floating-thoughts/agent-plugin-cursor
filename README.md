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

Requirements: Windows with Windows PowerShell 5.1 (built in), or macOS or Linux with `sh` and `curl`. The hooks and
the MCP server entry shipped in `hooks/hooks.json` and `mcp.json` start the Windows script; on macOS and Linux they
fail and Cursor goes on unchanged, so add the POSIX entries from the section below.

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

Cursor takes one command per hook and per MCP server, so the shipped entries run PowerShell. On macOS or Linux, add
these to your user hooks file `~/.cursor/hooks.json` (merge them into an existing file):

```
{"version": 1, "hooks": {
  "sessionStart": [{"command": "sh ~/.cursor/plugins/local/agent-services/hooks/as.sh cursor sessionStart", "timeout": 5}],
  "preToolUse": [{"command": "sh ~/.cursor/plugins/local/agent-services/hooks/as.sh cursor preToolUse", "matcher": "^Task$", "timeout": 5}]}}
```

and this server to `~/.cursor/mcp.json`:

```
{"mcpServers": {"agent-services": {"command": "sh",
  "args": ["~/.cursor/plugins/local/agent-services/hooks/as.sh", "mcp", "cursor"]}}}
```

with `~` written out as your home folder.

## Uninstall

Sign out first (`logout` above), then delete the folder `~/.cursor/plugins/local/agent-services` (and the entries you
added on macOS or Linux) and reload Cursor.
