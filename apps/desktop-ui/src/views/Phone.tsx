import { useEffect, useState } from 'react';
import { GitBranch, Gauge, Link2, MessageSquare, ShieldCheck, QrCode, Smartphone, X } from 'lucide-react';
import QRCode from 'qrcode';
import { api, type Status, type E2eeStatus, type RulesList } from '../api';
import { CodeBlock, Note, Spinner, Switch } from '../ui';
import mobile from '../assets/mascots/mobile.png';

export function Phone({ status, onChanged }: { status: Status | null; onChanged: () => Promise<void> }) {
  const [code, setCode] = useState('');
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [done, setDone] = useState<string | null>(null);
  const [another, setAnother] = useState(false);
  const origin = status?.connection?.origin;

  const connect = async () => {
    setBusy('connect'); setError(null); setDone(null);
    try { const r = await api.connect(code); setDone(r.origin); setCode(''); setAnother(false); } catch (e) { setError((e as Error).message); }
    finally { setBusy(null); await onChanged(); }
  };
  const disconnect = async () => {
    setBusy('disconnect'); setError(null); setDone(null);
    try { await api.disconnect(); } catch (e) { setError((e as Error).message); } finally { setBusy(null); await onChanged(); }
  };

  const form = (
    <form className="inline-form" onSubmit={e => { e.preventDefault(); if (code.trim()) void connect(); }}>
      <textarea id="code" className="text-area" aria-label="PC connection code" placeholder="pygg-sync:1:…" spellCheck={false} autoComplete="off" value={code} onChange={e => setCode(e.target.value)} />
      <button className="button primary" type="submit" disabled={!!busy || !code.trim()}>{busy === 'connect' ? <Spinner /> : <Link2 size={15} aria-hidden />}Connect</button>
    </form>
  );

  return (
    <div className="page">
      <div className="page-head"><h1>Phone</h1></div>
      {status?.connection?.error && <Note tone="error">{status.connection.error}</Note>}
      {error && <Note tone="error">{error}</Note>}
      {done && <Note tone="ok">Connected to {done}. Your phone sees this PC within 30 seconds.</Note>}

      {origin ? (
        <div className="card">
          <div style={{ display: 'flex', alignItems: 'center', gap: 12, flexWrap: 'wrap' }}>
            <div style={{ flex: 1, minWidth: 0 }}>
              <div className="mono selectable" style={{ fontSize: 14, fontWeight: 600 }}>{origin}</div>
              <div className="meta" style={{ marginTop: 4 }}><span className="st run">Connected</span> · open Pygg Sync on your phone to follow your AI agents</div>
            </div>
            <button className="button small" disabled={!!busy} onClick={() => setAnother(v => !v)}>Use another code</button>
            <button className="button small danger" disabled={!!busy} onClick={disconnect}>{busy === 'disconnect' ? <Spinner /> : null}Disconnect</button>
          </div>
          {another && <>{form}<p className="footnote">The new code replaces this connection once it works.</p></>}
        </div>
      ) : (<>
        <div className="card" style={{ display: 'flex', gap: 18, alignItems: 'center' }}>
          <img src={mobile} alt="" width={88} height={88} />
          <div><div style={{ fontSize: 17, fontWeight: 800 }}>Connect this PC to your Pygg Sync server</div>
            <p className="meta" style={{ marginTop: 6 }}>Then the Pygg Sync app on your phone shows these sessions, asks you to approve, and can start tasks.</p></div>
        </div>
        <div className="list" style={{ marginTop: 10 }}>
          <div className="step now"><span className="num">1</span><div className="body"><div className="title">Get a PC connection code</div>
            <div className="sub">Ask whoever runs your Pygg Sync server. It starts with <code>pygg-sync:1:</code>, works once and expires after 5 minutes.</div></div></div>
          <div className="step now" style={{ alignItems: 'flex-start' }}><span className="num">2</span><div className="body"><div className="title">Paste it here</div>{form}</div></div>
        </div>
        <p className="footnote">Run the server yourself? <code className="selectable">npm run pairing:admin -- device https://your-server</code>. The code is swapped once for this PC's own key, kept in Windows Credential Manager.</p>
      </>)}

      {origin && <TrustedPhones />}
      {origin && <AlwaysAllowed />}
      <Sharing />
    </div>
  );
}

