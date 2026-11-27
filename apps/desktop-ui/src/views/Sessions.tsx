import { useEffect, useState, type ReactNode } from 'react';
import { AlertTriangle, PauseCircle } from 'lucide-react';
import type { Session, SessionsRead } from '../api';
import { HOSTS, PROVIDER_NAMES } from '../names';
import { AgentLogo } from '../ui';

type Tone = 'run' | 'wait' | 'fail' | 'idle';
const STATES: Record<string, { label: string; tone: Tone; rank: number }> = {
  waiting_approval: { label: 'Needs you', tone: 'wait', rank: 0 }, waiting_input: { label: 'Needs you', tone: 'wait', rank: 0 },
  rate_limited: { label: 'Rate limited', tone: 'wait', rank: 1 },
  running: { label: 'Running', tone: 'run', rank: 2 }, starting: { label: 'Starting', tone: 'run', rank: 2 },
  failed: { label: 'Failed', tone: 'fail', rank: 3 }, interrupted: { label: 'Interrupted', tone: 'fail', rank: 3 },
  completed: { label: 'Done', tone: 'idle', rank: 4 }, idle: { label: 'Idle', tone: 'idle', rank: 4 },
  discovered: { label: 'Seen', tone: 'idle', rank: 4 }, unknown: { label: 'Unknown', tone: 'idle', rank: 5 },
};
const STALE = { label: 'Unknown', tone: 'idle' as Tone, rank: 6 };
function stateOf(s: Session) { return s.freshness === 'stale' ? STALE : STATES[s.status] ?? { label: s.status.replace(/_/g, ' '), tone: 'idle' as Tone, rank: 5 }; }

/** Live counts from fresh rows only; stale rows are never counted as running or waiting. */
export function counts(rows: Session[]) {
  const fresh = rows.filter(r => r.freshness === 'observed');
  return {
    running: fresh.filter(r => STATES[r.status]?.tone === 'run').length,
    waiting: fresh.filter(r => r.status === 'waiting_approval' || r.status === 'waiting_input').length,
  };
}

/** Re-render on a slow tick so "12s ago" labels stay true. */
export function useNow(ms = 5000) {
  const [now, setNow] = useState(Date.now());
  useEffect(() => { const t = setInterval(() => setNow(Date.now()), ms); return () => clearInterval(t); }, [ms]);
  return now;
}
export function ago(at: number, now: number) {
  const s = Math.max(0, Math.round((now - at) / 1000));
  if (s < 10) return 'just now';
  if (s < 60) return `${s}s ago`;
  const m = Math.round(s / 60);
  if (m < 60) return `${m}m ago`;
  return `${Math.round(m / 60)}h ago`;
}

function Row({ s, now }: { s: Session; now: number }) {
  const stale = s.freshness === 'stale';
  const state = stateOf(s);
  const host = HOSTS[s.host] ?? s.host;
  // "Cursor · Cursor" says nothing: drop the place when it repeats the agent's name.
  const parts: ReactNode[] = [...(host === (PROVIDER_NAMES[s.provider] ?? s.provider) ? [] : [host]), stale ? `last seen ${ago(s.lastObservedAt, now)}` : ago(s.lastObservedAt, now)];
  if (stale) parts.push('last state not confirmed');
  else if (s.activity && state.tone === 'wait') parts.push(<>asks to use <code>{s.activity}</code></>);
  else if (s.activity && state.tone === 'run') parts.push(<>using <code>{s.activity}</code></>);
  return (
    <li className={`row compact ${state.tone === 'wait' && !stale ? 'tinted' : ''} ${stale ? 'faded' : ''}`}>
      <span className="agent-tile" title={PROVIDER_NAMES[s.provider] ?? s.provider}><AgentLogo provider={s.provider} size={18} /></span>
      <div className="body one-line">
        <span className="title">{s.project ?? <span className="muted">No project</span>}</span>
        <span className="meta" title={new Date(s.lastObservedAt).toLocaleString()}>{PROVIDER_NAMES[s.provider] ?? s.provider} · {parts.map((p, i) => <span key={i}>{i ? ' · ' : ''}{p}</span>)}</span>
      </div>
      <span className={`st ${state.tone}`}>{state.label}</span>
    </li>
  );
}

/** Read-only list of the sessions on this PC: needs you first, then running, then the rest; stale rows last. */
export function SessionList({ read, error, agentRunning }: { read: SessionsRead | null; error: string | null; agentRunning: boolean }) {
  const now = useNow();
  if (error && !read) {
    return <div className="list"><div className="row"><span className="icon danger"><AlertTriangle size={17} aria-hidden /></span>
      <div className="body"><div className="title">Couldn't read sessions</div><div className="sub">{error}</div></div></div></div>;
  }
  if (!read) return <div className="list" aria-busy="true" aria-label="Reading local sessions">{[0, 1, 2].map(n => <div className="skeleton" key={n}><i /><i /></div>)}</div>;
  if (!read.reachable) {
    return <div className="list"><div className="row">
      <span className="icon">{agentRunning ? <AlertTriangle size={17} aria-hidden /> : <PauseCircle size={17} aria-hidden />}</span>
      <div className="body">{agentRunning
        ? <><div className="title">Session status unknown</div><div className="sub">The Pygg Sync service isn't answering (<code>{read.reason}</code>). It usually recovers on its own.</div></>
        : <><div className="title">Not recorded while Pygg Sync is paused</div><div className="sub">Your AI agents keep working either way.</div></>}</div></div></div>;
  }
  if (!read.rows.length) {
    return <div className="list"><div className="row"><div className="body"><div className="title">No sessions yet</div>
      <div className="sub">Send a prompt in Claude Code, Cursor or another connected agent. It shows up here within a few seconds.</div></div></div></div>;
  }
  const rows = [...read.rows].sort((a, b) => stateOf(a).rank - stateOf(b).rank || b.lastObservedAt - a.lastObservedAt);
  return <ul className="list" style={{ listStyle: 'none', margin: 0, padding: 0 }}>{rows.map(s => <Row key={s.sessionKey} s={s} now={now} />)}</ul>;
}
