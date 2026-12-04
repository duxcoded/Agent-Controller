// Remote control (FR-03): the phone asks a PC to run Claude Code headless ("managed" sessions) in a
// folder the user allowed on that PC. The relay only ever carries ids and prompt text; folder paths,
// CLI flags and shell commands never leave the PC. Everything is bounded and exact.
export const COMMAND_TTL_MS = 120000;
export const MAX_PROMPT = 4000;
export const MAX_LAST_MESSAGE = 3000;
export const MAX_WORKSPACES = 20;
export const MAX_MANAGED = 4;
export const MAX_RESULTS = 16;
export const MANAGED_STATES = Object.freeze(['starting', 'running', 'waiting_approval', 'idle', 'failed', 'interrupted']);
export const COMMAND_ERRORS = Object.freeze(['disabled', 'unknown_workspace', 'unknown_session', 'unknown_task', 'busy', 'limit', 'expired', 'failed', 'not_allowed']);
export const TASK_STATES = Object.freeze(['queued', 'running', 'done', 'failed', 'interrupted', 'cancelled']);
export const PAUSE_REASONS = Object.freeze(['failed', 'interrupted', 'agent_restarted', 'rate_limited', 'user']);
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const KEY = /^[0-9a-f]{64}$/;
const WORKSPACE = /^[a-z0-9-]{1,64}$/;
const TOOL = /^[A-Za-z0-9_.:-]{1,64}$/;
const PROJECT = /^[0-9a-f]{16}$/;
export const MAX_DIFF = 24 * 1024;
function validFile(f) { return typeof f === 'string' && line(f, 200) && !f.startsWith('/') && !f.split('/').includes('..'); }
const object = v => v !== null && typeof v === 'object' && !Array.isArray(v);
const exact = (v, keys) => object(v) && Object.keys(v).length === keys.length && keys.every(k => Object.hasOwn(v, k));
const time = v => Number.isSafeInteger(v) && v >= 0;
function fail() { throw new Error('invalid_control'); }
/** Multi-line text: no control characters except newline and tab. */
function body(s, max, min) {
  if (typeof s !== 'string' || s.length < min || s.length > max) return false;
  for (let i = 0; i < s.length; i++) { const c = s.charCodeAt(i); if ((c < 32 && c !== 10 && c !== 9 && c !== 13) || c === 127) return false; }
  return true;
}
function line(s, max) {
  if (typeof s !== 'string' || s.length < 1 || s.length > max) return false;
  for (let i = 0; i < s.length; i++) { const c = s.charCodeAt(i); if (c < 32 || c === 127) return false; }
  return true;
}
export const validPrompt = s => body(s, MAX_PROMPT, 1) && s.trim().length > 0;

/** End-to-end signed command (docs/51 step 3): the relay checks shape and size only; the PC
 *  verifies the phone's signature and decrypts `ct`. */
