import { useEffect, useState } from 'react';
import { Activity, ChevronLeft, ChevronRight, FileSearch, Power, Trash2, Wrench } from 'lucide-react';
import { api, type Status } from '../api';
import { CodeBlock, Note, Sheet, Spinner, Switch } from '../ui';

type Sub = 'diagnostics' | 'manual' | null;

export function Settings({ status, onChanged }: { status: Status | null; onChanged: () => Promise<void> }) {
  const [sub, setSub] = useState<Sub>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const run = async (key: string, fn: () => Promise<unknown>) => {
    setBusy(key); setError(null);
    try { await fn(); } catch (e) { setError((e as Error).message); } finally { setBusy(null); await onChanged(); }
  };
  if (sub) return (
    <div className="page">
      <div className="page-head"><button className="icon-button" aria-label="Back to Settings" title="Back" onClick={() => setSub(null)}><ChevronLeft size={18} aria-hidden /></button>
        <h1>{sub === 'diagnostics' ? 'Diagnostics' : 'Manual setup'}</h1></div>
      {sub === 'diagnostics' ? <Diagnostics /> : <ManualSetup />}
    </div>
  );
  const running = status?.agent.running ?? false;
  return (
    <div className="page">
      <div className="page-head"><h1>Settings</h1></div>
      {error && <Note tone="error">{error}</Note>}
      <div className="section" style={{ marginTop: 4 }}><h2>Pygg Sync service</h2></div>
      <div className="list">
        <div className="row"><span className="icon"><Power size={16} aria-hidden /></span>
          <div className="body"><div className="title">{status ? (running ? 'Running' : 'Stopped') : '…'}</div>
            <div className="sub">{running ? (status!.agent.ownedRunning ? 'Started by this window. ' : 'Started at sign-in or from the command line. ') : 'Activity is not recorded while stopped. '}It records what your AI agents do and sends it to your phone.</div></div>
          <div className="end">
            {status?.agent.ownedRunning
              ? <button className="button small" disabled={!!busy} onClick={() => void run('stop', api.stopAgent)}>{busy === 'stop' ? <Spinner /> : null}Stop</button>
              : status && !running && <button className="button small" disabled={!!busy || !status.runtimeReady} onClick={() => void run('start', api.startAgent)}>{busy === 'start' ? <Spinner /> : null}Start</button>}
          </div></div>
        <div className="row"><span className="icon"><Power size={16} aria-hidden /></span>
          <div className="body"><div className="title">Start when I sign in to Windows</div><div className="sub">{status?.startup.supported === false ? 'Available in the installed app' : 'Runs quietly in the tray'}</div></div>
          <Switch label="Start when I sign in to Windows" checked={!!status?.startup.enabled} disabled={!status?.startup.supported || !!busy}
            onChange={v => void run('startup', () => api.setStartup(v))} /></div>
      </div>

      <div className="section"><h2>Help</h2></div>
      <div className="list">
        <button className="row" style={{ width: '100%', border: 0, background: 'none', textAlign: 'start' }} onClick={() => setSub('diagnostics')}>
          <span className="icon"><Activity size={16} aria-hidden /></span>
          <div className="body"><div className="title">Diagnostics</div><div className="sub">Device ID, server and local session status, full details to copy.</div></div><ChevronRight size={17} aria-hidden /></button>
        <button className="row" style={{ width: '100%', border: 0, borderTop: '1px solid var(--line)', background: 'none', textAlign: 'start' }} onClick={() => setSub('manual')}>
          <span className="icon"><Wrench size={16} aria-hidden /></span>
          <div className="body"><div className="title">Manual setup</div><div className="sub">For agents without automatic setup: generate the hook to add by hand.</div></div><ChevronRight size={17} aria-hidden /></button>
      </div>

      <div className="section"><h2>Remove</h2></div>
      <Remove status={status} onChanged={onChanged} />
      <p className="footnote">Pygg Sync v0.0.2</p>
    </div>
  );
}

function Diagnostics() {
  const [data, setData] = useState<Record<string, any> | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [device, setDevice] = useState<string | null>(null);
  const load = async () => { try { setData(await api.doctor()); setError(null); } catch (e) { setError((e as Error).message); } };
  useEffect(() => { void load(); api.deviceId().then(d => setDevice(d.deviceId)).catch(() => {}); }, []);
  return (
    <>
      <div className="list">
        <div className="row"><div className="body"><div className="title">Device ID</div><div className="sub mono selectable">{device ?? '—'}</div></div></div>
        <div className="row"><div className="body"><div className="title">Server</div><div className="sub">{String(data?.relay?.status ?? '…')}</div></div>
          <button className="button small" onClick={() => void load()}>Run again</button></div>
        <div className="row"><div className="body"><div className="title">Local sessions</div><div className="sub">{String(data?.collector?.status ?? '…')}</div></div></div>
      </div>
      {error && <Note tone="error">{error}</Note>}
      {data && <CodeBlock label="Diagnostics" code={JSON.stringify(data, null, 2)} />}
    </>
  );
}

