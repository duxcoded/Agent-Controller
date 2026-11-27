<p align="center"><img src="apps/mobile/assets/mascots/welcome.png" alt="Pygg Sync mascot" width="160"></p>
<h1 align="center">Pygg Sync</h1>
<p align="center"><strong>Your AI works. Wherever you are.</strong></p>
<p align="center">
  <a href="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml"><img src="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml/badge.svg" alt="Foundation CI"></a>
  <a href="https://www.npmjs.com/package/@pygg-sync/cli"><img src="https://img.shields.io/npm/v/@pygg-sync/cli" alt="npm version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license"></a>
</p>
<p align="center">Follow and control the AI coding agents on your PC from your phone.</p>

- 👀 **Stay in the loop:** see sessions, replies, projects and usage.
- ✋ **Unblock work:** allow, deny or always allow permission prompts, and answer Claude's questions.
- 🚀 **Keep going:** start Claude Code runs and queue tasks from your phone.
- 🔐 **Keep it private:** pair face to face with a QR code; messages between your PC and phone are end-to-end encrypted.
- 🛠️ **Make it yours:** free and open source under MIT, with a Docker relay you can self-host.

## How it works

```mermaid
flowchart LR
    A[AI coding agents] --> PC[Your PC]
    PC <-->|sealed messages| R[Relay]
    R <-->|sealed messages| P[Paired phone]
```

The relay forwards sealed messages; only your paired devices can read them.

## Quick start

1. **Download** the Windows and Android apps from [GitHub Releases](https://github.com/nambean/Pygg-Sync/releases) (v0.1.0 beta).
2. **Run the relay** with Docker using the [self-hosting guide](docs/self-hosting.md).
3. **Pair your phone** by scanning the QR code in the PC app. See the [pairing guide](docs/32-qr-pairing.md).

Android is available today; iOS is coming. A paid managed Cloud with push notifications is coming.

## Supported agents

Claude Code, Codex, Cursor, Kiro, Qoder, OpenCode, Gemini CLI, Qwen Code and more. See the [supported agents guide](docs/49-ide-agents.md) for setup and capabilities.

## Documentation

- [Self-hosting](docs/self-hosting.md) · [Architecture](docs/02-architecture.md) · [Encryption design](docs/51-e2ee-design.md)
- [One-click install](docs/40-one-click-install.md) · [CLI and npm](docs/41-cli-npm.md) · [Hook connectors](docs/17-hook-connectors.md) · [Native agent](docs/24-native-agent.md)
- [Remote approvals](docs/43-remote-approvals.md) · [Remote control](docs/44-remote-control.md) · [Task queue](docs/45-task-queue.md) · [Usage](docs/46-usage.md) · [Projects](docs/47-projects.md)
- [QR pairing](docs/32-qr-pairing.md) · [PC pairing](docs/39-device-pairing.md) · [Design decisions](docs/adr/) · [Security](SECURITY.md)

## Contributing

Contributions are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md). Pygg Sync's companion router is [Pygg](https://github.com/nambean/Pygg).

## Licence

[MIT](LICENSE).

