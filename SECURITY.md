# Security

Pygg Sync lets a phone approve actions and start runs on a PC. Security reports are welcome and taken seriously.

## Reporting a vulnerability
Please **do not open a public issue**. Use GitHub's private vulnerability reporting on this repository (**Security › Report a vulnerability**). Include what you found, how to reproduce it, and the version (desktop app, phone app, relay image tag).

We will acknowledge your report within a few days and keep you updated until it is fixed. If you want to be credited, tell us how.

## Scope
- The PC agent and hook (`native/`), the desktop app (`apps/desktop-ui`), the relay (`apps/server`, `packages/protocol`) and the phone app (`apps/mobile`).
- In scope, especially:
  - anything that makes the PC act on a command or approval it should not trust;
  - anything that lets a phone show content the PC did not send;
  - anything that leaks content past the relay.

## Security model
See [docs/51-e2ee-design.md](docs/51-e2ee-design.md):
- what the relay can and cannot see;
- how phones are paired face to face;
- how commands and approvals are signed;
- how the PC's status is sealed to trusted phones.

Until step 5 of that design and an external review are complete, Pygg Sync does not claim to be end-to-end encrypted.

Hooks are **fail-open** (docs/adr/0002): if Pygg Sync fails, your AI agent asks on the PC as usual. It is never blocked.
