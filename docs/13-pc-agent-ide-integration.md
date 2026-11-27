# 13 — PC Agent: AI IDE coverage and integration research

> Historical (2026-11-26): the Node agent (`apps/desktop`, `packages/agent-core`, `packages/adapters`) and its npm scripts were removed; the PC agent is `native/` (docs/24).

Date: 2026-11-25. Status: documentation research; no real-device compatibility certification yet.

## Requirement

Pygg Sync must monitor AI coding work from both CLI and AI IDE / editor extensions, including sessions started by the user before opening mobile. A PC with VS Code or Cursor running is not necessarily executing an AI task. Distinguish application presence, agent activity, turn completion, task completion, explicit approval/question, errors, usage and observation freshness. Monitoring existing sessions is the primary objective; remote control is a separate capability and must not require users to migrate all existing work into Pygg Sync.

## Provider and host matrix

P0 = initial validation wave; P1 = next wave; P2 = research backlog. These are engineering priorities, not market share rankings or shipped support.

| Target | Host | Preferred source | Status visibility target | Control of existing session | Priority |
| --- | --- | --- | --- | --- | --- |
| Claude Code | terminal, VS Code extension, JetBrains integration | official hooks + structured local session data where supported | prompt, turn, tool, permission, failure | independently validate each host; managed SDK separate | P0 |
| Codex | terminal, IDE extension, VS Code harness, desktop | official app-server JSON-RPC / supported hooks | thread/turn status, tool and approval, usage where exposed | existing IDE-owned transport not automatically attachable | P0 |
| Cursor Agent | Cursor IDE | official command hooks | session/turn/tool/error events; stop status; explicit waiting only if exposed | hooks do not themselves grant prompt or approval control | P0 |
| GitHub Copilot | VS Code, Copilot CLI/app harness | official agent hooks; documented session telemetry | session/prompt/tool/stop; test harness-specific differences | no arbitrary access to another extension's private chat | P0 |
| Windsurf Cascade | Windsurf IDE | Cascade hooks | prompt, tool/file actions, response boundary; verify errors and completion semantics | no verified supported remote-control channel | P0 |
| Google Antigravity | Antigravity IDE / standalone app | official hooks; app and IDE separate configs | tool/activity and lifecycle only as exposed by version | unverified | P1 |
| Kiro | Kiro IDE and CLI | documented command hooks | session start, prompt submit, tool events, agent stop | unverified; do not inject prompts through hooks | P1 |
| Cline | VS Code / compatible IDE extension | official task hooks | task start/resume/cancel/complete, prompt/tools | validate separate public integration surface | P1 |
| OpenCode | local TUI/desktop/managed server | documented API, SDK, event stream / plugins | execution, session status, permissions, usage | managed/authorized server API; existing server attach requires authorization | P1 |
| JetBrains Junie / AI Assistant | IntelliJ IDEA, WebStorm, PyCharm and others | documented agent integration, public plugin APIs if available | product detection; session status unknown until supported event source proven | unverified | P2 |
| Roo Code / Continue / other extensions | VS Code family | public APIs or versioned hooks where verified | unknown pending research | unknown | P2 |

Additional CLI targets: Gemini CLI (documented hooks), Aider and other user-requested tools. Do not equate a host IDE, agent harness, model or subscription with each other. VS Code can host multiple agents simultaneously; Cursor can host Cline or Claude extension; JetBrains AI Assistant can host several providers. Detect installed IDE and runtime separately.

## Official documentation findings (research date above)

