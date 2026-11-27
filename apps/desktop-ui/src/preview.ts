// Design preview data for `npm run vite:dev` in a normal browser. Never bundled in production
// (only reachable behind import.meta.env.DEV). Every value here is sample data for layout checks.
// Append ?state=fresh|installed|connected|empty|stopped|error to the URL.
const scene = new URLSearchParams(location.search).get('state') ?? 'fresh';
const installed = scene !== 'fresh';
const running = installed && scene !== 'stopped';
const agents = [
  { provider: 'claude-code', name: 'Claude Code', detected: true, automatic: true, state: installed ? 'installed' : 'not_installed' },
  { provider: 'cursor', name: 'Cursor', detected: true, automatic: true, state: installed ? 'installed' : 'not_installed' },
  { provider: 'codex', name: 'Codex', detected: true, automatic: true, state: installed ? 'installed' : 'not_installed' },
  { provider: 'gemini-cli', name: 'Gemini CLI', detected: true, automatic: true, state: installed ? 'installed' : 'not_installed' },
  ...[['qwen-code', 'Qwen Code'], ['droid', 'Factory Droid'], ['kiro', 'Kiro'], ['opencode', 'OpenCode']].map(([provider, name]) => ({ provider, name, detected: false, automatic: true, state: 'not_installed' })),
  { provider: 'windsurf', name: 'Windsurf', detected: false, automatic: false, state: 'manual' },
];
const key = (c: string) => c.repeat(64);
const now = Date.now();
const snapshots = scene === 'empty' ? [] : [
  { sessionKey: key('a'), provider: 'cursor', host: 'cursor', status: 'waiting_approval', freshness: 'observed', lastObservedAt: now - 48000, project: 'pygg-sync', activity: 'Shell' },
  { sessionKey: key('b'), provider: 'claude-code', host: 'terminal', status: 'running', freshness: 'observed', lastObservedAt: now - 4000, project: 'landing-site', activity: 'Edit' },
  { sessionKey: key('c'), provider: 'claude-code', host: 'vscode', status: 'completed', freshness: 'observed', lastObservedAt: now - 9 * 60000, project: 'api-server' },
  { sessionKey: key('d'), provider: 'claude-code', host: 'terminal', status: 'unknown', freshness: 'stale', lastObservedAt: now - 34 * 60000 },
];
const control = { enabled: scene === 'connected', claudeFound: true, workspaces: scene === 'fresh' ? [] : [
  { id: 'ws-1a2b3c4d5e6f', name: 'landing-site', path: 'C:/Users/me/src/landing-site' },
  { id: 'ws-6f5e4d3c2b1a', name: 'api-server', path: 'C:/Users/me/src/api-server' },
] };
const wait = (ms: number) => new Promise(r => setTimeout(r, ms));
export async function preview<T>(name: string, _args?: Record<string, unknown>): Promise<T> {
  await wait(250);
  if (scene === 'error' && name === 'setup_status') throw new Error('Operation unavailable. Check trusted local paths and configuration.');
  const data: Record<string, unknown> = {
    setup_status: { agents, monitoring: installed, agent: { running, ownedRunning: false, binaryAvailable: true },
      connection: scene === 'connected' ? { origin: 'https://sync.example.com' } : null, startup: { supported: true, enabled: installed }, runtimeReady: true },
    setup_install: { ok: true, collector: 'ready', agents: agents.filter(a => a.automatic).map(a => ({ ...a, state: 'installed', changed: true })), startup: true, agentStarted: true },
    doctor: { relay: { status: scene === 'connected' ? 'ok' : 'not_configured' },
      collector: running ? { status: 'reachable', snapshots: installed ? snapshots : [] } : { status: 'unreachable' } },
    catalog: [{ provider: 'codex', hosts: ['terminal', 'vscode'], stage: 'experimental', docs: 'https://learn.chatgpt.com/docs/hooks' }],
    device_identity: { deviceId: '3f1c2a9e-0000-4000-8000-1234567890ab' },
    away_status: { away: scene === 'connected', forwarding: false },
    e2ee_status: { fingerprint: '54950 72328 07910 96497', tampered: false, required: true,
      phones: [{ id: 'p1', name: 'Galaxy F52', fingerprint: '31803 63860 91178 05028', addedAt: 1795680000000 }],
      candidates: [{ id: 'c1', name: 'Pixel 8', fingerprint: '20457 11893 60255 74410' }] },
    e2ee_offer: { qr: 'pygg-sync:pair:1:AZ_preview_only' },
    usage_share_get: { enabled: true, active: installed }, projects_share_get: { enabled: true }, conversations_share_get: { enabled: true }, conversations_share_set: { enabled: true }, control_set_continue_any: control, projects_share_set: { enabled: true }, usage_share_set: { enabled: true, active: true },
    control_get: control, control_set_enabled: control, control_add_workspace: control, control_remove_workspace: control,
  };
  if (name === 'connect_code') throw new Error('code is invalid, already used or expired; ask for a new one');
  return (data[name] ?? null) as T;
}
