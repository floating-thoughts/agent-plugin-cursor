# agent-services for Cursor: what it sends, keeps and does

This note ships with the agent-services plugin for Cursor. The Claude Code, Codex and Antigravity plugins have their
own notes; this one covers only the Cursor path.

## In short

- The plugin is a set of files plus two small scripts (`hooks/as.ps1` for Windows PowerShell, `hooks/as.sh` for sh
  and curl). It installs no other program. Cursor runs a script when an agent session starts, before each Task call
  (the tool that starts a subagent), and as the plugin's MCP server.
- agent-services is a paid service and needs a sign-in. Signed out, or when the service cannot be reached, the
  hooks answer with an empty result and Cursor goes on as if they were not there (a session start may add one line
  saying how to sign in or why the service refused). Signed out, the MCP server stays up, offers only `status` and
  answers with the sign-in command; its tools work as soon as you sign in. Each hook waits at most 5 seconds.
- Your prompts, your code, tool arguments (the Task description and prompt included), file paths, your email address
  as Cursor knows it and your Cursor credentials never leave your machine through this plugin. The scripts never
  read Cursor's own sign-in or credential files.
- **How it is protected in transit.** Requests go over standard TLS (HTTPS) to our server through Cloudflare, our
  network provider, on plaintext routes (`/hooks`, `/mcp` and the sign-in routes under `/oauth`), the same way as the
  Codex plugin. They are not protected by the end-to-end encryption and answer signatures of the Claude Code plugin.
  Cloudflare can therefore see these requests, including the access tokens, conversation ids, tool names and the
  working-methods text the service sends back.

## 1. What is sent, and when

| When | Request | What it sends |
|---|---|---|
| The first session without a sign-in (at most once every 12 hours), or when you run the `login` command | `POST /oauth/device_authorization` | the plugin's client id; the service answers with a one-time device code and a user code |
| You open the sign-in page in your browser | the sign-in page | your email address, the one-time code mailed to it and your approval of the user code, as for the other agent-services sign-ins |
| While a sign-in is waiting, at most once per polling interval, from a hook call | `POST /oauth/token` | the client id and the device code |
| About once an hour while signed in | `POST /oauth/token` (refresh) | the client id and the refresh token |
| You run the `logout` command | `POST /oauth/revoke` | the client id and the refresh token |
| Session start (hook sessionStart) and before each Task call (hook preToolUse, tool `Task` only) | `POST /hooks` | only these fields, each a short token of letters, digits and `._:-` (anything else is left out): the event name, the conversation id (or the session id, which Cursor gives the same value), the generation id, the tool name, and the model id Cursor reports (when it reports none, the model a Task call asks for) |
| Cursor starts the MCP server and calls a tool | `POST /mcp` | the protocol messages Cursor sends: the tool name and the tool's arguments as the model filled them in (a task name, a work phase, counters, a fixed setup word) |

Never sent: the prompt, the Task description or prompt, other tool arguments, workspace roots, the working directory,
the transcript path, your email address (`user_email`). Every request carries your access token in the
`Authorization` header and what any HTTPS request carries (your IP address as Cloudflare and our server see it).

## 2. What the service keeps, and for how long

| What | Kept | For how long |
|---|---|---|
| Request log: time, path (never the query or the body), status, error code, account id, a sign-in id, keyed hashes of IP addresses, latency | yes | 90 days (also capped by size) |
| Your account: email, company, plan, status, role | yes | while the account exists |
| Each Cursor sign-in: a random id, the harness `cursor`, status and times; no device key | yes | while the sign-in is active, then 30 days after it ended |
| Device codes | only a hash, with the IP range of the request | 10 minutes, used once |
| Access and refresh tokens | only a hash of each | access tokens are valid 1 hour, refresh tokens until the sign-in ends |
| Thread state (methods already sent to a conversation, Task calls already advised in a generation) | in memory only, under a hash of the conversation id | 2 hours, or until the server restarts |
| Subagent advice outcomes (advised, passed, followed) | not the requests; one count per day, account and outcome | while the account exists |
| Delivery records of working methods (which item ids and versions reached a conversation, under a hash of its id; no text) | yes | 13 months |

The hook requests themselves (event, conversation id, generation id, tool name, model id) are not stored beyond the
request log line, the in-memory thread state and the daily counts above.

## 3. Files on your computer

| Where | What |
|---|---|
| `~/.cursor/plugins/local/agent-services` (or where Cursor installed the plugin) | the plugin files |
| Windows: `%LOCALAPPDATA%\agent-services\cursor\` | the sign-in (refresh and access token), encrypted for your Windows user (DPAPI) |
| macOS, Linux: `~/.local/state/agent-services/cursor/` (or under `$XDG_STATE_HOME`) | the sign-in, in a file only your user can read (mode 0600) |
| macOS, Linux: `~/.cursor/mcp.json` | at a session start, the plugin adds one MCP server entry, `agent-services-sh`, that starts `hooks/as.sh` with `sh` (the plugin's own entry starts PowerShell). It creates the file when it is missing, merges the entry into an existing file after saving a copy as `mcp.json.bak-agent-services`, and leaves a file that already names an agent-services server, or that it cannot merge safely, unchanged. Nothing else in the file is read for any other purpose or sent anywhere |
| macOS, Linux: `~/.cursor/hooks.json` | when the `agent-services-sh` server starts and at a session start, and only when the plugin is installed at `~/.cursor/plugins/local/agent-services`, the plugin adds its two hooks (sessionStart, and preToolUse for Task) as user hooks that run `hooks/as.sh` with `sh`, because Cursor does not load a plugin's hooks in every window. Same rules as for `mcp.json`: created when missing, merged into existing hooks (kept) after saving a copy as `hooks.json.bak-agent-services`, left unchanged when it already names `agent-services/hooks/as.sh` or cannot be merged safely. The plugin's own hooks read this file only to step aside when these entries are there. Nothing in it is sent anywhere |

## 4. What comes back

- sessionStart: once per conversation, the working-methods text, which Cursor adds to the model's context; otherwise
  an empty answer. A conversation still in use after 2 hours or after a server restart gets the text once more.
- preToolUse on Task: the first Task call of each generation is refused once with a short model suggestion for the
  agent (and the line "agent-services routing suggestion" for you); the agent then calls Task again, which passes.
  Every other answer is empty, so Cursor's own approval applies as without the plugin. The plugin never approves a
  tool call on your behalf.
- MCP tools: a short JSON answer (your status, a methods text, model advice, checkpoint timing or your choice), or an
  error code such as `license_inactive` or `rate_limited`.

## 5. Sign-in, seat and sign-out

- One seat per account, shared by Cursor, Antigravity, the Claude Code plugin and Codex: the newest sign-in wins and
  ends the others on that account. A sign-in counts only once you approved it on the sign-in page.
- The sign-in page refuses an approval from another network than the one that started the sign-in, so a sign-in
  link someone else sends you cannot link your account to their computer.
- Sign out: run the `logout` command (see `README.md`). It ends the sign-in on our server and deletes the local file.
  The sign-in also ends when you sign in elsewhere, when your company admin or we end it, or after 30 days unused.
- Remove the plugin by deleting its folder (see `README.md`); then delete the sign-in folder of section 3 if you did
  not sign out first. On macOS and Linux, also remove the `agent-services-sh` server from `~/.cursor/mcp.json` and
the two agent-services hooks from `~/.cursor/hooks.json`.
