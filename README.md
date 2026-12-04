<h1 align="center">
  <a href="https://agent.deskhub.cloud"><img src="apps/mobile/assets/mascots/welcome.png" alt="Pygg Sync" width="64" valign="middle" /></a> Pygg Sync
</h1>

<p align="center">
  <a href="https://github.com/nambean/Pygg-Sync"><img src="https://img.shields.io/github/stars/nambean/Pygg-Sync?style=flat&amp;label=%E2%98%85&amp;color=e2507a" alt="GitHub stars" /></a>
  <a href="https://github.com/nambean/Pygg-Sync/releases/latest"><img src="https://img.shields.io/github/v/release/nambean/Pygg-Sync?style=flat&amp;color=e2507a" alt="Latest release" /></a>
  <a href="https://www.npmjs.com/package/@pygg-sync/cli"><img src="https://img.shields.io/npm/v/@pygg-sync/cli?style=flat&amp;color=e2507a&amp;label=npm" alt="npm" /></a>
  <a href="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml"><img src="https://github.com/nambean/Pygg-Sync/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <img src="https://img.shields.io/badge/license-MIT-e2507a?style=flat" alt="License: MIT" />
  <img src="https://img.shields.io/badge/Windows%20%7C%20macOS%20%7C%20Android%20%7C%20iOS-4493F8?style=flat-square" alt="Supported platforms: Windows, macOS, Android and iOS" />
</p>

<h2 align="center">Your AI works. Wherever you are.</h2>

<p align="center">
  Follow and control the coding agents on your PC from your phone. Claude Code, Codex, Cursor and more keep working on your machine; your phone tells you when one needs you, lets you answer, starts the next task, and opens a terminal when you need one. Open source and end-to-end encrypted.
</p>

<h3 align="center"><a href="https://github.com/nambean/Pygg-Sync/releases/latest"><ins>Download Pygg Sync</ins></a> &nbsp;·&nbsp; <a href="https://agent.deskhub.cloud"><ins>Website →</ins></a> &nbsp;·&nbsp; <a href="docs/self-hosting.md"><ins>Self-host</ins></a></h3>

<p align="center">
  <img src="docs/screenshots/tablet-home.webp" alt="Pygg Sync on a tablet: 2 sessions running, nothing needs you" width="820" />
</p>

## Features

<table>
<tr>
<td width="55%" valign="middle">

### Every Session, One Glance

Every agent on your PC in one list, sorted by what needs you, with the last reply and the full chat when you open one.

[Supported agents →](docs/agents.md)

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/sessions.webp" alt="Sessions list with state tabs and agent filters" width="260" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### Approve From Anywhere

Permission prompts reach your phone while you are away: Allow, Deny, or **Always allow** for this session or project. At the PC, the agent asks on screen as usual.

[Security →](docs/security.md)

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/session.webp" alt="A session showing what the agent is doing" width="260" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### Start and Continue Runs

Start Claude Code or Codex in a folder you allowed, send the next prompt to a session, stop it, or queue tasks. A run that stopped halfway can be picked up again from the phone.

[Supported agents →](docs/agents.md)

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/new-session.webp" alt="New session sheet with agent, folder and prompt" width="260" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### SSH Terminal

A real terminal for the machines your agents run on, with Esc, Ctrl and arrow keys, saved hosts and host-key checks. Keys stay in the phone's secure storage.

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/ssh-terminal.webp" alt="SSH terminal running htop" width="260" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### tmux and Files

List, attach and create tmux sessions; programs keep running when you close the tab, and a dropped link reattaches by itself. Browse, upload and download files over SFTP.

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/ssh-tmux.webp" alt="tmux sessions with Attach and Create" width="260" />
</td>
</tr>
<tr>
<td colspan="2" valign="middle">

### Remote Desktop

See and control your Windows PC from the phone, end-to-end encrypted: a trackpad, a key bar with Esc, Ctrl, Win and arrows, and your phone's keyboard. When the PC is locked, unlock it from the phone with your fingerprint and your Windows PIN. Needs an NVIDIA GPU on the PC. Setup and the TURN server are in the [remote desktop guide](docs/remote-desktop.md).

<p align="center">
  <img src="docs/screenshots/remote-desktop.webp" alt="A Windows PC controlled from the phone in landscape, with the key bar" width="760" />
</p>

</td>
</tr>
<tr>
<td width="55%" valign="middle">

### Projects and Diffs

Branch, changed files and the latest test or build for every project, and the diff of any file when you open it.

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/projects.webp" alt="Projects grouped by PC with branch, changes and test results" width="260" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### Usage Limits

What is left on your Claude, Codex, Cursor and Kiro accounts, and when it resets, before you hand an agent more work.

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/usage.webp" alt="Usage with 5-hour and 7-day windows" width="260" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### Home-Screen Widget

Running tasks and usage on your home screen, with a Refresh button.

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/widget.webp" alt="Home-screen widget showing 1 running task" width="260" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### The Desktop App

Installs the hooks for every agent it finds, pairs your phones face to face by QR, and decides what the phone may see and do.

[Self-hosting →](docs/self-hosting.md)

</td>
<td width="45%" align="center">
  <img src="docs/screenshots/desktop-home.webp" alt="Desktop app Home: the sessions on this PC by state" width="100%" />
</td>
</tr>
<tr>
<td width="55%" valign="middle">

### End-to-End Encrypted

Phones pair with the PC face to face by QR. The relay only forwards sealed messages; only your paired devices can read them.

[Architecture →](docs/architecture.md) · [Security →](docs/security.md)

