import { useCallback, useEffect, useState, type ReactNode } from 'react';
import { Bot, Home as HomeIcon, Settings as SettingsIcon, Smartphone, Terminal } from 'lucide-react';
import { api, type InstallResult, type RemoteControl, type SessionsRead, type Status, type TrayState } from './api';
import { Home, homeState } from './views/Home';
import { Agents } from './views/Agents';
import { Phone } from './views/Phone';
import { Remote } from './views/Remote';
import { Settings } from './views/Settings';
import { counts } from './views/Sessions';
import { Sheet, Spinner } from './ui';
import { getCurrentWindow } from '@tauri-apps/api/window';

export type Page = 'home' | 'agents' | 'phone' | 'remote' | 'settings';
const POLL_MS = 10000;

/** One place runs "Set up this PC" so Home and AI agents show the same confirmation and result. */
export interface SetupFlow { open: () => void; busy: boolean; result: InstallResult | null; error: string | null }

function run(f: (w: ReturnType<typeof getCurrentWindow>) => Promise<void>) { try { return f(getCurrentWindow()).catch(() => {}); } catch { return Promise.resolve(); } }

export function App() {
  const [page, setPage] = useState<Page>('home');
  const [status, setStatus] = useState<Status | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [sessions, setSessions] = useState<SessionsRead | null>(null);
  const [sessionsError, setSessionsError] = useState<string | null>(null);
  const [control, setControl] = useState<RemoteControl | null>(null);
  const [updatedAt, setUpdatedAt] = useState<number | null>(null);
  const [refreshing, setRefreshing] = useState(false);

  const refresh = useCallback(async () => {
    setRefreshing(true);
    const [s, r, c] = await Promise.allSettled([api.status(), api.sessions(), api.control()]);
    if (s.status === 'fulfilled') { setStatus(s.value); setError(null); setUpdatedAt(Date.now()); } else setError((s.reason as Error).message);
    if (r.status === 'fulfilled') { setSessions(r.value); setSessionsError(null); } else setSessionsError((r.reason as Error).message);
    if (c.status === 'fulfilled') setControl(c.value);
    setRefreshing(false);
  }, []);
  // Polls while hidden in the tray too, so the tray icon and tooltip stay current.
  useEffect(() => { void refresh(); const t = setInterval(() => void refresh(), POLL_MS); return () => clearInterval(t); }, [refresh]);

  // Without a readable status nothing is counted: an unreadable PC never shows stale numbers.
  const live = status && sessions?.reachable ? counts(sessions.rows) : null;
  const running = status?.agent.running ?? false;
  useEffect(() => {
    let state: TrayState;
    if (!status) { if (!error) return; state = 'error'; }
    else if (running) state = live && live.waiting > 0 ? 'waiting' : 'running';
    else state = status.monitoring ? 'stopped' : 'setup';
    api.trayState(state, live?.running ?? 0, live?.waiting ?? 0).catch(() => { /* tray is optional */ });
  }, [status, error, running, live?.running, live?.waiting]);

  // Set up this PC: confirm, run, report per-agent results.
  const [confirm, setConfirm] = useState(false);
  const [setupBusy, setSetupBusy] = useState(false);
  const [setupResult, setSetupResult] = useState<InstallResult | null>(null);
  const [setupError, setSetupError] = useState<string | null>(null);
  const install = async () => {
    setConfirm(false); setSetupBusy(true); setSetupError(null);
    try { setSetupResult(await api.install()); } catch (e) { setSetupError((e as Error).message); } finally { setSetupBusy(false); await refresh(); }
  };
  const setup: SetupFlow = { open: () => setConfirm(true), busy: setupBusy, result: setupResult, error: setupError };
  const installable = status?.agents.filter(a => a.automatic && a.detected) ?? [];

  const state = homeState(status, error, sessions);
  const origin = status?.connection?.origin;
  const NAV: Array<{ id: Page; label: string; icon: typeof HomeIcon; end?: ReactNode }> = [
    { id: 'home', label: 'Home', icon: HomeIcon, end: live?.waiting ? <b className="count" aria-label={`${live.waiting} need you`}>{live.waiting}</b> : null },
    { id: 'agents', label: 'AI agents', icon: Bot, end: status && status.agents.some(a => a.automatic && a.detected && a.state !== 'installed') ? <span className="hint">Set up</span> : null },
    { id: 'phone', label: 'Phone', icon: Smartphone, end: status && !origin ? <span className="hint">Not set</span> : null },
    { id: 'remote', label: 'Remote control', icon: Terminal, end: control ? (control.enabled ? <span className="live" aria-label="on" /> : <span className="hint">Off</span>) : null },
  ];
  const item = (p: (typeof NAV)[number]) => (
    <button key={p.id} className={`nav-item ${page === p.id ? 'on' : ''}`} aria-current={page === p.id ? 'page' : undefined} title={p.label} onClick={() => setPage(p.id)}>
      <p.icon size={19} aria-hidden /><span className="label">{p.label}</span>{p.end}
    </button>
  );

  // Outside the desktop app (design preview in a browser) there is no window to control.
  const win = { close: () => run(w => w.close()), minimize: () => run(w => w.minimize()), toggleMaximize: () => run(w => w.toggleMaximize()) };
  const TITLES: Record<Page, string> = { home: 'Home', agents: 'AI agents', phone: 'Phone', remote: 'Remote control', settings: 'Settings' };
  return (
    <div className="window">
      <div className="titlebar" data-tauri-drag-region>
        <div className="lights">
          <button className="light close" aria-label="Close" title="Close" onClick={() => void win.close()} />
          <button className="light min" aria-label="Minimize" title="Minimize" onClick={() => void win.minimize()} />
          <button className="light max" aria-label="Zoom" title="Zoom" onClick={() => void win.toggleMaximize()} />
        </div>
        <span className="title" data-tauri-drag-region>{TITLES[page]}</span>
      </div>
      <aside className="sidebar">
        <div className="brand"><img src={state.mascot} alt="" /><div><b>Pygg Sync</b><small style={{ color: state.sideColor }} role="status">{state.side}</small></div></div>
        <nav aria-label="Sections">
          {NAV.map(item)}
          <span className="spacer" />
          {item({ id: 'settings', label: 'Settings', icon: SettingsIcon })}
        </nav>
        <div className="side-foot" title={origin ? `Connected to ${origin}` : 'Phone not connected'}>
          <span className={`st ${origin ? 'run' : 'idle'}`} aria-hidden /><span className="text">{status ? (origin ? 'Phone connected' : 'Phone not connected') : '…'}</span>
          <span className="version">v{__APP_VERSION__}</span>
        </div>
      </aside>
      <main className="main">
        {page === 'home' && <Home status={status} error={error} sessions={sessions} sessionsError={sessionsError} control={control}
          updatedAt={updatedAt} refreshing={refreshing} onRefresh={refresh} setup={setup} go={setPage} />}
        {page === 'agents' && <Agents status={status} setup={setup} />}
        {page === 'phone' && <Phone status={status} onChanged={refresh} />}
        {page === 'remote' && <Remote onChanged={refresh} />}
        {page === 'settings' && <Settings status={status} onChanged={refresh} />}
      </main>

      {confirm && (
        <Sheet title="Set up this PC" subtitle="Pygg Sync will:" onClose={() => setConfirm(false)}
          actions={<><button className="button" onClick={() => setConfirm(false)}>Cancel</button><button className="button primary" onClick={() => void install()}>{setupBusy ? <Spinner /> : null}Set up</button></>}>
          <ul>
            {installable.map(a => <li key={a.provider}>add a small reporting hook to {a.name}'s user settings (your other settings stay as they are)</li>)}
            <li>start the Pygg Sync service and run it when you sign in to Windows</li>
            <li>read Claude's usage limits from its status line (yours keeps showing)</li>
          </ul>
          <p className="footnote">The hooks only report and always let your AI agent continue. Remove them any time in Settings.</p>
        </Sheet>
      )}
    </div>
  );
}
