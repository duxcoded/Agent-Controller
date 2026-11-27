import { ShieldCheck, Wrench } from 'lucide-react';
import type { Status } from '../api';
import type { SetupFlow } from '../App';
import { AgentChip, Note, Spinner, agentState } from '../ui';

/** Result of the last "Set up this PC": per-agent failures stay visible next to the action. */
export function SetupOutcome({ setup }: { setup: SetupFlow }) {
  if (setup.error) return <Note tone="error">{setup.error}</Note>;
  const r = setup.result;
  if (!r) return null;
  const failed = r.agents.filter(a => a.state === 'error');
  if (failed.length) {
    return <Note tone="error">{failed.map(a => <div key={a.provider}><strong>{a.name}:</strong> {a.error}</div>)}
      <div>Other agents were set up normally. Close the app named above and try again.</div></Note>;
  }
  return <Note tone="ok">Setup complete.{r.agentStarted === true ? ' The Pygg Sync service is running.' : typeof r.agentStarted === 'string' ? ` ${r.agentStarted}` : ''}</Note>;
}

export function Agents({ status, setup }: { status: Status | null; setup: SetupFlow }) {
  if (!status) return <div className="page"><div className="page-head"><h1>AI agents</h1></div><Spinner label="Looking for AI agents on this PC" /></div>;
  const automatic = status.agents.filter(a => a.automatic);
  const shown = automatic.filter(a => a.detected || a.state === 'installed');
  const missing = automatic.filter(a => !a.detected && a.state !== 'installed');
  const manual = status.agents.filter(a => !a.automatic && a.detected);
  const pending = automatic.filter(a => a.detected && a.state !== 'installed');
  const canSetup = pending.length > 0;

  return (
    <div className="page">
      <div className="page-head"><h1>AI agents</h1>
        {canSetup && <button className="button primary" disabled={setup.busy || !status.runtimeReady} onClick={setup.open}>
          {setup.busy ? <Spinner /> : null}{status.monitoring ? 'Finish setup' : 'Set up this PC'}</button>}
      </div>
      {!status.runtimeReady && <Note tone="error">Pygg Sync's program files are missing. Reinstall the app.</Note>}
      {status.monitoring && canSetup && <Note tone="warn">{pending.map(a => a.name).join(', ')} {pending.length === 1 ? "isn't" : "aren't"} reporting yet.
        <strong> Finish setup</strong> adds the hook; agents already connected keep reporting.</Note>}
      <SetupOutcome setup={setup} />

      <div className="list" style={{ marginTop: 12 }}>
        {shown.length === 0 && <div className="row"><div className="body"><div className="title">No supported AI agent found</div>
          <div className="sub">Install one of the agents below, then come back here.</div></div></div>}
        {shown.map(a => (
          <div className="row" key={a.provider}>
            <div className="body"><div className="title"><AgentChip provider={a.provider} /></div><div className="sub">{a.state === 'installed' ? 'Reports to Pygg Sync automatically' : 'Found on this PC'}{a.error ? ` · ${a.error}` : ''}</div></div>
            <div className="end">{agentState(a.state, a.detected)}</div>
          </div>
        ))}
        {manual.map(a => (
          <div className="row" key={a.provider}>
            <span className="icon"><Wrench size={16} aria-hidden /></span>
            <div className="body"><div className="title">{a.name}</div><div className="sub">No automatic setup yet · Settings › Manual setup</div></div>
            <div className="end">{agentState(a.state, a.detected)}</div>
          </div>
        ))}
      </div>
      {missing.length > 0 && <>
        <div className="label-caps">Also supported · not installed on this PC</div>
        <p className="footnote" style={{ marginTop: 0 }}>{missing.map(a => a.name).join(', ')}. Install one, then press {status.monitoring ? 'Finish setup' : 'Set up this PC'}.</p>
      </>}
      <p className="foot"><ShieldCheck size={14} aria-hidden />The hooks only report activity and always let your agent continue. Remove them any time in Settings.</p>
    </div>
  );
}
