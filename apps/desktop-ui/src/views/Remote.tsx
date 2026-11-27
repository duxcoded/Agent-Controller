import { useEffect, useState } from 'react';
import { Folder, FolderPlus } from 'lucide-react';
import { api, type RemoteControl } from '../api';
import { Note, Spinner, Switch } from '../ui';

/** Remote control: let the paired phone run Claude Code on this PC, only in the folders listed here. */
export function Remote({ onChanged }: { onChanged: () => Promise<void> }) {
  const [rc, setRc] = useState<RemoteControl | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => { api.control().then(setRc).catch(e => setError((e as Error).message)); }, []);
  const run = async (key: string, fn: () => Promise<RemoteControl>) => {
    setBusy(key); setError(null);
    try { setRc(await fn()); } catch (e) { setError((e as Error).message); } finally { setBusy(null); void onChanged(); }
  };
  const head = <div className="page-head"><h1>Remote control</h1></div>;
  if (!rc) return <div className="page">{head}{error ? <Note tone="error">{error}</Note> : <Spinner />}</div>;
  const on = rc.enabled;

  return (
    <div className="page">
      {head}
      <div className="card" style={{ display: 'flex', alignItems: 'center', gap: 16 }}>
        <div style={{ flex: 1 }}>
          <div style={{ fontSize: 15.5, fontWeight: 700 }}>Let my phone start Claude Code on this PC</div>
          <p className="meta" style={{ marginTop: 4 }}>Start tasks, send follow-ups and stop them, only in the folders below. Permission prompts still need your approval on the phone.</p>
        </div>
        <Switch large checked={on} disabled={!!busy} label="Remote control" onChange={v => void run('toggle', () => api.controlSetEnabled(v))} />
      </div>

      {error && <Note tone="error">{error}</Note>}
      {!rc.claudeFound && <Note tone="warn">Claude Code CLI was not found on this PC (PATH or ~/.local/bin). Tasks from the phone will fail until it is installed.</Note>}
      <Note tone={on ? 'warn' : 'plain'}>{on ? '' : 'When on: '}Anyone holding your paired phone can run Claude Code here with your Windows account and your Claude permission rules.
        Prompts and Claude's last reply pass through your server without end-to-end encryption.</Note>

      <div className="section" style={{ display: 'flex', alignItems: 'center', gap: 10 }}>
        <h2>Folders</h2><small>{rc.workspaces.length} of 20</small>
        <button className="button primary" style={{ marginLeft: 'auto' }} disabled={!!busy || rc.workspaces.length >= 20} onClick={() => void run('add', api.controlAddFolder)}>
          {busy === 'add' ? <Spinner /> : <FolderPlus size={16} aria-hidden />}Add folder…</button>
      </div>
      <div className="list">
        {rc.workspaces.length === 0 && <div className="row" style={{ flexDirection: 'column', alignItems: 'flex-start', gap: 10, padding: 18 }}>
          <div className="sub" style={{ marginTop: 0 }}>No folders yet. Add a project folder to use it from your phone.</div>
          <button className="button primary" disabled={!!busy} onClick={() => void run('add', api.controlAddFolder)}>
            {busy === 'add' ? <Spinner /> : <FolderPlus size={16} aria-hidden />}Add your first folder…</button>
        </div>}
        {rc.workspaces.map(w => (
          <div className="row" key={w.id}>
            <span className="icon"><Folder size={16} aria-hidden /></span>
            <div className="body"><div className="title">{w.name}</div><div className="sub mono selectable">{w.path}</div></div>
            <button className="button small danger" disabled={!!busy} onClick={() => void run('rm' + w.id, () => api.controlRemoveFolder(w.id))}>
              {busy === 'rm' + w.id ? <Spinner /> : null}Remove</button>
          </div>
        ))}
        <div className="row">
          <span className="meta">Only an id and the folder name go to your phone; the path stays on this PC. Removing a folder stops new prompts there right away.</span>
        </div>
        <div className="row soft">
          <div className="body"><div className="title">Allow finished sessions in any folder</div>
            <div className="sub">{!on ? 'Turn on Remote control first. ' : ''}{rc.continueAny
              ? 'Your phone can send the next prompt to any finished Claude Code session on this PC, in any folder.'
              : 'Your phone can send the next prompt only to finished Claude Code sessions inside the folders above.'}</div></div>
          <Switch label="Allow finished sessions in any folder" checked={!!rc.continueAny} disabled={!!busy || !on}
            onChange={v => void run('any', () => api.controlSetContinueAny(v))} />
        </div>
      </div>
      <p className="footnote">The phone continues the same session (same history) with Claude Code's own resume. A Claude Desktop or terminal window that already shows the session will not display the new turn until you reopen it. Don't type in both places at once.</p>
    </div>
  );
}
