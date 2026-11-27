import { useEffect, useState } from 'react';
import { Check, Eye, Play, RefreshCw, ShieldCheck } from 'lucide-react';
import { api, type RemoteControl, type SessionsRead, type Status } from '../api';
import type { Page, SetupFlow } from '../App';
import { AgentChip, Note, Spinner } from '../ui';
import { SessionList, ago, counts, useNow } from './Sessions';
import { SetupOutcome } from './Agents';
import welcome from '../assets/mascots/welcome.png';
import waiting from '../assets/mascots/waiting.png';
import runningImg from '../assets/mascots/running.png';
import success from '../assets/mascots/success.png';
import offline from '../assets/mascots/offline.png';
import errorImg from '../assets/mascots/error.png';
import syncing from '../assets/mascots/syncing.png';
import coding from '../assets/mascots/coding.png';

type Action = 'retry' | 'setup' | 'start' | 'finish';
export interface HomeState { tone: 'quiet' | 'run' | 'wait' | 'off' | 'ink'; mascot: string; title: string; text: string; action?: Action; side: string; sideColor: string }

const plural = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;
const names = (list: string[]) => list.length <= 2 ? list.join(' and ') : `${list.slice(0, -1).join(', ')} and ${list[list.length - 1]}`;

/** What this PC is doing, in priority order (first match wins). Also drives the sidebar line. */
export function homeState(status: Status | null, error: string | null, sessions: SessionsRead | null): HomeState {
  if (!status) return error
    ? { tone: 'ink', mascot: errorImg, title: "Can't check this PC", text: error, action: 'retry', side: 'Status unavailable', sideColor: 'var(--fail)' }
    : { tone: 'quiet', mascot: syncing, title: 'Checking this PC…', text: 'Looking for Claude Code, Cursor and other AI agents.', side: 'Checking…', sideColor: 'var(--muted)' };
  const auto = status.agents.filter(a => a.automatic);
  const installable = auto.filter(a => a.detected);
  if (!status.runtimeReady) return { tone: 'ink', mascot: errorImg, title: 'Pygg Sync needs repair', text: "Some of its program files are missing. Reinstall the app; your settings are kept.", side: 'Needs repair', sideColor: 'var(--fail)' };
  if (!status.monitoring) return installable.length
    ? { tone: 'quiet', mascot: welcome, title: 'Set up this PC', text: `Found ${names(installable.map(a => a.name))}. A few steps and your phone can follow them.`, action: 'setup', side: 'Set up needed', sideColor: 'var(--b-quiet)' }
    : { tone: 'ink', mascot: offline, title: 'No supported AI agent found', text: 'Install Claude Code, Cursor or another supported agent, then check again.', action: 'retry', side: 'No AI agent found', sideColor: 'var(--muted)' };
  if (!status.agent.running) return { tone: 'off', mascot: offline, title: 'Pygg Sync is paused', text: "New activity isn't recorded. Your AI agents keep working.", action: 'start', side: 'Paused', sideColor: 'var(--muted)' };
  if (sessions && !sessions.reachable) return { tone: 'off', mascot: syncing, title: 'Session status unknown', text: "The Pygg Sync service isn't answering. It usually recovers on its own.", action: 'retry', side: 'Status unknown', sideColor: 'var(--muted)' };
  const live = sessions?.reachable ? counts(sessions.rows) : null;
  if (live && live.waiting > 0) return { tone: 'wait', mascot: waiting, title: `${plural(live.waiting, 'session needs', 'sessions need')} you`,
    text: `Answer in the agent itself, or on your phone.${live.running ? ` ${plural(live.running, 'session', 'sessions')} running.` : ''}`, side: `${live.waiting} need${live.waiting === 1 ? 's' : ''} you`, sideColor: 'var(--wait)' };
  const pending = installable.filter(a => a.state !== 'installed');
  if (pending.length) return { tone: 'wait', mascot: coding, title: 'Finish setup', text: `${names(pending.map(a => a.name))} ${pending.length === 1 ? "isn't" : "aren't"} reporting yet. Agents already connected keep reporting.`, action: 'finish', side: 'Finish setup', sideColor: 'var(--wait)' };
  if (live && live.running > 0) return { tone: 'run', mascot: runningImg, title: `${plural(live.running, 'session', 'sessions')} running`, text: 'Nothing needs you.', side: `${live.running} running`, sideColor: 'var(--run)' };
  return { tone: 'quiet', mascot: success, title: 'All quiet', text: live ? 'No session running.' : 'Reading sessions…', side: 'All quiet', sideColor: 'var(--muted)' };
}