- Cursor: https://cursor.com/docs/hooks — documents session and tool hooks, beforeSubmitPrompt, afterAgentResponse and stop. Stop status can distinguish completion/error/abort in supported versions; assistant message completion is not necessarily task completion. Some permission hooks can block actions; use non-mutating observer hooks by default.
- VS Code: https://code.visualstudio.com/docs/agent-customization/hooks — hook behavior and harness-specific configuration. https://code.visualstudio.com/docs/agents/run/agent-harnesses — provider harness distinctions. https://code.visualstudio.com/docs/agents/run/sessions/manage-sessions — session continuation differs by harness; some sessions are editor-only. Do not assume generic extension API can read all agent conversations.
- Windsurf: https://docs.windsurf.com/de/windsurf/cascade/hooks — official Cascade hooks including response events and optional transcript variant. Prefer minimal lifecycle metadata; never enable transcript collection by default. Check installed version and exact field names.
- Antigravity: https://antigravity.google/docs/hooks — official hook system, distinct IDE/app data directories. Verify exact lifecycle events and event identifiers in installed version.
- Kiro: https://kiro.dev/docs/hooks/types/ and https://kiro.dev/docs/hooks/actions/ — IDE/CLI trigger support and command hooks. Agent Stop represents response completion. Verify command-only observer behavior; no agent action hooks needed.
- Cline: https://github.com/cline/cline/blob/main/.clinerules/hooks/README.md — upstream hooks including task lifecycle and timeout behavior. Verify Windows and extension version; do not assume shell examples are cross-platform.
- OpenCode: https://opencode.ai/docs/api and https://opencode.ai/docs/build/sdk/ — documented session/event APIs including execution and permission events. Use an authorized existing endpoint or managed server; no unauthenticated port discovery.
- Claude Code: https://code.claude.com/docs/en/hooks and https://code.claude.com/docs/en/vs-code — official integration candidates; verify IDE surface event parity. https://code.claude.com/docs/en/legal-and-compliance — review subscription/auth constraints.
- Codex: https://learn.chatgpt.com/docs/app-server — app-server used for rich clients. Separate managed transport from IDE-owned session; avoid private IPC interception.
- JetBrains: https://www.jetbrains.com/help/ai-assistant/junie-agent.html and https://www.jetbrains.com/help/ai-assistant/activate-agents.html — official agent capabilities, including user-visible session commands; not evidence of a third-party event API.
- Gemini CLI: https://geminicli.com/docs/hooks/reference/ — documented hook contract; hooks may execute synchronously, so observer overhead must be bounded.

## Architecture: one Desktop Agent, optional connectors

Desktop Agent runs as a user-level background daemon (not administrator/SYSTEM). Install once, then scan supported applications/CLI and propose opt-in connectors per host/harness. Auto-detection must not silently edit IDE settings or install plugins. One agent can observe multiple IDE windows/workspaces and provider sessions concurrently.

Suggested folders (future; no implementation here):

- apps/desktop/src/discovery — OS application/extension/CLI inventory and runtime presence.
- apps/desktop/src/collectors — local event ingress, read-only log tailing, authorized IPC clients.
- packages/adapters/ — provider-specific parsing/capabilities (claude-code, codex, cursor, copilot, windsurf, antigravity, kiro, cline, opencode, etc.).
- packages/ide-connectors/vscode/ — optional extension for workspace identity, approved command integrations and terminal events; not a universal chat reader.
- packages/ide-connectors/jetbrains/ — optional plugin only after documented API feasibility.
- packages/agent-core/src/state/ — normalized state reducer, identity, dedup and freshness.
- packages/agent-core/src/spool/ — bounded durable event queue, replay and acknowledgement.

Flow: installed tools inventory → connector capability probe → explicit setup/consent → hook/API/log source → local filtering/normalization → local state store/outbox → authenticated relay → mobile/cloud dashboard. No direct IDE-to-cloud hooks; local daemon owns network transport.

## Discovery and collection tiers

1. Official native event API/SDK or supported hooks. Highest priority. Use per-host/version manifests. Do not run arbitrary executables from untrusted project paths during discovery.
2. Official extension/plugin API, user-approved and least privilege. Windows/WSL, SSH remote extension host and dev containers can have separate runtimes. Install collector in actual execution environment where needed; no assumption that host PC sees remote filesystem or processes.
3. Documented local session files/logs where authorized, read-only. Versioned parser, cursor by file identity/offset, partial-write and rotation handling, no credential files or broad home directory indexing. Backfill may reconstruct history, not necessarily current waiting status.
4. OS application/process presence, optional UI accessibility metadata with explicit consent and only for specific verified integration. Presence is not proof of running AI. No screen capture, global keyboard logging, clipboard polling, private IPC, browser cookie extraction or automatic clicks as core fallback. If no reliable state, show unknown.

