# Architecture

```
AI agent ──hook──▶ PC agent ──HTTPS──▶ relay ◀──HTTPS── phone app
                   desktop app
```

| Part | Where | What it does |
|---|---|---|
| **Hook** | `native/hook` | Each agent calls it on its official hook events (session start, tool use, permission request, stop). It reports to the PC agent and never blocks the agent. |
| **PC agent** | `native/agent` | Keeps the session list on the PC, reads usage and project status, runs Claude Code or Codex for the phone, and seals and signs everything it sends. |
| **Desktop app** | `apps/desktop-ui` | Sets up the hooks, connects to a relay, adds phones by QR, and chooses the folders the phone may run in. |
| **Relay** | `apps/server`, `packages/protocol` | A small store-and-forward server (Node, SQLite). It passes sealed messages between PCs and phones and cannot read them. |
| **Phone app** | `apps/mobile` | Sessions, approvals, questions, runs, projects and usage. Flutter, Android today. |

**Data flow**
1. An agent's hook tells the PC agent what changed.
2. The PC agent seals the status for your paired phones, signs it and sends it to the relay.
3. Your phone verifies the signature, opens the status and shows what needs you.
4. Your answer (Allow, a question's answer, a new run) is signed by the phone. The PC acts only on answers from phones you paired.

Nothing connects in to your PC: it only makes outbound HTTPS requests. If Pygg Sync stops, your agents keep working and ask on the PC as usual ([ADR 0002](adr/0002-fail-open.md)).

Security: [security.md](security.md). Self-hosting: [self-hosting.md](self-hosting.md).