/** Everything this PC sends to the phone besides session status, in one place. */
function Sharing() {
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [conv, setConv] = useState<boolean | null>(null);
  const [projects, setProjects] = useState<boolean | null>(null);
  const [usage, setUsage] = useState<{ enabled: boolean; active: boolean } | null>(null);
  const [codex, setCodex] = useState<{ sample: Record<string, any>; shared: boolean } | null>(null);
  useEffect(() => {
    api.conversationsShare().then(v => setConv(v.enabled)).catch(() => setConv(null));
    api.projectsShare().then(v => setProjects(v.enabled)).catch(() => setProjects(null));
    api.usageShare().then(setUsage).catch(() => setUsage(null));
  }, []);
  const run = async (key: string, fn: () => Promise<void>) => {
    setBusy(key); setError(null);
    try { await fn(); } catch (e) { setError((e as Error).message); } finally { setBusy(null); }
  };
  return <>
    <div className="section"><h2>What your phone can see</h2></div>
    {error && <Note tone="error">{error}</Note>}
    <div className="list">
      {conv !== null && <div className="row"><span className="icon"><MessageSquare size={16} aria-hidden /></span>
        <div className="body"><div className="title">Conversations</div><div className="sub">Start of the agent's last reply on each session; the chat (last 30 messages, secrets hidden) only when you open a session on your phone.</div></div>
        <Switch label="Share conversations" checked={conv} disabled={!!busy} onChange={v => void run('conv', async () => setConv((await api.setConversationsShare(v)).enabled))} /></div>}
      {projects !== null && <div className="row"><span className="icon"><GitBranch size={16} aria-hidden /></span>
        <div className="body"><div className="title">Project status</div><div className="sub">Branch, changed files and the latest test or build per project. Code is sent only when you open a file's diff on your phone.</div></div>
        <Switch label="Share project status" checked={projects} disabled={!!busy} onChange={v => void run('projects', async () => setProjects((await api.setProjectsShare(v)).enabled))} /></div>}
      {usage && <div className="row"><span className="icon"><Gauge size={16} aria-hidden /></span>
        <div className="body"><div className="title">Claude usage</div><div className="sub">5-hour and weekly limits, read every 5 minutes with this PC's Claude Code sign-in (also when you use Claude Code in the desktop app). The sign-in never leaves this PC.</div></div>
        <Switch label="Share Claude usage" checked={usage.enabled} disabled={!!busy} onChange={v => void run('usage', async () => setUsage(await api.setUsageShare(v)))} /></div>}
      <div className="row"><span className="icon"><Gauge size={16} aria-hidden /></span>
        <div className="body"><div className="title">Other agents' usage</div><div className="sub">Codex, Kiro and Cursor limits are read on this PC every 5 minutes while you use them. Only percentages and reset times are shared. Read Codex now to check it.</div></div>
        <div className="end">
          {codex && <button className="button small" disabled={!!busy} onClick={() => void run('clear', async () => { await api.clearQuota().catch(() => {}); setCodex(null); })}>Clear</button>}
          <button className="button small" disabled={!!busy} onClick={() => void run('codex', async () => { const r = await api.codexUsage(); if (r) setCodex(r); })}>{busy === 'codex' ? <Spinner /> : null}Read Codex now…</button>
        </div></div>
    </div>
    {codex && <><CodeBlock label="Codex usage" code={JSON.stringify(codex.sample, null, 2)} />
      <p className="footnote">{codex.shared ? 'Shared with your phone for 15 minutes.' : 'Not shared: the Pygg Sync service is not running.'}</p></>}
  </>;
}

/** Face-to-face pairing (docs/51 §3): the phone scans a QR shown here, then you confirm the
 *  fingerprint on both screens. Only phones added here can sign commands for this PC. */
