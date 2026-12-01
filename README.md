<p align="center"><img src="apps/mobile/assets/mascots/welcome.png" alt="Pygg Sync mascot" width="160"></p>
<h1 align="center">Pygg Sync</h1>
<p align="center"><strong>Your AI works. Wherever you are.</strong></p>
<p align="center">
  <a href="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml"><img src="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml/badge.svg" alt="Foundation CI"></a>
  <a href="https://www.npmjs.com/package/@pygg-sync/cli"><img src="https://img.shields.io/npm/v/@pygg-sync/cli" alt="npm version"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license"></a>
</p>
<p align="center">Follow and control the AI coding agents on your PC from your phone.</p>
<p align="center"><a href="https://agent.deskhub.cloud">agent.deskhub.cloud</a></p>
<p align="center"><img src="docs/screenshots/tablet-home.webp" alt="Pygg Sync on a tablet: 2 sessions running, nothing needs you" width="720"></p>

- 👀 **Stay in the loop:** see sessions, replies, projects and usage.
- ✋ **Unblock work:** allow, deny or always allow permission prompts, and answer Claude's questions.
- 🚀 **Keep going:** start Claude Code or Codex runs, continue a session that stopped halfway, and queue tasks from your phone.
- 🖥️ **Reach your machines:** an SSH terminal with tmux sessions and a file browser, in the same app.
- 📲 **At a glance:** a home-screen widget with running tasks and usage.
- 🔐 **Keep it private:** pair face to face with a QR code; messages between your PC and phone are end-to-end encrypted.
- 🛠️ **Make it yours:** free and open source under MIT, with a Docker relay you can self-host.

## How it works

<p align="center"><img src="docs/architecture.png" alt="How Pygg Sync works: agents on your PC report through hooks, the PC agent seals messages for your phones, the relay forwards sealed data, and your phone approves from anywhere" width="720"></p>

The relay forwards sealed messages; only your paired devices can read them.
## Screenshots

### Desktop

<p align="center"><img src="docs/screenshots/desktop-home.webp" alt="Desktop app Home: 1 session needs you" width="720"></p>
<p align="center"><img src="docs/screenshots/desktop-agents.webp" alt="Desktop app AI agents page" width="720"></p>
<p align="center"><img src="docs/screenshots/desktop-remote.webp" alt="Desktop app Remote control page" width="720"></p>

### Phone

<p align="center"><img src="docs/screenshots/home.webp" alt="Phone app Home" width="240"> <img src="docs/screenshots/sessions.webp" alt="Phone app Sessions" width="240"> <img src="docs/screenshots/session.webp" alt="Phone app Session" width="240"></p>
<p align="center"><img src="docs/screenshots/new-session.webp" alt="Phone app New session" width="240"> <img src="docs/screenshots/projects.webp" alt="Phone app Projects" width="240"> <img src="docs/screenshots/usage.webp" alt="Phone app Usage" width="240"></p>
<p align="center"><img src="docs/screenshots/interrupted.webp" alt="A session that stopped halfway, ready to continue from the phone" width="240"> <img src="docs/screenshots/widget.webp" alt="Home-screen widget with running tasks and usage" width="240"></p>

### SSH terminal

<p align="center"><img src="docs/screenshots/ssh-terminal.webp" alt="SSH terminal running htop" width="240"> <img src="docs/screenshots/ssh-tmux.webp" alt="tmux sessions: attach or create" width="240"> <img src="docs/screenshots/ssh-files.webp" alt="SFTP file browser" width="240"></p>

### Tablet

<p align="center"><img src="docs/screenshots/landscape-home.webp" alt="Tablet app Home in landscape" width="720"></p>
<p align="center"><img src="docs/screenshots/landscape-sessions.webp" alt="Tablet app Sessions in landscape" width="720"></p>

## Quick start

1. **Download** the Windows and Android apps from [GitHub Releases](https://github.com/nambean/Pygg-Sync/releases) (v1.0.0).
2. **Run the relay** with Docker using the [self-hosting guide](docs/self-hosting.md).
3. **Pair your phone** by scanning the QR code in the PC app. 

Android is available today; iOS is coming. A free managed Cloud with push notifications is coming.

## Supported agents

Claude Code, Codex, Cursor, Kiro, Qoder, OpenCode, Gemini CLI, Qwen Code and more. See [supported agents](docs/agents.md).

## Documentation

[Self-hosting](docs/self-hosting.md) · [Architecture](docs/architecture.md) · [Security](docs/security.md) · [Supported agents](docs/agents.md) · [Privacy](docs/privacy-policy.md)

## Contributing

Contributions are welcome! See [CONTRIBUTING.md](CONTRIBUTING.md). Pygg Sync's companion router is [Pygg](https://github.com/nambean/Pygg).

## Licence

[MIT](LICENSE).