## Hook collector constraints

Provider-specific observer scripts must respect expected input/output/exit semantics; prefer non-permission lifecycle hooks. Read bounded JSON from stdin, validate schema, emit only opted-in fields into an authenticated local IPC channel or protected local spool. No network, no AI calls, no arbitrary command execution, no prompt injection; never delay provider on relay outage. Target <100 ms added overhead where possible, measure on real OS. Permission hook schema is not generic; invalid output may block execution. Do not install permission hooks until compatibility tests pass. Merge existing settings with preview/diff, atomic update and backup, detect conflicts, preserve user hooks, remove only owned entries. Respect enterprise-managed policies and workspace trust. No elevated privilege. Record installed connector version and uninstall path.

## Event identity and state

Identity: device_id + execution_environment_id + provider/harness_id + native_session_id; include host kind, host instance, workspace id and native event/turn identifiers where available. Deduplicate same Claude/Codex session observed in CLI and IDE only when stable identifiers prove equivalence; do not merge by project name or timestamps alone. Never sum account quota across sessions.

Event envelope: schema_version, source_type, connector_version, provider, host, device_id, runtime_id, session_id, turn_id optional, event_id, observed_at, source_timestamp optional, confidence, kind, safe metadata. Source types: official_api, official_hook, documented_log, process_presence. Do not send raw prompt/source/tool args by default; metadata-only first. Content mode opt-in with local redaction, retention and encrypted sync.

State axes:
- Application: detected / running / not running / unknown.
- Connector: not configured / ready / degraded / unsupported / disconnected.
- Session: discovered / running / waiting_approval / waiting_input / idle / rate_limited / failed / interrupted / completed / unknown.
- Freshness: last observed timestamp, source and stale reason.
- Control: observe / start managed / send prompt / respond approval / interrupt / resume, individually supported.

Reducer: explicit prompt or execution-start marks running; tool activity can confirm running; post-tool is not completion; response end/stop maps to turn-ended/idle unless stronger task completion is documented. Waiting requires explicit signal; silence or high CPU is not enough. Missing end event / IDE crash / device offline → stale or unknown, not completed. Approval resolves only by matching request ID and confirmed provider result. Out-of-order/replayed events must not regress newer state. Task progress is milestones/events, not fake percentages. No auto approval or auto retry based on guesses.

## Desktop UI requirements

Installed integrations list with host, provider, version, source, configured/needs setup/unsupported, last event and capability flags. Allow per-integration enable/disable, setup preview, uninstall, local diagnostics and test event. Show runtime environments and associated projects. Tray summarizes running/waiting counts only from verified sources. Mobile and cloud display source, observation freshness, actual capability and separate monitor-only badge. Existing IDE session is not advertised as controllable until verified.

## Real-machine acceptance (next work session)

Windows first, then macOS/Linux; VS Code stable and actual installed Cursor/Windsurf builds. For each target record version, host, authentication mode, config path, event IDs, sample redacted fixtures and observed timestamps. Test existing IDE session (not just agent-started CLI), start prompt, tool run, normal turn end, explicit permission, deny/cancel, rate-limit if safely reproducible, IDE close/crash, multiple concurrent windows, reconnect, restart/backfill, same session across sources, WSL/remote environment. Confirm no unexpected provider/tool behavior, no credentials/source sent in metadata mode, no hook conflicts, bounded latency, correct uninstall. Use explicit unknown if event unavailable. Test official control API only with a harmless task and user-confirmed permissions. Mark feature tested per host/version, not merely per provider.

First milestone target: Claude Code and Codex IDE/CLI, Cursor, VS Code Copilot, Windsurf monitoring in this order where access is available. Antigravity, Kiro, Cline and OpenCode next. JetBrains Junie remains discovery-only until an appropriate event interface is established. Do not claim universal IDE support or 100% remote control. Existing adapters remain unchanged until real testing resumes.
