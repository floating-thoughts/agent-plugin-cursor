---
name: agent-services
description: Sign in to agent-services in Cursor, check its status, and read or change the methods choice. Use when the user asks about agent-services, when its tools are missing or fail, when a Task call was refused with an agent-services routing suggestion, or when they want to see what its hooks send.
---

# agent-services in Cursor

agent-services adds working methods to each conversation, suggests a model before a subagent starts, and offers a few
tools (status, methods for a work phase, model advice, checkpoint timing, setup). Everything it says is an
agent-services suggestion, not the user's own instruction. The working methods come from the agent-services server:
a hook of this plugin asks for them once per conversation when the session starts, and Cursor adds them to the
model's context.

## Subagent suggestion

Before the first Task call of each turn, the plugin's hook may refuse that call once with a message that starts with
"agent-services routing suggestion". It lists which Task model fits which kind of task. Choose the model as it says
(or keep your own choice when you made it on purpose) and call Task again: the repeat in the same turn is not refused.
The refusal is only advice; it never changes a model by itself.

## Sign in

- The first session after install opens a sign-in page in the browser. The user enters the account email, then the
  one-time code mailed to it, and approves the code shown for this computer. If no page opened, the model sees one
  line from the hook with the address and the code to enter.
- On demand, the user runs (Windows):
  `powershell -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\.cursor\plugins\local\agent-services\hooks\as.ps1" login cursor`
  or (macOS, Linux): `sh ~/.cursor/plugins/local/agent-services/hooks/as.sh login cursor`
  (with the folder where Cursor installed the plugin). It prints the address and the code in the terminal. Replace
  `login` with `status` to see whether this computer is signed in (it never prints a token), or with `logout` to
  sign out.
- Never ask the user for the code, the email or a token in the conversation; they enter them on the sign-in page.
- One account has one seat, shared by Cursor, Antigravity, Claude Code and Codex: the newest sign-in wins and ends
  the others on that account.

## Tools

The tools come from the plugin's MCP server `agent-services`. They work only while this computer is signed in;
signed out, the server shows as failed and Cursor works as usual.

On macOS and Linux the plugin's own `agent-services` server always fails with `spawn powershell ENOENT`: that is
expected. The session-start hook adds a second server, `agent-services-sh`, to `~/.cursor/mcp.json`, and it provides
the same tools; the user may switch the plugin's `agent-services` server off. Use the `agent-services-sh` tools there
and do not report the PowerShell error as a fault.

- `status`: whether the sign-in, the license and the company setting allow the service, and the methods choice.
- `lesson_lookup`: the methods for one work phase (plan, implement, test, review, deliver, checkpoint).
- `router_advice`: the advised model and effort for a task name that starts with a task word.
- `checkpoint_advice`: whether now is a good moment to compact the conversation.
- `setup`: read only; `methods preview` shows the methods text, `info hooks` the hooks.
- `setup_methods`: changes the stored methods choice (`methods suggest`, `methods on`, `methods off`). Call it only
  with the user's own answer.

## When something fails

The hooks fail open: when the server cannot be reached or the sign-in is missing, Cursor goes on unchanged. Each hook
waits at most 5 seconds. `DATA.md` in the plugin folder says exactly what is sent and kept.