function ManualSetup() {
  const [catalog, setCatalog] = useState<Array<{ provider: string; hosts: string[]; docs: string }>>([]);
  const [provider, setProvider] = useState('codex');
  const [host, setHost] = useState('');
  const [shell, setShell] = useState<'posix' | 'powershell'>('powershell');
  const [plan, setPlan] = useState<string | null>(null);
  const [review, setReview] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => { api.catalog().then(setCatalog).catch(e => setError((e as Error).message)); }, []);
  const spec = catalog.find(c => c.provider === provider);
  useEffect(() => { if (spec && !spec.hosts.includes(host)) setHost(spec.hosts[0]); }, [spec, host]);
  const generate = async () => {
    setError(null); setReview(null);
    try { const p = await api.plan({ provider, host, shell }); setPlan(JSON.stringify(p.config, null, 2)); } catch (e) { setError((e as Error).message); setPlan(null); }
  };
  const doReview = async (action: 'install' | 'remove') => {
    try { const r = await api.review(action); if (r) setReview(JSON.stringify(r, null, 2)); } catch (e) { setError((e as Error).message); }
  };
  return (
    <>
      <div className="card">
        <p className="meta">Generate the hook fragment, then merge it into the agent's own configuration by hand. Commands are fail-open: they always exit successfully.</p>
        <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap', marginTop: 12 }}>
          <select className="select" aria-label="Agent" value={provider} onChange={e => { setProvider(e.target.value); setPlan(null); }}>
            {catalog.map(c => <option key={c.provider} value={c.provider}>{c.provider}</option>)}
          </select>
          <select className="select" aria-label="Host" value={host} onChange={e => { setHost(e.target.value); setPlan(null); }}>
            {spec?.hosts.map(h => <option key={h} value={h}>{h}</option>)}
          </select>
          <select className="select" aria-label="Hook shell" value={shell} onChange={e => { setShell(e.target.value as 'posix' | 'powershell'); setPlan(null); }}>
            <option value="powershell">PowerShell</option><option value="posix">POSIX shell / Git Bash</option>
          </select>
          <button className="button primary small" onClick={generate}>Generate</button>
        </div>
        {spec && <p className="footnote">Reference: <span className="selectable">{spec.docs}</span></p>}
      </div>
      {error && <Note tone="error">{error}</Note>}
      {plan && <>
        <CodeBlock label="Hook configuration fragment" code={plan} />
        <div style={{ display: 'flex', gap: 8, marginTop: 10 }}>
          <button className="button small" onClick={() => doReview('install')}><FileSearch size={14} aria-hidden />Review a config file…</button>
          <button className="button small" onClick={() => doReview('remove')}>Review removal…</button>
        </div>
        {review && <CodeBlock label="Review" code={review} />}
      </>}
    </>
  );
}

function Remove({ status, onChanged }: { status: Status | null; onChanged: () => Promise<void> }) {
  const [forget, setForget] = useState(false);
  const [confirm, setConfirm] = useState(false);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<{ tone: 'ok' | 'error'; text: string } | null>(null);
  const run = async () => {
    setConfirm(false); setBusy(true); setMessage(null);
    try {
      const r = await api.uninstall(forget);
      const failed = r.agents.filter(a => a.state === 'error');
      setMessage(failed.length ? { tone: 'error', text: failed.map(a => `${a.name}: ${a.error}`).join(' · ') } : { tone: 'ok', text: 'Pygg Sync hooks removed. Your other settings were kept.' });
    } catch (e) { setMessage({ tone: 'error', text: (e as Error).message }); } finally { setBusy(false); await onChanged(); }
  };
  return (
    <>
      <div className="list"><div className="row" style={{ alignItems: 'flex-start' }}>
        <span className="icon danger"><Trash2 size={16} aria-hidden /></span>
        <div className="body"><div className="title">Remove from this PC</div>
          <div className="sub">Takes Pygg Sync's hooks out of your AI agents, stops the service and sign-in start. Everything else in their settings stays. To remove the app itself afterwards, use Windows Settings › Apps.</div>
          <label className="checkbox" style={{ marginTop: 10 }}><input type="checkbox" checked={forget} onChange={e => setForget(e.target.checked)} />Also forget the server connection and local credentials</label></div>
        <button className="button small danger" disabled={busy || !status} onClick={() => setConfirm(true)}>{busy ? <Spinner /> : null}Remove…</button>
      </div></div>
      {message && <Note tone={message.tone}>{message.text}</Note>}
      {confirm && <Sheet title="Remove from this PC?" subtitle="Your AI agents keep working; your phone stops receiving updates from this PC." onClose={() => setConfirm(false)}
        actions={<><button className="button" onClick={() => setConfirm(false)}>Cancel</button><button className="button danger solid" onClick={run}>Remove</button></>}>
        <p className="footnote">{forget ? 'The server connection and local credentials will also be deleted.' : 'The server connection is kept so you can set up again later.'}</p>
      </Sheet>}
    </>
  );
}