export function Home({ status, error, sessions, sessionsError, control, updatedAt, refreshing, onRefresh, setup, go }: {
  status: Status | null; error: string | null; sessions: SessionsRead | null; sessionsError: string | null; control: RemoteControl | null;
  updatedAt: number | null; refreshing: boolean; onRefresh: () => Promise<void>; setup: SetupFlow; go: (p: Page) => void;
}) {
  const now = useNow();
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const [away, setAway] = useState(false);
  // Trusted phones (face-to-face pairing): the "Add your phone" step is done once one exists.
  const [phones, setPhones] = useState<number | null>(null);
  useEffect(() => { api.e2eeStatus().then(s => setPhones(s.phones.length)).catch(() => setPhones(null)); }, [status?.connection?.origin]);
  useEffect(() => {
    let alive = true;
    const read = () => api.awayStatus().then(v => { if (alive) setAway(!!v.away); }).catch(() => { if (alive) setAway(false); });
    void read(); const timer = setInterval(read, 5000);
    return () => { alive = false; clearInterval(timer); };
  }, []);
  const run = async (fn: () => Promise<unknown>) => {
    setBusy(true); setActionError(null);
    try { await fn(); } catch (e) { setActionError((e as Error).message); } finally { setBusy(false); await onRefresh(); }
  };

  const state = homeState(status, error, sessions);
  const act = state.action;
  const button = act && (
    <button className="button" disabled={busy || setup.busy || (act === 'retry' && refreshing)}
      onClick={() => act === 'retry' ? void onRefresh() : act === 'start' ? void run(api.startAgent) : setup.open()}>
      {(busy || setup.busy || (act === 'retry' && refreshing)) ? <Spinner /> : act === 'start' ? <Play size={14} aria-hidden /> : act === 'retry' ? <RefreshCw size={14} aria-hidden /> : null}
      {act === 'retry' ? (status ? 'Try again' : 'Try again') : act === 'start' ? 'Start' : act === 'setup' ? 'Set up this PC' : 'Finish setup'}
    </button>
  );

  const origin = status?.connection?.origin;
  const phoneDone = (phones ?? 0) > 0;
  const showSteps = !!status && status.runtimeReady && (!status.monitoring || !origin || (phones !== null && !phoneDone));
  const installable = status?.agents.filter(a => a.automatic && a.detected) ?? [];
  const agentsDone = !!status?.monitoring && installable.every(a => a.state === 'installed');
  const remoteOn = !!control?.enabled;
  const firstOpen = !agentsDone ? 1 : !origin ? 2 : !phoneDone ? 3 : 4;
  const stepClass = (n: number, done: boolean) => `step ${done ? 'done' : n === firstOpen ? 'now' : ''}`;

  const steps = showSteps && <>
        <div className="section"><h2>{status?.monitoring ? 'Finish getting started' : 'Get started'}</h2></div>
        <div className="list">
          <div className={stepClass(1, agentsDone)}>
            <span className="num">{agentsDone ? <Check size={15} aria-hidden /> : 1}</span>
            <div className="body"><div className="title">Connect your AI agents</div>
              <div className="chips">{installable.length ? installable.map(a => <AgentChip key={a.provider} provider={a.provider} />) : <span className="meta">No supported agent found yet</span>}</div></div>
            {!agentsDone && installable.length > 0 && <button className={`button ${firstOpen === 1 ? 'primary' : 'small'}`} disabled={setup.busy || busy} onClick={setup.open}>
              {setup.busy ? <Spinner /> : null}{status!.monitoring ? 'Finish setup' : 'Set up this PC'}</button>}
          </div>
          <div className={stepClass(2, !!origin)}>
            <span className="num">{origin ? <Check size={15} aria-hidden /> : 2}</span>
            <div className="body"><div className="title">Connect to your Pygg Sync server</div>
              <div className="sub">{origin ? <>Connected to <span className="mono">{origin}</span></> : 'Paste the PC connection code from your server. Everything on this page works without it.'}</div></div>
            {!origin && <button className={`button ${firstOpen === 2 ? 'primary' : 'small'}`} onClick={() => go('phone')}>Connect</button>}
          </div>
          <div className={stepClass(3, phoneDone)}>
            <span className="num">{phoneDone ? <Check size={15} aria-hidden /> : 3}</span>
            <div className="body"><div className="title">Add your phone</div>
              <div className="sub">{phoneDone ? plural(phones ?? 0, 'phone trusted', 'phones trusted') : 'Scan a QR from this PC with the Pygg Sync app. Each phone or tablet scans its own.'}</div></div>
            {origin && !phoneDone && <button className={`button ${firstOpen === 3 ? 'primary' : 'small'}`} onClick={() => go('phone')}>Add a phone</button>}
          </div>
          <div className={stepClass(4, remoteOn)}>
            <span className="num">{remoteOn ? <Check size={15} aria-hidden /> : 4}</span>
            <div className="body"><div className="title">Remote control<span className="tag">Optional</span></div>
              <div className="sub">{remoteOn ? `On · ${plural(control!.workspaces.length, 'folder', 'folders')}` : 'Let your phone start Claude Code or Codex in folders you choose.'}</div></div>
            {!remoteOn && <button className="button small" onClick={() => go('remote')}>Choose folders</button>}
          </div>
        </div>
      </>;

  return (
    <div className="page">
      <section className={`band ${state.tone}`} aria-live="polite">
        <div className="text"><h2>{state.title}</h2><p>{state.text}</p>{act && act !== 'setup' && button}</div>
        <img src={state.mascot} alt="" />
      </section>

      {away && <Note tone="warn"><strong>Away:</strong> permission prompts go to your phone while nobody uses this PC.
        Claude Code waits up to 5 minutes for your answer there, then asks here as usual.{' '}
        <button className="link" disabled={busy} onClick={() => void run(async () => { await api.awayBack(); setAway(false); })}>I'm back</button></Note>}
      {actionError && <Note tone="error">{actionError}</Note>}
      <SetupOutcome setup={setup} />

      {!status?.monitoring && steps}
      {status && (status.monitoring || status.agent.running) && <>
        <div className="section"><h2>Sessions on this PC</h2>
          <small>{updatedAt ? `Updated ${ago(updatedAt, now)}` : ''}{sessionsError && sessions ? ' · latest refresh failed' : ''}</small></div>
        <SessionList read={sessions} error={sessionsError} agentRunning={status.agent.running} />
        <p className="foot"><Eye size={14} aria-hidden />Read only. Answer and start tasks in the agent itself, or in Pygg Sync on your phone.</p>
      </>}
      {status?.monitoring && steps}
      <p className="foot"><ShieldCheck size={14} aria-hidden />Your AI agents keep working even if Pygg Sync stops, goes offline or is removed. Permission prompts are then answered on this PC.</p>
    </div>
  );
}
