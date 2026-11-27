# 49 — More AI agents (hooks and plugins)

Pygg Sync now connects 13 agents automatically: **Install** sets up every one that is installed on the PC, and **Uninstall** removes everything it added. The list follows the agents most often supported by similar tools (herdr, tuios, peon-ping, vibe-kanban, agentapi, happy, claude-squad, ccmanager, agent-deck) and QuickTUI, and each agent's own documentation.

| Agent | How | Where | Windows shell | Phone approvals |
|---|---|---|---|---|
| Claude Code | hook entries | `~/.claude/settings.json` | Git Bash | yes |
| Codex | hook entries | `~/.codex/hooks.json` | PowerShell | yes |
| Cursor | hook entries | `~/.cursor/hooks.json` | PowerShell | yes (while Away) |
| Gemini CLI | hook entries | `~/.gemini/settings.json` | PowerShell | no (only "waiting") |
| Qwen Code | hook entries (`shell: powershell`) | `~/.qwen/settings.json` | PowerShell | yes (`PermissionRequest`) |
| Factory Droid | hook entries | `~/.factory/settings.json` | cmd.exe | no (only "waiting") |
| Qoder | hook entries | `~/.qoder/settings.json` | Git Bash (seen in its log) | no |
| Kiro (IDE, CLI) | own file | `~/.kiro/hooks/pygg-sync.json` | not documented → short path (works in the IDE) | yes (`PermissionRequest`) |
| Grok | own file | `~/.grok/hooks/pygg-sync.json` | not documented → short path | no |
| Kimi Code | marked block | `~/.kimi-code/config.toml` | not documented → short path | no |
| OpenCode | own plugin | `~/.config/opencode/plugins/pygg-sync.js` | — (starts the hook) | no (only "waiting") |
| Kilo Code | own plugin | `~/.config/kilo/plugin/pygg-sync.js` | — | no (only "waiting") |
| Pi | own extension | `~/.pi/agent/extensions/pygg-sync.ts` | — | no |

GitHub Copilot, Windsurf and Antigravity keep their reviewed manual setup (Advanced › Manual hooks).

## Rules kept for every agent

- **Fail-open.** The hook always exits 0. Commands never exit 2 (which blocks on Claude-style agents). For agents whose hook shell is not documented (Kiro, Grok, Kimi), the command is the hook's Windows short path with no quotes (the folder shortened, the file name kept so our entries stay recognisable): `cmd.exe` and PowerShell both run it, and if a shell cannot, the agent only logs a warning.
- **Nothing printed where agents read it.** Kiro, Droid, Grok, Qoder, Kimi and the plugins get no output (Kiro adds stdout to the agent's context).
- **Only our entries.** Hook entries are recognised by `pygg-sync-hook` in the command; own files and the Kimi block are removed as a whole. Other settings, hooks and plugins stay.
- **Same privacy.** Plugins send only the event, the session id and the folder to the local hook, never prompts, tool inputs or outputs.
- **No duplicates from Cursor.** Cursor also runs `~/.claude/settings.json` hooks; events carrying `cursor_version` are dropped from the Claude Code side (Cursor's own hooks report the session).

## Event mapping

Names are matched without case or `_` (SessionStart, sessionStart, session_start):
SessionStart/agentSpawn → session found · UserPromptSubmit/BeforeAgent → running · PostToolUse/AfterTool → tool · Stop/AfterAgent → done · StopFailure → failed · Interrupt → interrupted · Notification (permission) → needs approval · SessionEnd → ended. Subagent events are ignored.

Plugins (OpenCode, Kilo): `chat.message` → prompt, `tool.execute.after` → tool, `permission.asked` → needs approval, `session.idle` → done, `session.error` → failed, `session.created`/`session.deleted` → start/end; subagent sessions (with a parent) are skipped. Pi: `session_start`, `agent_start`, `agent_settled`.

## Not verified yet

Tried on a Windows PC (2026-11-26), status and tool activity reach the phone: Claude Code, Codex, OpenCode (plugin), Cursor, Qoder (IDE), Kiro (IDE). Notes from that run:

- **Kiro** runs hooks only in a trusted workspace, and reads trust once when the window loads: after trusting a folder, reload the window and start a new chat. Its log shows `hooks.v2.executionDisabledUntrustedWorkspace` until then.
- **Qoder** re-reads `~/.qoder/settings.json` without a restart. An older Pygg Sync desktop app rewrites the hooks in its old form, so update the app, not only the runtime.
- **OpenCode** `run` exits right after a turn and kills the hook processes it started (detached ones too), so the plugin sends the end of a turn synchronously (at most 1.5 s). It also reports idle right after an error; the plugin keeps that turn shown as failed.
- **Qwen Code** sends a second `SessionEnd` with a new session id at exit; an end for a session never seen is ignored. Its hooks fire; a full turn was not tried (not signed in). **Gemini CLI** could not run a turn (free tier unsupported).

- **Kiro approvals from the phone** work (2026-11-26): the phone's Allow reached Kiro and it ran the command without its own dialog. Like every agent, a request stays on the PC when the keyboard or mouse was used in the last 60 seconds, so testing needs the PC left alone before the agent asks.

Still **experimental**: Windows shells for Grok and Kimi; approvals from the phone for Cursor, Qwen and Gemini; plugin loading in Kilo and Pi.

The relay accepts the new provider names (`qwen-code`, `droid`, `grok`, `qoder`, `kimi`, `kilo-code`, `pi`, plus `amp`, `aider`, `goose`, `augment` for detection) and approvals from Qwen Code and Kiro; **deploy the relay before shipping the agent**, because a heartbeat with an unknown provider is refused.

## Usage

- **Codex:** read from `codex app-server` (rate limits RPC) every 5 minutes while Codex was used in the last 30 minutes.
- **Claude Code:** read every 5 minutes from Anthropic's usage endpoint (`api/oauth/usage`) with the Claude Code sign-in in `~/.claude/.credentials.json`, so it also works when Claude Code runs in the desktop app (no status line there). The token goes only to api.anthropic.com, is never stored, and is never refreshed by Pygg Sync (refreshing would rotate it under Claude Code); an expired token skips the read. Off with the "Share Claude usage" switch. The status line still reports usage when Claude Code runs in a terminal. The endpoint is not documented and may change.
- **Kiro:** the monthly credit figure Kiro caches in its `state.vscdb` (`kiro.kiroAgent` → `kiro.resourceNotifications.usageState`), read-only, no network. Shown with Kiro's own timestamp.
- **Cursor:** Cursor's `DashboardService/GetCurrentPeriodUsage` call with the sign-in in Cursor's `state.vscdb`; skipped when that token has expired (Cursor refreshes it while it runs). Verified 2026-11-26 on a free plan: monthly 0 %, billing period end as the reset.
- Not yet: Gemini CLI (needs a token refresh), Qoder and Qwen Code (Qoder credits; only in Qoder's log so far), Grok, Kimi, Droid, Kilo (not installed to test). OpenCode and Pi have no quota of their own.

Readings are kept for up to 6 h and shown with their age; the relay accepts up to 12 agents, 4 windows each (`packages/protocol/src/quota.mjs`).
