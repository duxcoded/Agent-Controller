# 03 — Agent integration

## Integration modes

Monitor mode observes existing supported sessions without changing normal CLI workflows. It is read-only unless provider exposes a safe control channel. Managed mode starts or resumes sessions through the local agent using supported provider interfaces; supports prompt, approval, interrupt where available. Never inject arbitrary keystrokes into unmanaged terminal as default.

## Adapter contract (proposal)

```ts
interface AgentAdapter {
  detect(): Promise<Capabilities>;
  discoverSessions(): Promise<SessionSnapshot[]>;
  start(input: StartRequest): Promise<SessionSnapshot>;
  attach(nativeId: string): Promise<SessionSnapshot>;
  sendPrompt(id: string, prompt: string, commandId: string): Promise<Receipt>;
  respondApproval(id: string, approval: ApprovalResponse): Promise<Receipt>;
  interrupt(id: string): Promise<Receipt>;
  observeUsage(): Promise<UsageObservation[]>;
  events(): AsyncIterable<AgentEvent>;
}
```

Each method reports supported/unsupported, error and provider/version; attach does not imply control. Capability flags include observe, start, resume, prompt, approval, interrupt, token_usage, quota_window. No false feature parity.

## Claude Code

Investigate official Hooks for session/tool/permission/notification/stop events and Claude Agent SDK/CLI structured streaming for managed sessions. Hook installer must merge existing config safely, be idempotent, provide uninstall and not overwrite user hooks. Hook payloads validated and local-only until filtered. Confirm which permission mechanisms support asynchronous remote approval; do not block arbitrary hooks indefinitely. Stop can mean end of turn, not task complete. Verify supported authentication and subscription terms before SDK distribution. Existing-session control remains an explicit feasibility gate.

References to verify during spike: https://code.claude.com/docs/en/hooks ; https://platform.claude.com/docs/en/agent-sdk/overview .

## Codex

Prefer official Codex App Server JSON-RPC for managed thread/turn lifecycle, streamed events and approval requests. Probe installed version and capabilities; manage process lifecycle, request IDs, reconnect/resume and session ownership. Existing CLI sessions may not permit attachment; expose history/monitor separately if reliable. Preserve Codex sandbox and approval settings. Confirm protocol schemas against actual installed release; pin tested versions.

Reference to verify: https://developers.openai.com/codex/app-server/ .

## Normalized lifecycle

Session: discovered → starting → running → waiting_input / waiting_approval / idle / rate_limited / failed / completed / interrupted / unknown. Device offline is separate overlay, not evidence session stopped. Turn completion versus task completion distinct; a task completes only when explicit criteria met or user confirms. Last activity is timestamp not guaranteed progress percentage. Do not fabricate ETA.

Normalized event types: session.started/state_changed, turn.started/completed, message.delta/completed, tool.started/completed, approval.requested/resolved, question.requested/resolved, usage.observed, error, artifact.changed, task.state_changed. Dedup by provider native event ID or stable derived ID, monotonic local sequence.

## Usage and quota

Tokens from supported usage reports are exact for that observation only. Subscription quota is a separate account-level metric; no per-session percentages or summing same-account limits. Capture scope, metric type, unit, window start/end, reset timestamp, observed_at and source (official/provider reported/local estimate/manual/unknown). Display stale and estimated explicitly. Prefer official supported data; never scrape auth tokens or undocumented endpoints by default. If reset not exposed, show unknown; do not infer from token count. Respect provider ToS, rate limits and authentication. Scheduling can use observed rate-limit response or user rules; no quota circumvention, account rotation or speculative auto-resume.

## Task queue

Local durable task states queued, ready, running, waiting, blocked, succeeded, failed, canceled, uncertain. Single active task per managed session initially; project-level exclusive lock when tasks write same worktree. Dependencies fail closed; no infinite retries. User defines max attempts, timeout, stop/pause, optional budget. At rate limit pause until official reset or explicit user resume; no aggressive polling. Cross-agent handoff later via explicit task artifact + git ref/worktree; no hidden context transfer.

## Spike acceptance

On real Windows PC first: run each installed provider, capture real events, start/prompt/interrupt managed session, verify approval success/deny/timeout, verify reconnect/duplicate commands, and record usage capabilities. Repeat macOS/Linux before support claim. Add fixture tests with redacted event transcripts and version compatibility matrix. No provider feature is considered shipped until tested.
