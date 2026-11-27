# 48 · Conversations: last reply, chat, continue from the phone

Status: implemented 2026-11-25 (PC agent, relay schema v11). Mobile UI in the mobile session.

## What the phone gets

| Data | When it leaves the PC | Bound | Kept on the relay |
|---|---|---|---|
| `sessions[].lastReply` — start of Claude's last reply | every heartbeat, Claude Code sessions, after a turn ends | ≤300 UTF-16 units, one line, redacted | latest heartbeat only |
| Chat — prompts, Claude's text replies, one "Used Bash · Edit" line per run of tool calls | only when the phone opens the session (`transcript` command) | last 30 messages, ≤4000 chars each, ≤48 KB, redacted line by line | 10 minutes, only the phone that asked may read it |
| `sessions[].canContinue` | every heartbeat | boolean | latest heartbeat only |

Never sent: thinking, tool inputs and outputs, `isMeta` / sidechain (subagent) entries, slash-command wrappers, the session id, the transcript path, the folder path.

"Share conversations" (desktop Home, `pygg-sync conversations on|off`, `usage.json` key `shareConversations`) is on by default. Off: no `lastReply`, `transcript` commands are ignored.

## Sources on the PC

- Hook `Stop` → `last_assistant_message` → `lastReply` on the `turn_ended` event.
- Every Claude Code hook carries `session_id`, `transcript_path`, `cwd`; the agent keeps them in the local table `session_local` (never in the snapshot).
- The chat is read from Claude Code's own transcript JSONL, last 10 MB of the file, only for files under `~/.claude/projects` with the `.jsonl` extension (canonical path check).

## Continue from the phone

`continue {sessionKey, prompt}` runs `claude -p <prompt> --output-format stream-json --verbose --permission-mode default --resume <session_id>` in the session's folder, as a managed run (ADR 0004): same history, permission prompts go to the phone, Stop works, output becomes `managed[].lastMessage`.

`canContinue` is true only when: Remote control is on; provider is Claude Code; the session status is idle / completed / interrupted / failed; the session id and folder are known on this PC; and the folder is inside an allowed Remote control folder **or** "Continue any Claude Code session" is on (desktop Remote control page, `pygg-sync remote any on|off`, `control.json` `continue_any`, off by default).

The agent re-checks everything when the command arrives (`busy`, `not_allowed`, `unknown_session`).

Limits: a Claude Desktop or terminal window already showing the session does not display the turn run from the phone until it is reopened. Typing in both places at once can interleave turns.

## Relay API

- Commands: `{type:"transcript", sessionKey}` (session must be in the latest heartbeat, Claude Code; Remote control not needed) and `{type:"continue", sessionKey, prompt}` (needs `canContinue: true`). Activity `session_continued` without the prompt.
- `POST /v1/devices/transcripts` (device) `{commandId, messages:[{role:"user"|"assistant"|"tool", text, at|null}], truncated}`; only for a delivered `transcript` command of that device.
- `GET /v1/transcripts/<commandId>` (viewer): 200 `{messages, truncated}` · 404 `not_ready` · 403 `wrong_viewer` · 410 `expired`.
- Body limit raised to 64 KB (server and nginx).
