# Pygg Sync

**Your AI works. Wherever you are.**

Follow and control the AI coding agents running on your PC from your phone. Pygg Sync shows each session's status and last reply. When an agent asks for permission, you can approve it from the phone, and you can start or continue work from there too.

Supported agents (hooks): Claude Code, Codex, Cursor, Qwen Code, Kiro, Gemini CLI, Qoder, OpenCode and more. See [docs/49-ide-agents.md](docs/49-ide-agents.md).

## What it does
- **Sessions:** every agent session on your PC, with project, status (running, waiting for you, done) and the start of the last reply. Open one to read the chat.
- **Approvals from the phone:** while you are away, permission prompts come to the phone. Choose Allow, Deny, or **Always allow** for that command in this session or project. At the PC, the agent's own dialog appears as usual.
- **Run from the phone:** start Claude Code in a folder you allowed, continue a finished session, or queue tasks.
- **Projects and usage:** branch, changed files and the latest test or build per project; Claude, Codex, Cursor and Kiro usage limits.
- **Fail-open:** if Pygg Sync stops, your agents keep working and ask on the PC. It never blocks them.

## How it fits together
```
AI agent ──hook──▶ PC agent (Rust) ──HTTPS──▶ relay (your server) ◀──HTTPS── phone app (Flutter)
                     desktop app (Tauri)
```
- **PC agent and hook** (`native/`): read the agents' official hooks, keep the session list on the PC, and act only on commands signed by a phone you paired face to face.
- **Desktop app** (`apps/desktop-ui`): set up hooks, connect to your relay, add phones (one QR), choose which folders the phone may run in.
- **Relay** (`apps/server`, `packages/protocol`): a small store-and-forward server you host. With a paired phone, the PC's status reaches it sealed and signed. Only your trusted phones can read it.
- **Phone app** (`apps/mobile`): Android today; iOS is planned.

Security model: [docs/51-e2ee-design.md](docs/51-e2ee-design.md). Pygg Sync does not yet claim to be end-to-end encrypted: an external review comes first.

## Get started
1. **Host the relay:** about 15 minutes with Docker. See [docs/self-hosting.md](docs/self-hosting.md).
2. **Build the PC app:**
   - Windows: `npm ci`, then `npm run package:windows` (needs Rust, Node 22 and the Tauri prerequisites).
   - macOS: in progress. The agent and hook build (`npm run native:build`); the Keychain vault and the app bundle are being finished. Linux comes after.
3. **Build the phone app:** `cd apps/mobile && flutter build apk --release`.
4. **Connect and pair:** in the desktop app, paste the PC code from your relay, then **Add a phone** and scan the QR with the app.

Notifications (push) are part of the hosted Pygg Sync Cloud. A self-hosted relay works without them: the app refreshes while it is open.

## Develop
See [CONTRIBUTING.md](CONTRIBUTING.md). The decisions every change must keep are in `docs/adr/`.

## Licence
[MIT](LICENSE). Pygg Sync's name, logo and mascot are not covered by the code licence; please don't use them for a different product.
