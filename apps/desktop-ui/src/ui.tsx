import { useEffect, useRef, useState, type ReactNode } from 'react';
import { AlertTriangle, Check, CheckCircle2, Copy, Info, Loader2 } from 'lucide-react';
import type { AgentState } from './api';
import { PROVIDER_NAMES } from './names';

export function Switch({ checked, onChange, label, disabled, large }: { checked: boolean; onChange: (v: boolean) => void; label: string; disabled?: boolean; large?: boolean }) {
  return (
    <label className={`switch ${large ? 'large' : ''}`}>
      <input type="checkbox" role="switch" aria-label={label} checked={checked} disabled={disabled} onChange={e => onChange(e.target.checked)} />
      <span />
    </label>
  );
}

export function Spinner({ label }: { label?: string }) {
  return <span className="spinner" role="status"><Loader2 size={14} className="spin" aria-hidden />{label}</span>;
}

export function Note({ tone, children }: { tone: 'error' | 'ok' | 'warn' | 'plain'; children: ReactNode }) {
  const Icon = tone === 'ok' ? CheckCircle2 : tone === 'plain' ? Info : AlertTriangle;
  return <div className={`note ${tone}`} role={tone === 'error' ? 'alert' : 'status'}><Icon size={16} aria-hidden /><div style={{ flex: 1 }}>{children}</div></div>;
}

export function CopyButton({ text, label = 'Copy' }: { text: string; label?: string }) {
  const [done, setDone] = useState(false);
  return (
    <button className="button small" onClick={async () => { try { await navigator.clipboard.writeText(text); setDone(true); setTimeout(() => setDone(false), 1500); } catch { /* clipboard unavailable */ } }}>
      {done ? <Check size={13} aria-hidden /> : <Copy size={13} aria-hidden />}{done ? 'Copied' : label}
    </button>
  );
}

export function CodeBlock({ code, label }: { code: string; label: string }) {
  return <div className="code-block" aria-label={label}><pre>{code}</pre><CopyButton text={code} /></div>;
}

export function Sheet({ title, subtitle, onClose, children, actions }: { title: string; subtitle?: string; onClose: () => void; children: ReactNode; actions: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    ref.current?.focus();
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape') onClose(); };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [onClose]);
  return (
    <div className="sheet-backdrop" onMouseDown={e => { if (e.target === e.currentTarget) onClose(); }}>
      <div className="sheet" role="dialog" aria-modal="true" aria-label={title} tabIndex={-1} ref={ref}>
        <h2>{title}</h2>{subtitle && <p className="subtitle">{subtitle}</p>}
        {children}
        <div className="actions">{actions}</div>
      </div>
    </div>
  );
}

/** Small agent label, as on the phone: coloured initial + name. */
// Official agent logos (assets/agents, see apps/mobile/assets/agents/README.md).
const LOGOS = import.meta.glob('./assets/agents/*.svg', { query: '?raw', import: 'default', eager: true }) as Record<string, string>;
const LOGO_FILE: Record<string, string> = { droid: 'factory-droid', 'factory-droid': 'factory-droid', qwen: 'qwen-code', kilo: 'kilo-code', copilot: 'github-copilot' };
export function AgentLogo({ provider, size = 16 }: { provider: string; size?: number }) {
  const svg = LOGOS[`./assets/agents/${LOGO_FILE[provider] ?? provider}.svg`];
  if (!svg) {
    const name = PROVIDER_NAMES[provider] ?? provider;
    return <i className="logo initial" style={{ width: size, height: size }} aria-hidden>{name.slice(0, 1).toUpperCase()}</i>;
  }
  return <i className="logo" style={{ width: size, height: size }} aria-hidden dangerouslySetInnerHTML={{ __html: svg }} />;
}
export function AgentChip({ provider }: { provider: string }) {
  const name = PROVIDER_NAMES[provider] ?? provider;
  return <span className={`chip ${provider}`}><AgentLogo provider={provider} size={14} />{name}</span>;
}

/** A section title row: heading on the left, quiet detail on the right. */
export function Section({ title, detail }: { title: string; detail?: ReactNode }) {
  return <div className="section"><h2>{title}</h2>{detail && <small>{detail}</small>}</div>;
}

/** How an AI agent's connection reads to a person. One word, one colour. */
export function agentState(state: AgentState, detected: boolean) {
  switch (state) {
    case 'installed': return <span className="st run">Connected</span>;
    case 'outdated': return <span className="st wait">Needs update</span>;
    case 'attention': case 'error': return <span className="st fail">Needs attention</span>;
    case 'manual': return <span className="st idle">Manual setup</span>;
    case 'not_detected': return <span className="st idle">Not found</span>;
    default: return detected ? <span className="st wait">Not connected yet</span> : <span className="st idle">Not found</span>;
  }
}
