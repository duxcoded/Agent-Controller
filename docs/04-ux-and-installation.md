# 04 — UX and installation

## Principles

Mobile first; clean native UI, light/dark, English default, Vietnamese localization later. No terminal-heavy onboarding. Dashboard prioritizes needing attention; state, last update and source of usage data always visible. Accessibility labels, scalable text, large tap targets, offline indicators and meaningful empty/error states.

## Onboarding

1. Install signed desktop agent; detect installed Claude Code/Codex and report missing/unsupported versions; never silently modify credentials.
2. Desktop selects Cloud or self-hosted URL. OSS guide provides Docker Compose, HTTPS/domain and admin bootstrap.
3. Desktop displays QR; mobile selects server/scans; confirm fingerprint and device name on PC. QR one-time/short-lived, fallback manual code with equivalent security.
4. Mobile shows device online and sessions; guide managed session start. Monitor-only label where control unavailable.
5. Enable push opt-in; test notification. User can revoke mobile/device and uninstall hooks.

PC can lock screen; must remain awake and connected. Provide clear instructions about sleep without silently changing OS power settings.

## Mobile screen map

| Screen | Main content/actions |
| --- | --- |
| Overview | Online devices, running/waiting/failed, quota summary, urgent cards |
| Sessions | Filter provider/project/device/state, live session detail |
| Session detail | Task, timeline, chat, tool logs collapsed, stop/resume, approval cards |
| Approval | Exact tool/action, context, risk, approve once/deny, timeout, receipt |
| Devices | Pair, connectivity, versions, rename, revoke |
| Projects | Workspace aliases, sessions and tasks |
| Tasks | Create, reorder, dependencies later, pause/cancel, status |
| Usage | Account/provider scope, observed windows, reset, stale/unknown |
| Notifications | Inbox, deep link, preferences |
| Settings | Server selection, privacy, encryption, account, export/delete |

Bottom navigation: Overview, Sessions, Tasks, Usage, Settings. Devices via Overview/Settings. Use optimistic UI only for pending display, never report success before agent receipt. On reconnect show syncing, cached timestamp and disabled unsafe actions until state reconciled.

## Desktop Agent

Tray app: online status, pair QR, server selector, detected providers, active managed sessions, workspace allowlist, settings, troubleshooting/export redacted logs, stop all managed tasks with confirmation. Auto-start optional, not system-wide privilege. CLI fallback for headless VPS. Local UI no full IDE.

## Cloud Web Dashboard

Desktop web experience for all core workflows: overview, sessions (split list/timeline/chat), approvals, devices, projects, tasks, usage, analytics, notifications, settings, billing; teams later. Responsive layout, keyboard shortcuts, live updates, stale markers. Web client must enforce same permissions and E2EE enrollment as mobile. Admin service console separate; admin cannot decrypt user content by default. No web dashboard in OSS release scope; OSS basic setup through CLI/mobile.

## Design deliverables

Wireframes and component states before implementation; clickable onboarding/approval prototype; screenshots from real builds for landing. Do not use fake activity data in production. UX acceptance: first-time user pairs and handles one request without manual terminal troubleshooting on supported environment.
