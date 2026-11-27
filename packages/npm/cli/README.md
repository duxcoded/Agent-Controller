# @pygg-sync/cli

Monitor Claude Code and Cursor running on your PC from your phone — without installing the desktop app.

```sh
npx @pygg-sync/cli@dev install          # or: npm install -g @pygg-sync/cli@dev && pygg-sync install
pygg-sync connect <code>                # one-time code from your relay administrator
pygg-sync status
```

`install` adds Pygg Sync hooks to detected Claude Code and Cursor settings (keeping all your other settings), copies
the agent to `~/.pygg-sync/bin`, starts it in the background and runs it at Windows sign-in. `uninstall` removes only
Pygg Sync's own hook entries; `uninstall --forget` also deletes saved credentials.

**Fail-open:** monitoring never blocks your AI agent. If Pygg Sync is stopped, offline or removed, every hook exits
successfully and Claude Code / Cursor keep working.

Developer preview, unsigned, Windows x64 only for now.