const AGENTS: Record<string, string> = { 'claude-code': 'Claude Code', codex: 'Codex', cursor: 'Cursor', 'qwen-code': 'Qwen Code', kiro: 'Kiro' };
/** "Always allow" rules picked on the phone for a project; they apply only while you are away. */
function AlwaysAllowed() {
  const [list, setList] = useState<RulesList | null>(null);
  const [error, setError] = useState<string | null>(null);
  const load = async (f: () => Promise<RulesList>) => { try { setList(await f()); setError(null); } catch (e) { setError((e as Error).message); } };
  useEffect(() => { void load(api.rulesList); }, []);
  if (!list) return error ? <div className="card" style={{ marginTop: 16 }}><Note tone="warn">{error}</Note></div> : null;
  const folder = (p: string) => p.split(/[\\/]/).filter(Boolean).pop() ?? p;
  return (
    <div className="card" style={{ marginTop: 16 }}>
      <div className="title"><ShieldCheck size={14} aria-hidden /> Always allowed from your phone</div>
      <p className="meta" style={{ marginTop: 4 }}>When you choose "Always allow" on the phone for a project, matching requests are approved without asking while you are away. Requests on this PC still show the agent's own dialog. Rules for "this session" end with the session.</p>
      {list.tampered && <Note tone="warn">The rule list was changed outside Pygg Sync and is ignored.</Note>}
      {error && <Note tone="warn">{error}</Note>}
      {list.rules.length === 0 ? <p className="meta" style={{ marginTop: 8 }}>No rules yet.</p> : <div className="list" style={{ marginTop: 8 }}>
        {list.rules.map(r => <div key={r.id} className="step" style={{ alignItems: 'center' }}>
          <div className="body"><div className="title mono">{r.label}</div><div className="sub">{AGENTS[r.provider] ?? r.provider} · {folder(r.target)} · added {new Date(r.createdAt).toLocaleDateString()}</div></div>
          <button className="button small danger" onClick={() => void load(() => api.rulesRemove(r.id))}>Remove</button>
        </div>)}
      </div>}
    </div>
  );
}

