# 17 — Experimental local hook connectors

> Historical (2026-11-26): the Node agent (`apps/desktop`, `packages/agent-core`, `packages/adapters`) and its npm scripts were removed; the PC agent is `native/` (docs/24).

Implemented documentation-based observer prototypes for Claude Code, Cursor, GitHub Copilot shared harness, Codex, legacy Windsurf Cascade and Antigravity. Not certified on any installed IDE yet. No automatic settings changes, permission hooks, remote commands, prompt injection or quota access. Kiro, Cline, OpenCode and other adapters retain their current state; Codex App Server control remains separate.

References: https://code.claude.com/docs/en/hooks ; https://cursor.com/docs/hooks ; https://docs.github.com/en/copilot/reference/hooks-reference ; https://code.visualstudio.com/docs/agent-customization/hooks ; https://learn.chatgpt.com/docs/hooks ; https://docs.windsurf.com/de/windsurf/cascade/hooks ; https://antigravity.google/docs/hooks?tab=ide . Copilot shared harness camelCase is distinct from deprecated VS Code Local; event name is supplied explicitly as a command argument because camelCase payloads do not include it.

## Local test setup (Windows first)

Use Node 22.13+ and a disposable trusted project. Set the usual relay development token; generate a different random collector token (32+ characters). Start relay, then in the desktop terminal set both tokens and run npm run dev:agent -- --collector. Port 8788 only binds 127.0.0.1. Never tunnel either port. The hook execution environment must inherit the collector token and matching port; use a trusted local launcher or environment setup, not a committed settings file. Do not put secrets in hook command arguments. Existing IDE processes may need to be restarted to inherit environment. If not configured, the bridge does nothing.

## Manual hook setup

Before editing settings, back up the existing file. Use the provider's own supported user/workspace hook editor or documented config format. Add a command hook for each chosen event with an absolute quoted path to Node and the script apps/desktop/src/collectors/hook-cli.mjs. Use trusted local paths, never interpolate user prompts. Keep other hooks untouched. A read-only config generator is available below; it never modifies a provider file.

- Claude Code: arguments claude-code terminal (or explicit verified host such as vscode). Candidate events SessionStart, UserPromptSubmit, PostToolUse, PostToolUseFailure, Stop, StopFailure, SessionEnd. Start with SessionStart and UserPromptSubmit, then Stop. Do not install PermissionRequest or PreToolUse.
- Cursor: arguments cursor cursor. Candidate events sessionStart, beforeSubmitPrompt, postToolUse, postToolUseFailure, stop, sessionEnd. Stop maps completed to turn end, aborted to interrupted, error to failed.
- GitHub Copilot shared harness: arguments github-copilot vscode EVENT, where EVENT is the exact configured camelCase name, e.g. userPromptSubmitted. Candidates sessionStart, userPromptSubmitted, postToolUse, postToolUseFailure, agentStop, sessionEnd, errorOccurred. Start with non-permission events; no preToolUse. Legacy Local and PascalCase compatibility payloads intentionally rejected.

- Codex: arguments codex terminal (or explicit verified IDE host). Candidate events SessionStart, UserPromptSubmit, PostToolUse, Stop, Interrupt, SessionEnd. User must review/trust hooks in the installed Codex UI/CLI. No permission hooks. Stop means a response boundary; Interrupt means interrupted, not failure.

- Windsurf legacy Cascade: arguments windsurf windsurf (or separately verified JetBrains host). pre_user_prompt, post_cascade_response, optional post-tool events. Require trajectory_id, execution_id and timestamp. No transcript hook. Current English docs redirect to Devin Local; do not assume this adapter supports Devin or newer Windsurf releases without testing.
- Antigravity: arguments antigravity antigravity EVENT, explicit event name (desktop/terminal hosts separately verify). SessionStart, PreInvocation, Stop; optional PostInvocation/PostToolUse. Stop is idle only for fullyIdle=true and model_stop; errors/step limit become failed; uncertain reason or ongoing background work is ignored. Stop outputs decision stop, never continue. Configuration is a named top-level hook definition.

## Generate a configuration preview

npm run connectors:plan -- list
npm run connectors:plan -- codex terminal powershell
npm run connectors:plan -- cursor cursor posix
npm run connectors:plan -- github-copilot vscode powershell
npm run connectors:plan -- windsurf windsurf powershell
npm run connectors:plan -- antigravity antigravity powershell

Choose the actual shell used by the provider; Windows provider shell selection varies. Output is a JSON plan with a config fragment, not a file to overwrite existing settings. Minimal lifecycle hooks are default; --all includes optional tool/diagnostic events. Absolute paths are quoted for the selected shell; no token in output. Review the exact generated commands and provider trust requirements. The daemon also acquires a SQLite instance lock in a separate database so concurrent daemon writers are rejected and crash releases the OS lock.

Manual fixture can be piped into the bridge only in a disposable local development environment. Example JSON: {"hook_event_name":"UserPromptSubmit","session_id":"fixture-session"}. Never feed real prompts or logs in testing. Use one harmless actual prompt, verify normal tool permissions and response, compare mobile states, remove added hooks after the spike. Check hook output is neutral JSON and measure startup/roundtrip latency. Existing hooks can change whether an attempted stop or prompt proceeds; observed state is not a definitive task outcome.

## Behavior and limits

Bridge reads at most 1 MiB raw input into memory, strips all fields except event identity/type, hashes native session ID locally and posts a small metadata envelope to the authenticated local collector. No raw transcript, prompt, file path, tool args, output or credential stored or uploaded. Bridge makes one bounded local request (350ms target, Node startup and OS timeout extra); failures return neutral output (empty for Cascade, explicit allow-stop for Antigravity Stop), no permission decision. Events can be lost by default if collector is offline or slow. Opt-in PYGG_SYNC_HOOK_SPOOL=1 in both daemon and hook environment enables bounded signed SQLite fallback (512 records, 120-second observation TTL). Transient errors are queued; authentication/validation failures are not. Replay uses the same store and event receipts. Expired/tampered records or old-token records are discarded. Spool is local metadata only, not encrypted. Disk/lock errors remain fail-open for the provider and can still lose events. Token is a shared development secret, not cryptographic provenance; trusted same-user processes could spoof an event. Hook-side event ID dedup handles retries of the same envelope, not distinct invocations of the same provider hook. Timestamp ordering uses local observation time unless a verified hook timestamp is available (Cascade). Hashed Cascade execution identity rejects late end/tool events for a different turn, and late tool activity after an ended turn; no turn IDs are sent to relay. Other connectors still need real causal-correlation validation. Source labels describe intended connector source, not proof of installed IDE identity. Session status ages to unknown. No unsupported approval inference.

Collector assigns sequence in a SQLite transaction and retains short-lived receipt IDs. Snapshot now carries optional provider/host IDs. Desktop coalesces new events with a minimum two-second attempt interval; periodic heartbeat remains 20 seconds. Mobile foreground refresh every five seconds; no websocket or background push yet. Build/CI and real environment validation remain outstanding.

## Diagnostics

Run npm run doctor with matching local environment. Reports relay health, collector authentication/reachability, bounded session counts, detected candidates and experimental connector catalog. It never prints tokens or provider content and refuses non-loopback endpoints. Mobile device detail now displays collector enabled/disabled/unknown separately from detected IDEs and observed sessions. This is not a hook installation check. Collector endpoint only accepts registered provider/host combinations. No external network requests.
