# Contributing

Thanks for helping. Issues and pull requests are welcome. Please open an issue before a large change, so we can agree on the approach first.

## Layout
| Path | What |
|---|---|
| `native/` | Rust: the PC agent, the hook the AI agents call, the CLI, the vault and the `e2ee` crypto crate |
| `apps/desktop-ui/` | Tauri desktop app (React + Rust) |
| `apps/server/`, `packages/protocol/` | The relay (Node, SQLite) and the shared message formats |
| `apps/mobile/` | Flutter phone app |
| `deploy/self-hosted/` | Docker image, compose file and proxy examples |
| `docs/` | Design docs; `docs/adr/` holds the decisions every change must keep |

## Build and test
- **Relay and protocol:** Node 22.13+.
  - `npm ci`
  - `npm test`
- **PC agent and hook:** Rust stable.
  - `npm run native:test`
  - `npm run native:build`
- **Desktop app:**
  - `cd apps/desktop-ui && npm run dev`
  - Windows installer: `npm run package:windows`
  - macOS app: `npm run package:macos` (see `docs/building.md`)
- **Phone app:** Flutter stable.
  - `cd apps/mobile && flutter test`
  - `flutter build apk --release`
  - iOS: `flutter run --release` on a connected iPhone or iPad, signed with your Apple ID (see `docs/building.md`)
- **Relay in Docker:** `docker build -f deploy/self-hosted/Dockerfile .`, or see `docs/self-hosting.md`.

## Rules every change keeps
- **Fail-open** (`docs/adr/0002-fail-open.md`): a hook never blocks or slows an AI agent. On any error it prints the neutral answer, and the agent asks on the PC as usual.
- **The PC obeys only paired phones** (`docs/security.md`). Commands, approvals and Away changes are signed by a phone paired face to face, and what the phone shows is signed by the PC. Never add a path that trusts the relay's word.
- **Minimal data:** nothing leaves the PC unless a feature needs it. Paths and session ids stay on the PC. Text is redacted before it leaves.
- **Bounded:** every message has exact shapes and size limits, checked on both sides.
- **Tests:** add a test that fails without your change. For anything touching crypto or trust, include a test where the attack fails.

## Pull requests
- Keep each change focused, and explain *why* in the description.
- Run the tests for the parts you touched.
- Security problems: see `SECURITY.md`; please don't open a public issue.
