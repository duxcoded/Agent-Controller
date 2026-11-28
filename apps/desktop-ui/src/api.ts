// Typed wrappers around the Tauri commands in src-tauri/src (flow.rs and main.rs).
import { invoke } from '@tauri-apps/api/core';

export type AgentState = 'installed' | 'not_installed' | 'outdated' | 'attention' | 'unknown' | 'manual' | 'not_detected' | 'error';
export interface AgentRow { provider: string; name: string; detected: boolean; automatic: boolean; state: AgentState; error?: string; changed?: boolean }
export interface Status {
  agents: AgentRow[];
  monitoring: boolean;
  agent: { running: boolean; ownedRunning: boolean; binaryAvailable: boolean };
  connection: { origin?: string; error?: string } | null;
  startup: { supported: boolean; enabled: boolean };
  runtimeReady: boolean;
}
export interface InstallResult { ok: boolean; collector: string; agents: AgentRow[]; startup: boolean; agentStarted: boolean | string }
export interface Snapshot { provider: string; host: string; state: string; observedAt?: number; [k: string]: unknown }
/** One row from the local collector, as validated by `doctor` (native/agent/src/doctor.rs). */
export interface Session {
  sessionKey: string; provider: string; host: string; status: string;
  freshness: 'observed' | 'stale'; lastObservedAt: number; project?: string; activity?: string;
}
/** What the window could read about sessions. `reachable: false` means unknown, never zero. */
export type SessionsRead = { reachable: true; rows: Session[]; at: number } | { reachable: false; reason: string; at: number };
export type TrayState = 'running' | 'waiting' | 'stopped' | 'setup' | 'error';

function message(e: unknown): string {
  return typeof e === 'string' ? e : e instanceof Error ? e.message : 'Something went wrong.';
}
async function call<T>(name: string, args?: Record<string, unknown>): Promise<T> {
  // Browser-only design preview (vite dev without Tauri). Removed from production builds.
  if (import.meta.env.DEV && !('__TAURI_INTERNALS__' in window)) return (await import('./preview')).preview<T>(name, args);
  try { return await invoke<T>(name, args); } catch (e) { throw new Error(message(e)); }
}

export const api = {
  status: () => call<Status>('setup_status'),
  install: () => call<InstallResult>('setup_install'),
  uninstall: (forget: boolean) => call<{ ok: boolean; agents: AgentRow[] }>('setup_uninstall', { forget }),
  connect: (code: string) => call<{ origin: string }>('connect_code', { code }),
  disconnect: () => call<null>('disconnect'),
  startAgent: () => call<unknown>('agent_start'),
  stopAgent: () => call<unknown>('agent_stop'),
  setStartup: (enabled: boolean) => call<unknown>('startup_set', { enabled }),
  doctor: () => call<Record<string, any>>('doctor'),
  deviceId: () => call<{ deviceId: string }>('device_identity'),
  catalog: () => call<Array<{ provider: string; hosts: string[]; stage: string; docs: string }>>('catalog'),
  plan: (options: { provider: string; host: string; shell: string }) => call<{ config: unknown; shell: string }>('plan', { options }),
  copyPlan: () => call<boolean>('copy_plan'),
  review: (action: 'install' | 'remove') => call<{ changed: boolean; changes: unknown[] } | null>('review', { action }),
  codexUsage: () => call<{ sample: Record<string, any>; shared: boolean } | null>('codex_usage'),
  clearQuota: () => call<boolean>('clear_quota'),
  sessions: async (): Promise<SessionsRead> => {
    const data = await call<Record<string, any>>('doctor');
    const collector = data?.collector ?? {};
    if (collector.status !== 'reachable') return { reachable: false, reason: String(collector.status ?? 'unavailable'), at: Date.now() };
    return { reachable: true, rows: Array.isArray(collector.snapshots) ? collector.snapshots : [], at: Date.now() };
  },
  usageShare: () => call<{ enabled: boolean; active: boolean }>('usage_share_get'),
  setUsageShare: (enabled: boolean) => call<{ enabled: boolean; active: boolean }>('usage_share_set', { enabled }),
  projectsShare: () => call<{ enabled: boolean }>('projects_share_get'),
  setProjectsShare: (enabled: boolean) => call<{ enabled: boolean }>('projects_share_set', { enabled }),
  conversationsShare: () => call<{ enabled: boolean }>('conversations_share_get'),
  setConversationsShare: (enabled: boolean) => call<{ enabled: boolean }>('conversations_share_set', { enabled }),
  control: () => call<RemoteControl>('control_get'),
  controlSetContinueAny: (enabled: boolean) => call<RemoteControl>('control_set_continue_any', { enabled }),
  controlSetEnabled: (enabled: boolean) => call<RemoteControl>('control_set_enabled', { enabled }),
  controlAddFolder: () => call<RemoteControl>('control_add_workspace'),
  controlRemoveFolder: (id: string) => call<RemoteControl>('control_remove_workspace', { id }),
  e2eeStatus: () => call<E2eeStatus>('e2ee_status'),
  e2eeOffer: () => call<{ qr: string; relay?: boolean }>('e2ee_offer'),
  e2eePoll: () => call<{ waiting: number; refused: string[]; status: E2eeStatus }>('e2ee_poll'),
  e2eeConfirm: (id: string, accept: boolean) => call<E2eeStatus>('e2ee_confirm', { id, accept }),
  e2eeForget: (id: string) => call<E2eeStatus & { signedOut?: boolean }>('e2ee_forget', { id }),
  e2eeReset: () => call<E2eeStatus>('e2ee_reset'),
  rulesList: () => call<RulesList>('rules_list'),
  rulesRemove: (id: string) => call<RulesList>('rules_remove', { id }),
  awayStatus: () => call<{ away: boolean; forwarding: boolean; unavailable?: boolean }>('away_status'),
  awayBack: () => call<{ away: false }>('away_back'),
  trayState: (state: TrayState, running: number, waiting: number) => call<boolean>('tray_state', { state, running, waiting }),
  saveConnection: (origin: string, token: string) => call<unknown>('connection_save', { input: { origin, token } }),
};

/** Remote control settings on this PC (control.json). Paths never leave this PC. */
export type RemoteControl = { enabled: boolean; continueAny?: boolean; workspaces: Array<{ id: string; name: string; path: string }>; claudeFound: boolean };

/** Face-to-face pairing for end-to-end encryption (docs/51). Keys never leave this PC. */
/** "Always allow" rules picked on the phone for a project (agent rules.rs). */
export type AllowRule = { id: string; provider: string; tool: string; label: string; scope: string; target: string; createdAt: number };
export type RulesList = { rules: AllowRule[]; tampered: boolean };
export type E2eeStatus = { fingerprint: string; tampered: boolean; required: boolean;
  phones: Array<{ id: string; name: string; fingerprint: string; addedAt: number }>;
  candidates: Array<{ id: string; name: string; fingerprint: string }> };
