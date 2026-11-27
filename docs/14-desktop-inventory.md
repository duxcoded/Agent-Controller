# Desktop inventory foundation

> Historical (2026-11-26): the Node agent (`apps/desktop`, `packages/agent-core`, `packages/adapters`) and its npm scripts were removed; the PC agent is `native/` (docs/24).

Implemented opt-in local development agent inventory: known installation locations, PATH and selected extension directory names, no executable invocation. Inventory is a backward-compatible optional heartbeat field (64 entries max) with validated IDs, host and evidence only. Mobile device details display candidates separately from provider CLI detection. Existing sessions and auth remain unknown; no hooks installed, no provider adapters modified. Windows, macOS and Linux candidate paths are best-effort, not verified on actual user machines. Custom install locations, JetBrains Toolbox, WSL and remote containers are pending. Test fixtures cover source separation, validation, known directory matching and Windows path construction. Build/CI deferred to owner.

Added pure normalized session-state reducer under packages/agent-core/src/state. Its fixture tests cover sequence gaps/replays, waiting and request identity, turn vs task completion, source disconnect and stale data. This is a foundation for future provider adapters, not a live session feed.

Durable state foundation: see [15-local-session-store.md](15-local-session-store.md).
