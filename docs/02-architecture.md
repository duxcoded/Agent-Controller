# 02 — Architecture

## Topology

```mermaid
flowchart TD
  M[Flutter Mobile] --> S[Self-hosted relay]
  M --> C[Cloud relay]
  W[Cloud Web Dashboard] --> C
  S <--> A[Local Desktop Agent]
  C <--> A
  A --> CC[Claude Code adapter]
  A --> CX[Codex adapter]
  A --> L[(Local SQLite)]
```

Một mobile binary và một desktop agent; user chọn Cloud hoặc URL self-hosted. Agent chủ động mở outbound WSS/HTTPS, không yêu cầu public port tại PC. Cloud và OSS sử dụng chung versioned protocol; server không cần credentials AI. Không phụ thuộc Pygg.

## Proposed stack

Mobile Flutter; desktop daemon Node.js/TypeScript, tùy chọn Tauri tray UI; relay Fastify/TS; PostgreSQL; local SQLite; Redis/BullMQ chỉ khi có nhu cầu queue phân tán; React/TypeScript cho Cloud web; landing static/SSG (Astro hoặc tương đương); Docker Compose self-hosted. Stack chưa khóa, ưu tiên giảm complexity. Windows daemon chạy dưới user đã đăng nhập (không mặc định SYSTEM), macOS/Linux user service. Installer/packaging là milestone riêng.

## Repository

Public OSS target: native (PC agent, hook, CLI), apps/desktop-ui, apps/mobile, apps/server; packages/protocol, packages/npm; deploy/self-hosted; docs (see docs/50). Repo hiện là private; public release chỉ sau audit và quyết định license. Cloud dashboard, billing và infrastructure ở private repo sau này; hiện chưa tạo. Landing public source không đồng nghĩa dashboard OSS.

## Data ownership

Agent SQLite: session cursor, command inbox, durable outbox, task queue, local workspace mapping, policy, provider usage observations. Relay PostgreSQL: users, devices, pairings, encrypted event/command envelopes, delivery cursors, revoked devices, minimal notification metadata. Cloud thêm billing/entitlements. Không lưu provider API key, không gửi env/token/raw source mặc định.

Entities: Device(id, public_key, last_seen, capabilities), Project(id, device_id, local workspace mapping), Session(id, provider, native_id, mode, state, cursor), Event(event_id, seq, session_id, type, ts, payload), Command(id, target, expected_revision, expires_at, action), Approval(id, command/context digest, status, expiry), UsageObservation(provider, account_scope, metric, reset_at, observed_at, provenance), Task(id, dependency_ids, state, attempt, policy).

## Protocol v1

Handshake: HELLO with version/capabilities → challenge/auth → cursor resume. Envelopes carry protocol_version, device_id, session_id, event_id, seq, timestamp, encrypted payload. Local outbox persists before transmit; relay acknowledges durable storage; mobile acknowledges cursor. At-least-once delivery + idempotency key; never claim exactly-once network delivery. Gap recovery via replay/snapshot; bounded retention and pagination. Commands return accepted/rejected/expired then execution result. On daemon crash during ambiguous provider execution, mark uncertain and reconcile; no blind replay. Reject stale approval, stale session revisions and revoked keys. Heartbeat suggested 20s, offline threshold 60s, tune via testing.

HTTP initial endpoints (proposal): POST /v1/pairings, POST /v1/pairings/:id/claim, GET /v1/devices, DELETE /v1/devices/:id, GET /v1/sessions, GET /v1/sessions/:id/events, POST /v1/sessions/:id/commands, GET /v1/usage; WS /v1/connect. Metadata and encrypted payload access strictly scoped to owner/device. API contract test version negotiation.

## Security model

- TLS mandatory outside localhost dev. Pairing QR contains short-lived single-use nonce and device fingerprint; confirm on PC, rate limit and bind keys to account/server. Device credentials stored OS keychain/secure storage, never plaintext logs.
- E2EE target: authenticated device keys, audited crypto primitives and versioned key agreement, AEAD envelopes with unique nonces, replay checks, rotation/revocation and recovery story. Cloud web registers as a separate trusted client. Threat model and security review before claiming E2EE; browser code served by Cloud remains a trust consideration.
- Push generic content by default (no source, prompt, file or secrets); authenticated clients fetch/decrypt details. Server-visible metadata documented. Retention opt-in/configurable; deletion/export and backup restore tested.
- Local allowlisted workspace; explicit session creation, provider permissions remain active. Approval bound to exact action/context/expiry; no blanket permissions or generic remote shell. High-risk requests visible to user; deny by default on timeout.
- RBAC/tenant isolation, audit, rate limit, CSRF/web session protection, XSS sanitization for markdown/logs, dependency scans, secure updates with signatures. Revoked clients cannot send new commands; historical ciphertext exposure depends on previous keys.
- Relay failure: local agent continues current work, queues bounded events, reconnects with backoff. Local scheduler is source of truth; cloud never double-dispatches.
