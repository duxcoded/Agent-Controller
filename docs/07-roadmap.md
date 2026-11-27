# 07 — Roadmap and acceptance

Sequence is dependency-driven, not a delivery-date promise. Windows first due to development environment; add macOS/Linux with explicit CI and manual tests. Landing runs in parallel; required deliverable, not optional polish.

| Milestone | Deliverable | Exit gate |
| --- | --- | --- |
| M0 | Protocol ADR, threat model, repo scaffold, CI; Claude/Codex spike; landing wireframe | Real provider compatibility matrix; architecture decisions recorded |
| M1 | Desktop daemon, relay, SQLite, QR pairing, device list, mobile shell | One real PC paired securely; revoke/reconnect verified |
| M2 | Claude/Codex monitor and managed session controls | Both providers tested with live events; unsupported operations labeled |
| M3 | Mobile session details, prompts, approvals, push | Phone outside local network handles approval and receives completion; duplicate/expiry tests pass |
| M4 | Usage/quota center | Official/estimated/unknown sources distinct, shared account scope correct |
| M5 | Local task queue, pause/resume, project lock | Ordered execution; crash recovery, quota pause, retry bounds |
| M6 | OSS beta, installers, self-hosting, release docs, public landing | Fresh install from docs, upgrade/rollback, security and license review |
| M7 | Cloud service, Web Dashboard, billing | Auth/tenant tests, E2EE web review, payment sandbox, backup restore |
| M8 | Analytics, team, dependencies, additional providers | Only after actual user evidence and validated demand |

## Landing workstream

L0 copy/IA and responsive wireframe (M0); L1 static marketing preview, waitlist or valid early-access CTA (M1–M3); L2 real screenshots, install/download/docs and security pages (M6); L3 Cloud pricing, login/dashboard entry, terms and status (M7). No fake releases.

## Test matrix

- Windows/macOS/Linux: detect, managed start, existing-session monitor feasibility, lock screen, sleep/offline.
- Claude/Codex version matrix: lifecycle, output, permission, resume, rate limit, usage.
- Mobile iOS/Android: pairing, expired/replayed QR, push permission denied, background/foreground, network transitions, revoked device.
- Security: cross-tenant access, replay, stale approvals, XSS/log injection, secrets redaction, malformed events, key rotation and loss.
- Reliability: relay restart, daemon restart mid-command, duplicate delivery, event gap, concurrent writers, local task unaffected by remote outage.
- Cloud: entitlement and billing webhook idempotency, web enrollment, retention/deletion, restore, support access restrictions.
- Landing: responsive widths, links, CTA state, SEO, accessibility and performance.

## Risks and mitigations

| Risk | Mitigation |
| --- | --- |
| Existing sessions cannot be controlled | Distinguish monitor vs managed, validate before marketing |
| Quota not exposed or changes | Unknown/stale display, versioned adapters, no undocumented auth scraping |
| Provider terms restrict integration | Review official supported auth and ToS; ship only compliant capabilities |
| Unattended command damage | Explicit approvals, sandbox, workspace allowlist, no generic shell, stop and bounds |
| Duplicate execution after crash | Durable IDs, reconcile uncertain execution, do not blindly retry |
| Self-hosted push/Apple distribution constraints | Early signing and notification spike; transparent fallback |
| E2EE complexity across browser/mobile | Threat model, audited library, independent review and key recovery |
| OSS/Cloud license incompatibility | License and contributor policy review prior to publication |
| Cloud cost exceeds subscription | Measure relay/storage/support costs and publish fair-use policies |

## Definition of done

Implementation + tests + docs + compatibility evidence + security review appropriate to feature. No claiming provider support, pricing or E2EE until validated. Each milestone updates README and changelog. Open decisions: license, final pricing, domain, signing accounts, push architecture, chosen stack versions, Cloud repository name and hosting provider.

## Next action

Start M0: record ADRs and implement minimal provider spikes before UI build-out. Landing wireframe and copy run alongside spikes. Keep Pygg Sync independent of existing Pygg.
