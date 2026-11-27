# Pygg Sync Desktop

Tauri 2 + React 19 + Vite + lucide-react. The desktop app is for **watching and configuring** this PC; answering prompts and starting tasks happen in the AI agent itself or in Pygg Sync on the phone.

Same look as the phone app (`apps/mobile/lib/core/theme.dart`): warm grey ground `#F3F0F2`, white cards, ink `#1A1620`, the open page as a black pill, and a coloured status band on Home with the mascot (`src/assets/mascots`, shared with `apps/mobile/assets/mascots`): raspberry = set up / all quiet, green = running, orange = needs you / finish setup, grey = paused or unknown, ink = can't check or needs repair. Follows the Windows light/dark setting. Plus Jakarta Sans and JetBrains Mono are bundled (OFL, `src/assets/fonts`).

- **Home**: status band (one button only when something on this PC needs fixing), first-run steps (connect AI agents, connect phone, Remote control), away notice with **I'm back**, and a read-only list of the sessions on this PC (needs you first; stale rows labelled unknown, never counted).
- **AI agents**: each agent's connection state and the one **Set up this PC / Finish setup** button (hooks for detected agents, the Pygg Sync service, sign-in startup).
- **Phone**: paste a one-time `pygg-sync:1:` code, disconnect, and **What your phone can see** (conversations, project status, Claude usage, Codex usage reading).
- **Remote control**: on/off, allowed folders, finished sessions in any folder.
- **Settings**: the Pygg Sync service (start/stop, start at sign-in), diagnostics, manual setup for other agents, remove from this PC.

**Icons**: app icon = the Pygg mark (`src/assets/brand/pygg-mark.svg`) on a raspberry `#C9365F` tile; sizes 16–24 drop the sync badge. Tray icons are the pig head with a state badge: green (running), orange (a session needs you), grey (stopped or not set up), red (status unavailable). The NSIS installer uses `src-tauri/installer/nsis-sidebar.bmp` (164×314) and `nsis-header.bmp` (150×57).

**Tray**: left click opens the window, right click shows a read-only status line plus Open and Quit.

All setup logic lives in `native/agent/src/installer.rs`, shared with the `pygg-sync` CLI. Fail-open rules: `docs/adr/0002-fail-open.md`.

```
npm run dev -w @pygg-sync/desktop-ui          # Tauri dev (Vite on 127.0.0.1:1432)
npm run vite:dev -w @pygg-sync/desktop-ui     # browser design preview with sample data (?state=fresh|installed|connected|empty|stopped|error)
npm run package:windows                       # NSIS installer (set CARGO_BUILD_JOBS=2 if RAM is tight)
```