function TrustedPhones() {
  const [st, setSt] = useState<E2eeStatus | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [qr, setQr] = useState<string | null>(null);
  // Each QR lives 5 minutes; while this screen is open a new one replaces it (up to 3 times).
  const [expiresAt, setExpiresAt] = useState(0);
  const [refreshes, setRefreshes] = useState(0);
  const [nowMs, setNowMs] = useState(Date.now());
  const [svg, setSvg] = useState<string>('');
  const [busy, setBusy] = useState(false);
  const [removing, setRemoving] = useState<string | null>(null);
  const [info, setInfo] = useState<string | null>(null);
  // The QR could not include a one-time server login (offline, or too many codes in 5 minutes):
  // only a phone already signed in to this server can use it.
  const [noRelay, setNoRelay] = useState(false);
  const load = async () => { try { setSt(await api.e2eeStatus()); } catch (e) { setError((e as Error).message); } };
  useEffect(() => { void load(); }, []);
  useEffect(() => {
    if (qr) return; // the QR effect below polls faster while a code is on screen
    const timer = setInterval(async () => {
      try { const r = await api.e2eePoll(); setSt(r.status); if (r.refused.length) setError(r.refused[r.refused.length - 1]); else if (r.waiting > 0) setError(null); } catch { /* offline: try again */ }
    }, 4000);
    return () => clearInterval(timer);
  }, [qr]);
  useEffect(() => {
    if (!qr) { setSvg(''); return; }
    void QRCode.toString(qr, { type: 'svg', errorCorrectionLevel: 'M', margin: 1 }).then(setSvg);
    // Check the relay mailbox while the QR is on screen (it expires after 5 minutes).
    const until = expiresAt || Date.now() + 5 * 60_000;
    const timer = setInterval(async () => {
      setNowMs(Date.now());
      if (Date.now() > until - 2000) {
        if (refreshes < 3) { setRefreshes(r => r + 1); void api.e2eeOffer().then(o => { setExpiresAt(Date.now() + 5 * 60_000); setQr(o.qr); setNoRelay(o.relay === false); }).catch(() => setQr(null)); }
        else setQr(null);
        return;
      }
      try { const r = await api.e2eePoll(); setSt(r.status); if (r.refused.length) setError(r.refused[r.refused.length - 1]); else if (r.waiting > 0) setError(null); if (r.waiting > 0) setQr(null); } catch (e) { setError((e as Error).message); }
    }, 2000);
    return () => clearInterval(timer);
  }, [qr]);
  const act = async (f: () => Promise<E2eeStatus>) => { setBusy(true); setError(null); setInfo(null); try { setSt(await f()); } catch (e) { setError((e as Error).message); } finally { setBusy(false); } };
  const showQr = async () => { setError(null); setInfo(null); setRefreshes(0); try { const o = await api.e2eeOffer(); setExpiresAt(Date.now() + 5 * 60_000); setQr(o.qr); setNoRelay(o.relay === false); } catch (e) { setError((e as Error).message); } };
  const left = Math.max(0, Math.round((expiresAt - nowMs) / 1000));

  return (
    <div className="card" style={{ marginTop: 14 }}>
      <div style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
        <ShieldCheck size={18} aria-hidden />
        <div style={{ flex: 1 }}><div style={{ fontWeight: 700 }}>Trusted phones</div>
          <div className="meta">Pair face to face: only these phones will be able to approve or start work on this PC.</div></div>
        {!qr && <button className="button small primary" disabled={busy || st?.tampered} onClick={showQr}><QrCode size={14} aria-hidden />Add a phone</button>}
      </div>
      {error && <Note tone="error">{error}</Note>}
      {info && <Note tone="ok">{info}</Note>}
      {st?.tampered && <Note tone="error">The trusted-phone list on this PC was changed outside Pygg Sync. Remote actions stay off until you start over and pair your phones again.
        <div style={{ marginTop: 8 }}><button className="button small danger" disabled={busy} onClick={() => act(api.e2eeReset)}>Start over</button></div></Note>}
      {qr && noRelay && <Note tone="warn">This QR can't sign a new phone in to your server (the server didn't answer, or too many codes were made in the last 5 minutes). A phone already connected to this server can still scan it; for a new phone, wait a few minutes and show a new QR.</Note>}
      {qr && <div style={{ display: 'flex', gap: 16, alignItems: 'center', marginTop: 12 }}>
        <div aria-label="Pairing QR code" style={{ width: 196, height: 196, background: '#fff', borderRadius: 8, padding: 6 }} dangerouslySetInnerHTML={{ __html: svg }} />
        <div style={{ flex: 1 }}>
          <div className="title">Scan with the Pygg Sync app</div>
          <div className="meta" style={{ marginTop: 4 }}>Open Pygg Sync on the phone and scan this code (Settings → <b>Scan pairing QR</b>, or the pairing card on Home). A new phone connects to your server and pairs in one step. It works once and expires in 5 minutes; do not share or screenshot it.</div>
          <div className="meta" style={{ marginTop: 8 }}>Waiting for your phone… <Spinner /> <span className="mono">{Math.floor(left / 60)}:{String(left % 60).padStart(2, '0')}</span>{refreshes > 0 ? ' · new code' : ''}</div>
          <button className="button small" style={{ marginTop: 8 }} onClick={() => setQr(null)}><X size={13} aria-hidden />Cancel</button>
        </div>
      </div>}
      {st?.candidates.map(c => <div key={c.id} className="card" style={{ marginTop: 12, borderColor: 'var(--accent, #c93)' }}>
        <div className="title"><Smartphone size={14} aria-hidden /> Add “{c.name}”?</div>
        <div className="meta" style={{ marginTop: 4 }}>Check that your phone shows this same number:</div>
        <div className="mono selectable" style={{ fontSize: 18, fontWeight: 700, letterSpacing: 1, marginTop: 6 }}>{c.fingerprint}</div>
        <div style={{ display: 'flex', gap: 8, marginTop: 10 }}>
          <button className="button small primary" disabled={busy} onClick={() => act(() => api.e2eeConfirm(c.id, true))}>It matches, add</button>
          <button className="button small" disabled={busy} onClick={() => act(() => api.e2eeConfirm(c.id, false))}>Decline</button>
        </div>
      </div>)}
      {st && st.phones.length > 0 && <div className="list" style={{ marginTop: 12 }}>
        {st.phones.map(p => <div key={p.id} className="step" style={{ alignItems: 'center' }}>
          <Smartphone size={16} aria-hidden />
          <div className="body"><div className="title">{p.name}</div><div className="sub mono">{p.fingerprint} · added {new Date(p.addedAt).toLocaleDateString()}</div></div>
          {removing !== p.id ? <button className="button small danger" disabled={busy} onClick={() => setRemoving(p.id)}>Remove</button> : <div style={{ display: 'flex', gap: 6, alignItems: 'center' }}>
          <span className="meta">Sign out {p.name}?</span>
          <button className="button small" disabled={busy} onClick={() => setRemoving(null)}>Cancel</button>
          <button className="button small danger" disabled={busy} onClick={async () => {
            setBusy(true); setError(null); setInfo(null); setRemoving(null);
            try { const r = await api.e2eeForget(p.id); setSt(r); setInfo(r.signedOut ? `${p.name} was removed, signed out and notified.` : `${p.name} was removed from this PC. Its server login was not created here, so ask your server's administrator to revoke it.`); }
            catch (e) { setError((e as Error).message); } finally { setBusy(false); }
          }}>Remove</button></div>}
        </div>)}
      </div>}
      {st && <p className="footnote">This PC's fingerprint: <span className="mono selectable">{st.fingerprint}</span>{st.required && st.phones.length === 0 ? ' · no trusted phone: remote approvals and Run from the phone stay off.' : ''}</p>}
    </div>
  );
}