</td>
<td width="45%" align="center">
  <img src="docs/architecture.png" alt="Agents report through hooks, the PC agent seals messages for your phones, the relay forwards sealed data" width="100%" />
</td>
</tr>
</table>

**Also in the box:**

- **Several phones per PC**, each paired by QR, and removable from the PC at any time.
- **Tablet and landscape** layouts with a side menu.
- **Questions as cards:** when Claude asks you to choose, the options arrive on the phone as buttons.
- **Remote control on your terms:** the phone can only start work in folders you allow, and turning it off stops runs it started.
- **Self-hosted relay** with Docker Compose and automatic HTTPS. See the [self-hosting guide](docs/self-hosting.md).

---

## How It Compares

The official apps (Claude, ChatGPT · Codex, Cursor, GitHub Mobile) each follow their own agent. [Orca](https://github.com/stablyai/orca) is a desktop IDE for agents: you run them inside Orca, and it adds bots, orchestration and parallel worktrees.

Pygg Sync takes the other path: **keep your tools, add your phone.** Your agents keep running in the terminal or IDE you already use; the hooks report every session, and the phone lets you approve, continue, queue, check usage, or open an SSH shell. Monitoring is fail-open, so if Pygg Sync stops, your agents keep working. The link between PC and phone is end-to-end encrypted, and the relay can be your own server.

The full feature table is on the [website](https://agent.deskhub.cloud/#compare).

---

## Supported Agents

The desktop app finds the agents on your PC and installs Pygg Sync's hooks for them; uninstalling removes only what it added.

<p>
  <kbd><img src="apps/mobile/assets/agents/claude-code.svg" alt="" width="16" valign="middle" /> Claude Code</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/codex.svg" alt="" width="16" valign="middle" /> Codex</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/cursor.svg" alt="" width="16" valign="middle" /> Cursor</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/kiro.svg" alt="" width="16" valign="middle" /> Kiro</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/qwen-code.svg" alt="" width="16" valign="middle" /> Qwen Code</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/gemini-cli.svg" alt="" width="16" valign="middle" /> Gemini CLI</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/opencode.svg" alt="" width="16" valign="middle" /> OpenCode</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/qoder.svg" alt="" width="16" valign="middle" /> Qoder</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/factory-droid.svg" alt="" width="16" valign="middle" /> Factory Droid</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/grok.svg" alt="" width="16" valign="middle" /> Grok</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/kimi.svg" alt="" width="16" valign="middle" /> Kimi Code</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/kilo-code.svg" alt="" width="16" valign="middle" /> Kilo Code</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/pi.svg" alt="" width="16" valign="middle" /> Pi</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/github-copilot.svg" alt="" width="16" valign="middle" /> GitHub Copilot</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/windsurf.svg" alt="" width="16" valign="middle" /> Windsurf</kbd> &nbsp;
  <kbd><img src="apps/mobile/assets/agents/antigravity.svg" alt="" width="16" valign="middle" /> Antigravity</kbd>
</p>

What each one can do from the phone (sessions, approvals, starting runs, usage) is in [supported agents](docs/agents.md).

---

## Install

### Desktop — Windows 10/11 · macOS

- **Windows: [download the installer](https://github.com/nambean/Pygg-Sync/releases/latest)** (`pygg-sync-<version>-x64-setup.exe`), run it, and open **Pygg Sync**.
- **Windows without the app (headless PCs, servers): [npm](https://www.npmjs.com/package/@pygg-sync/cli)**: `npm i -g @pygg-sync/cli`, then `pygg-sync install`.
- **macOS: ready.** Build it on your Mac with one command, `npm run package:macos`: see [building it yourself](docs/building.md#macos-the-desktop-app-and-the-agent).

### Mobile App — Android 10+ · iOS / iPadOS

- **Android: [download the APK](https://github.com/nambean/Pygg-Sync/releases/latest)** (`pygg-sync-<version>.apk`) and install it.
- **iOS and iPadOS: ready.** Build it with Xcode and install it on your iPhone or iPad (a free Apple ID is enough): see [building it yourself](docs/building.md#ios-and-ipados-the-phone-app).

The installer and the APK are not code-signed (Pygg Sync is non-commercial): Windows SmartScreen and Play Protect warn the first time. Click **More info › Run anyway** on Windows and **Install anyway** on Android, and compare the files with `SHA256SUMS.txt` in the release if you want to be sure. Details in the [remote desktop guide](docs/remote-desktop.md#1-install).

### Relay

1. **Run the relay** with Docker using the [self-hosting guide](docs/self-hosting.md), and paste its connection code into the desktop app.
2. **Pair your phone:** in the desktop app, open **Phone › Add a phone** and scan the QR with the app.

A free managed Cloud with push notifications is coming.

---

## Community &amp; Support

- **Feedback &amp; ideas:** missing something? [Open an issue](https://github.com/nambean/Pygg-Sync/issues).
- **Security:** see [SECURITY.md](SECURITY.md) to report a vulnerability privately.
- **Privacy:** what leaves your PC and when, in the [privacy policy](docs/privacy-policy.md).
- **Show support:** [star](https://github.com/nambean/Pygg-Sync) this repository to follow along.

---

## Developing

Want to contribute or run it locally? See [CONTRIBUTING.md](CONTRIBUTING.md). Pygg Sync's companion router is [Pygg](https://github.com/nambean/Pygg).

<a href="https://github.com/nambean/Pygg-Sync/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=nambean/Pygg-Sync" alt="Pygg Sync contributors" />
</a>

## License

Pygg Sync is free and open source under the [MIT License](LICENSE).