export const SIGNED_TYPES = Object.freeze(['start', 'prompt', 'stop', 'enqueue', 'cancel', 'move', 'pause', 'resume', 'diff', 'transcript', 'continue', 'decide', 'away', 'desk.open', 'desk.close']);
/** Remote desktop (docs/remote-desktop/10): these need the PC's Remote Desktop switch, not Remote control. */
export const DESK_TYPES = Object.freeze(['desk.open', 'desk.close']);
const B64URL = /^[A-Za-z0-9_-]+$/;
export function parseSignedCommand(v) {
  const keys = ['deviceId', 'commandId', 'type', 'createdAt', 'expires', 'viewer', 'ct', 'sig'];
  if (!exact(v, keys) || !UUID.test(String(v.deviceId)) || !UUID.test(String(v.commandId)) || !SIGNED_TYPES.includes(v.type)) fail();
  if (!time(v.createdAt) || !time(v.expires) || v.expires <= v.createdAt || v.expires - v.createdAt > COMMAND_TTL_MS + 30000) fail();
  if (typeof v.viewer !== 'string' || !/^[0-9a-f]{64}$/.test(v.viewer)) fail();
  if (typeof v.ct !== 'string' || v.ct.length < 40 || v.ct.length > 22000 || !B64URL.test(v.ct)) fail();
  if (typeof v.sig !== 'string' || v.sig.length !== 86 || !B64URL.test(v.sig)) fail();
  const out = {}; for (const k of keys) out[k] = v[k]; out.signed = true; return out;
}
/** Phone -> relay. */
export function parseCommandRequest(v) {
  if (!object(v)) fail();
  if (Object.hasOwn(v, 'sig')) return parseSignedCommand(v);
  const keys = v.type === 'start' ? ['deviceId', 'commandId', 'type', 'workspaceId', 'prompt', ...(object(v) && Object.hasOwn(v, 'agent') ? ['agent'] : [])]
    : v.type === 'prompt' ? ['deviceId', 'commandId', 'type', 'managedId', 'prompt']
    : v.type === 'stop' ? ['deviceId', 'commandId', 'type', 'managedId']
    : v.type === 'enqueue' ? ['deviceId', 'commandId', 'type', 'workspaceId', 'prompt']
    : v.type === 'cancel' ? ['deviceId', 'commandId', 'type', 'taskId']
    : v.type === 'move' ? ['deviceId', 'commandId', 'type', 'taskId', 'position']
    : v.type === 'pause' || v.type === 'resume' ? ['deviceId', 'commandId', 'type', 'workspaceId']
    : v.type === 'diff' ? ['deviceId', 'commandId', 'type', 'projectId', 'file']
    : v.type === 'transcript' ? ['deviceId', 'commandId', 'type', 'sessionKey']
    : v.type === 'continue' ? ['deviceId', 'commandId', 'type', 'sessionKey', 'prompt'] : fail();
  if (!exact(v, keys) || !UUID.test(String(v.deviceId)) || !UUID.test(String(v.commandId))) fail();
  if (Object.hasOwn(v, 'workspaceId') && (typeof v.workspaceId !== 'string' || !WORKSPACE.test(v.workspaceId))) fail();
  if (Object.hasOwn(v, 'managedId') && (typeof v.managedId !== 'string' || !UUID.test(v.managedId))) fail();
  if (Object.hasOwn(v, 'prompt') && !validPrompt(v.prompt)) fail();
  if (Object.hasOwn(v, 'taskId') && (typeof v.taskId !== 'string' || !UUID.test(v.taskId))) fail();
  if (Object.hasOwn(v, 'projectId') && (typeof v.projectId !== 'string' || !PROJECT.test(v.projectId))) fail();
  if (Object.hasOwn(v, 'file') && !validFile(v.file)) fail();
  if (Object.hasOwn(v, 'sessionKey') && (typeof v.sessionKey !== 'string' || !KEY.test(v.sessionKey))) fail();
  if (Object.hasOwn(v, 'position') && !(Number.isSafeInteger(v.position) && v.position >= 0 && v.position < 20)) fail();
  if (Object.hasOwn(v, 'agent') && !RUN_AGENTS.includes(v.agent)) fail();
  const out = {}; for (const k of keys) out[k] = v[k]; return out;
}
export function parseWorkspaces(v) {
  if (!Array.isArray(v) || v.length > MAX_WORKSPACES) fail();
  const seen = new Set();
  return v.map(w => {
    if (!exact(w, ['id', 'name']) || typeof w.id !== 'string' || !WORKSPACE.test(w.id) || !line(w.name, 64) || seen.has(w.id)) fail();
    seen.add(w.id); return { id: w.id, name: w.name };
  });
}
/** Agents a phone can start (native/agent/src/control.rs RUN_AGENTS); Claude Code when absent. */
export const RUN_AGENTS = Object.freeze(['claude-code', 'codex']);
export function parseManaged(v) {
  if (!Array.isArray(v) || v.length > MAX_MANAGED) fail();
  const seen = new Set();
  return v.map(m => {
    const agent = object(m) && Object.hasOwn(m, 'agent');
    if (!exact(m, ['managedId', 'workspaceId', 'sessionKey', 'status', 'activity', 'lastMessage', 'startedAt', 'updatedAt', ...(agent ? ['agent'] : [])])) fail();
    if (agent && !RUN_AGENTS.includes(m.agent)) fail();
    if (!UUID.test(String(m.managedId)) || seen.has(m.managedId) || typeof m.workspaceId !== 'string' || !WORKSPACE.test(m.workspaceId)) fail();
    if (m.sessionKey !== null && (typeof m.sessionKey !== 'string' || !KEY.test(m.sessionKey))) fail();
    if (!MANAGED_STATES.includes(m.status) || (m.activity !== null && (typeof m.activity !== 'string' || !TOOL.test(m.activity)))) fail();
    if (!body(m.lastMessage, MAX_LAST_MESSAGE, 0) || !time(m.startedAt) || !time(m.updatedAt)) fail();
    seen.add(m.managedId);
    return { managedId: m.managedId, workspaceId: m.workspaceId, sessionKey: m.sessionKey, status: m.status, activity: m.activity, lastMessage: m.lastMessage, startedAt: m.startedAt, updatedAt: m.updatedAt, ...(agent ? { agent: m.agent } : {}) };
  });
}
export function parseCommandResults(v) {
  if (!Array.isArray(v) || v.length > MAX_RESULTS) fail();
  return v.map(r => {
    const keys = ['commandId', 'ok', ...(object(r) && Object.hasOwn(r, 'error') ? ['error'] : []), ...(object(r) && Object.hasOwn(r, 'managedId') ? ['managedId'] : [])];
    if (!exact(r, keys) || !UUID.test(String(r.commandId)) || typeof r.ok !== 'boolean') fail();
    if (Object.hasOwn(r, 'error') && (r.ok || !COMMAND_ERRORS.includes(r.error))) fail();
    if (Object.hasOwn(r, 'managedId') && !UUID.test(String(r.managedId))) fail();
    return { commandId: r.commandId, ok: r.ok, ...(r.error ? { error: r.error } : {}), ...(r.managedId ? { managedId: r.managedId } : {}) };
  });
}
/** Task queues per folder (M5). Previews are short and redacted on the PC. */
export function parseQueues(v) {
  if (!Array.isArray(v) || v.length > MAX_WORKSPACES) fail();
  const seen = new Set();
  return v.map(q => {
    if (!exact(q, ['workspaceId', 'paused', 'reason', 'resumeAt', 'tasks']) || typeof q.workspaceId !== 'string' || !WORKSPACE.test(q.workspaceId) || seen.has(q.workspaceId)) fail();
    if (typeof q.paused !== 'boolean' || (q.reason !== null && !PAUSE_REASONS.includes(q.reason)) || (q.resumeAt !== null && !time(q.resumeAt))) fail();
    if (!Array.isArray(q.tasks) || q.tasks.length > 20) fail();
    seen.add(q.workspaceId);
    const ids = new Set();
    const tasks = q.tasks.map(t => {
      if (!exact(t, ['taskId', 'position', 'state', 'preview', 'createdAt', 'updatedAt']) || !UUID.test(String(t.taskId)) || ids.has(t.taskId)) fail();
      if (!Number.isSafeInteger(t.position) || t.position < -1 || t.position > 1000 || !TASK_STATES.includes(t.state) || !body(t.preview, 200, 0) || !time(t.createdAt) || !time(t.updatedAt)) fail();
      ids.add(t.taskId);
      return { taskId: t.taskId, position: t.position, state: t.state, preview: t.preview, createdAt: t.createdAt, updatedAt: t.updatedAt };
    });
    return { workspaceId: q.workspaceId, paused: q.paused, reason: q.reason, resumeAt: q.resumeAt, tasks };
  });
}
/** Projects (FR-08): folder name, git summary and the latest test/build result. No paths. */
export function parseProjects(v) {
  if (!Array.isArray(v) || v.length > 10) fail();
  const seen = new Set();
  const n = (x, max) => x === null || (Number.isSafeInteger(x) && x >= 0 && x <= max);
  return v.map(p => {
    if (!exact(p, ['projectId', 'name', 'branch', 'ahead', 'behind', 'files', 'moreFiles', 'lastCheck', 'updatedAt'])) fail();
    if (typeof p.projectId !== 'string' || !PROJECT.test(p.projectId) || seen.has(p.projectId) || !line(p.name, 64) || p.name.includes('/') || p.name.includes('\\')) fail();
    if ((p.branch !== null && !line(p.branch, 100)) || !n(p.ahead, 100000) || !n(p.behind, 100000) || !n(p.moreFiles, 1000000) || p.moreFiles === null || !time(p.updatedAt)) fail();
    if (!Array.isArray(p.files) || p.files.length > 20) fail();
    const files = p.files.map(f => {
      if (!exact(f, ['path', 'status', 'added', 'deleted']) || !validFile(f.path) || !['M', 'A', 'D', 'R', '?'].includes(f.status) || !n(f.added, 10000000) || !n(f.deleted, 10000000)) fail();
      return { path: f.path, status: f.status, added: f.added, deleted: f.deleted };
    });
    let lastCheck = null;
    if (p.lastCheck !== null) {
      const c = p.lastCheck;
      if (!exact(c, ['kind', 'tool', 'passed', 'failed', 'ok', 'at']) || !['test', 'build'].includes(c.kind) || !TOOL.test(String(c.tool)) || !n(c.passed, 10000000) || !n(c.failed, 10000000) || typeof c.ok !== 'boolean' || !time(c.at)) fail();
      lastCheck = { kind: c.kind, tool: c.tool, passed: c.passed, failed: c.failed, ok: c.ok, at: c.at };
    }
    seen.add(p.projectId);
    return { projectId: p.projectId, name: p.name, branch: p.branch, ahead: p.ahead, behind: p.behind, files, moreFiles: p.moreFiles, lastCheck, updatedAt: p.updatedAt };
  });
}
/** PC -> relay: one requested file diff. */
/** PC -> relay, docs/51 step 4: a chat or diff sealed to the phone that asked and signed by the PC. */
export const MAX_SEALED_REPLY = 96 * 1024;
export function parseSealedReply(v) {
  if (!exact(v, ['commandId', 'sealed', 'sig']) || !UUID.test(String(v.commandId))) fail();
  if (typeof v.sealed !== 'string' || v.sealed.length < 40 || v.sealed.length > MAX_SEALED_REPLY || !B64URL.test(v.sealed)) fail();
  if (typeof v.sig !== 'string' || v.sig.length !== 86 || !B64URL.test(v.sig)) fail();
  return { commandId: v.commandId, sealed: v.sealed, sig: v.sig };
}
/** PC -> relay: the sealed answer (or refusal) to a `desk.open`, for the phone that asked. */
export const MAX_DESK_REPLY = 48 * 1024;
export function parseDeskUpload(v) {
  const r = parseSealedReply(v);
  if (r.sealed.length > MAX_DESK_REPLY) fail();
  return r;
}
export function parseDiffUpload(v) {
  if (object(v) && Object.hasOwn(v, 'sealed')) return parseSealedReply(v);
  if (!exact(v, ['commandId', 'file', 'text', 'truncated']) || !UUID.test(String(v.commandId)) || !validFile(v.file) || typeof v.text !== 'string' || v.text.length > MAX_DIFF || typeof v.truncated !== 'boolean') fail();
  return { commandId: v.commandId, file: v.file, text: v.text, truncated: v.truncated };
}
export const MAX_TRANSCRIPT = 48 * 1024;
/** PC -> relay: chat messages of one session, on request. */
export function parseTranscriptUpload(v) {
  if (object(v) && Object.hasOwn(v, 'sealed')) return parseSealedReply(v);
  if (!exact(v, ['commandId', 'messages', 'truncated']) || !UUID.test(String(v.commandId)) || typeof v.truncated !== 'boolean' || !Array.isArray(v.messages) || v.messages.length > 30) fail();
  const messages = v.messages.map(m => {
    if (!exact(m, ['role', 'text', 'at']) || !['user', 'assistant', 'tool'].includes(m.role) || !body(m.text, 4001, 1) || (m.at !== null && !time(m.at))) fail();
    return { role: m.role, text: m.text, at: m.at };
  });
  if (JSON.stringify(messages).length > MAX_TRANSCRIPT + 4096) fail();
  return { commandId: v.commandId, messages, truncated: v.truncated };
}
