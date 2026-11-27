# 08 — Development guide

## Requirements
Node.js 22+, Flutter SDK for mobile. No dependency install for Node foundation.

## Windows PowerShell
```powershell
npm test
npm run native:probe
$env:PYGG_SYNC_DEV_TOKEN = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')
$env:PYGG_SYNC_DEV_TOKEN
npm run dev:server
```
In a second terminal set the same dev token (do not commit it), then npm run native:agent. In a third terminal npm run dev:landing. Check http://127.0.0.1:8787/health and authenticated /v1/devices. To use mobile shell, run flutter pub get/analyze/test in apps/mobile; see its README for platform generation. Use same-host emulator only in M0.

## Linux/macOS
```sh
npm test
npm run native:probe
export PYGG_SYNC_DEV_TOKEN="$(openssl rand -hex 32)"
npm run dev:server
```
Use the same environment token in agent terminal. Never expose this development relay.

## Current scope
M0 foundation provides actual local heartbeat and device discovery, offline status, schema and relay tests, static landing preview, Flutter UI shell. Provider integration is executable discovery only. No real Claude/Codex session lifecycle, approval, quota, SQLite/PostgreSQL, QR pairing, cloud, push, installer or deployable native projects yet.

Next: run real provider spikes on Windows with installed Claude Code and Codex, record redacted fixtures and capabilities; secure pairing + durable transport before remote networking. CI is configured, execution results must be checked separately. 
