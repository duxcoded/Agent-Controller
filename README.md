<p align="center">
  <img src="apps/mobile/assets/mascots/welcome.png" alt="Pygg Sync mascot" width="160">
</p>

<h1 align="center">Pygg Sync</h1>

<p align="center"><strong>Your AI works. Wherever you are.</strong></p>

<p align="center">
  <a href="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml"><img src="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml/badge.svg" alt="Foundation CI"></a>
  <a href="https://www.npmjs.com/package/@pygg-sync/cli"><img src="https://img.shields.io/npm/v/@pygg-sync/cli" alt="npm version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license"></a>
</p>

<p align="center">Follow and control the AI coding agents running on your PC from your phone.</p>

Pygg Sync shows each session's status and last reply. When an agent asks for
permission, you can approve it from the phone, and you can start or continue
work from there too.

It shows only what an agent has done and what it is about to do — never your
prompts, files, or conversation transcripts. The phone is a view and a
controller, not an editor. A code edit cannot be made from the phone.

Supported agents (hooks): Claude Code, Codex, Cursor, Qwen Code, Kiro,
Gemini CLI, Qoder, OpenCode and more. See
[docs/49-ide-agents.md](docs/49-ide-agents.md).

## What it does

- **Sessions:** every agent session on your PC, with project, status
  (running, waiting for you, done) and the start of the last reply. Open one
  to read the chat.
- **Approvals from the phone:** while you are away, permission prompts come
  to the phone. Choose Allow, Deny, or **Always allow** for that command in
  this session or project. At the PC, the agent's own dialog appears as usual.
- **Run from the phone:** start Claude Code in a folder you allowed, continue
  a finished session, or queue tasks.
- **Projects and usage:** branch, changed files and the latest test or build
  per project; Claude, Codex, Cursor and Kiro usage limits.
- **Fail-open:** if Pygg Sync stops, your agents keep working and ask on the
  PC. It never blocks them.

## How it fits together

```
AI agent ──hook──▶ PC agent (Rust) ──HTTPS──▶ relay (your server) ◀──HTTPS── phone app (Flutter)
                     desktop app (Tauri)
```

- **PC agent and hook** (`native/`): read the agents' official hooks, keep
  the session list on the PC, and act only on commands signed by a phone you
  paired face to face.
- **Desktop app** (`apps/desktop-ui`): set up hooks, connect to your relay,
  add phones (one QR), choose which folders the phone may run in.
- **Relay** (`apps/server`, `packages/protocol`): a small store-and-forward
  server you host. With a paired phone, the PC's status reaches it sealed
  and signed. Only your trusted phones can read it.
- **Phone app** (`apps/mobile`): Android today; iOS is planned.

## Get started

### 1. Host the relay

Pygg Sync is self-hosted. Run the relay for about 15 minutes with Docker.
See [docs/self-hosting.md](docs/self-hosting.md).

### 2. Install on the PC — one command

No desktop app needed:

```sh
npx @pygg-sync/cli@dev install
# or: npm install -g @pygg-sync/cli@dev && pygg-sync install
```

`install` detects Claude Code and Cursor, adds Pygg Sync hooks to their
settings (keeping all your other settings), copies the agent to
`~/.pygg-sync/bin`, starts it in the background, and runs it at Windows
sign-in. See [docs/40-one-click-install.md](docs/40-one-click-install.md) and
[docs/41-cli-npm.md](docs/41-cli-npm.md).

Or build the desktop app from source:

```sh
npm ci
npm run package:windows
```

Requires Rust, Node 22, and the Tauri prerequisites for your OS. Windows
first; macOS is in progress, Linux comes after.

### 3. Build the phone app

```sh
cd apps/mobile
flutter build apk --release
```

Install the APK on your phone.

### 4. Connect and pair

- **Connect a PC:** install the desktop app or CLI and paste the PC code
  from the relay server (`pygg-sync connect <code>`).
- **Add a phone:** open the desktop app, click **Add a phone**, and scan the
  QR code with the phone app.

Notifications (push) are part of the hosted Pygg Sync Cloud. A self-hosted
relay works without them: the app refreshes while it is open.

## Commands

| Command | What it does |
| --- | --- |
| `pygg-sync install` | Set up monitoring for detected AI agents (one step) |
| `pygg-sync connect <code>` | Connect this PC to your relay with a one-time code |
| `pygg-sync status` | Show what is monitored |
| `pygg-sync start \| stop` | Run or stop the background agent |
| `pygg-sync disconnect` | Forget the relay connection |
| `pygg-sync uninstall [--forget]` | Remove hooks and startup (and saved credentials) |
| `pygg-sync doctor` | Diagnostics |

`--json` gives machine-readable output. `uninstall` removes only Pygg Sync's
own hook entries; `uninstall --forget` also deletes saved credentials.

## Security

- **Metadata only:** no prompts, files, or transcripts leave the PC.
- **Paired phones only:** the PC accepts commands only from a phone you
  paired face to face, and only that phone can write to the device.
- **Self-hosted relay:** no cloud data; all secrets stay on the PC.
- **Fail-open:** a failed hook, agent, or relay check never blocks the IDE,
  CLI, desktop app, or phone.

Security model: [docs/51-e2ee-design.md](docs/51-e2ee-design.md). Pygg Sync
does not yet claim to be end-to-end encrypted: an external review comes
first. Read [SECURITY.md](SECURITY.md) for details.

## Requirements

- Windows 11, macOS 15+, or Linux (tested on Ubuntu 24.04, Debian 12, and
  Fedora 40). The one-command CLI install is Windows x64 only for now.
- A phone running Android 10+.
- A host running a relay server.
- Node.js 22+ and Rust to build from source.

## Docs

- [docs/self-hosting.md](docs/self-hosting.md) — How to self-host the relay.
- [docs/02-architecture.md](docs/02-architecture.md) — Architecture overview.
- [docs/49-ide-agents.md](docs/49-ide-agents.md) — Supported agents.
- [docs/40-one-click-install.md](docs/40-one-click-install.md) — One-click install.
- [docs/41-cli-npm.md](docs/41-cli-npm.md) — CLI and npm package.
- [docs/43-remote-approvals.md](docs/43-remote-approvals.md) — Approvals from the phone.
- [docs/44-remote-control.md](docs/44-remote-control.md) — Running agents from the phone.
- [docs/45-task-queue.md](docs/45-task-queue.md) — Task queue.
- [docs/46-usage.md](docs/46-usage.md) — Usage statistics.
- [docs/47-projects.md](docs/47-projects.md) — Projects.
- [docs/51-e2ee-design.md](docs/51-e2ee-design.md) — End-to-end encryption design.
- [docs/17-hook-connectors.md](docs/17-hook-connectors.md) — How the hook connectors work.
- [docs/24-native-agent.md](docs/24-native-agent.md) — How the native agent works.
- [docs/32-qr-pairing.md](docs/32-qr-pairing.md) — How QR pairing works.
- [docs/39-device-pairing.md](docs/39-device-pairing.md) — How PC pairing works.

The decisions every change must keep are in [docs/adr/](docs/adr/).

## Development

```sh
npm install
npm run build
npm test
npm run lint
```

See [CONTRIBUTING.md](CONTRIBUTING.md).

## Status

Early days. First open-source release: 27 November 2026 (`v0.0.1`). There are
no releases yet, so the Windows installer is built from source for now. The
phone app is Android-only; iOS is planned. The companion router is
[Pygg](https://github.com/nambean/Pygg) — Pygg Sync does not require it.

## Licence

[MIT](LICENSE). Pygg Sync's name, logo and mascot are not covered by the code
licence; please don't use them for a different product.
