// Remote approvals (FR-04): a PC forwards a pending Claude Code permission prompt while the
// user is away; a paired phone answers allow/deny. Only a short, redacted summary of the tool
// input leaves the PC. Everything here is bounded and exact so a relay cannot be fed extras.
export const APPROVAL_TTL_MS = 300000;
export const MAX_APPROVALS = 8;
export const MAX_SUMMARY = 300;
export const BEHAVIORS = Object.freeze(['allow', 'deny']);
// AskUserQuestion: up to 4 multiple-choice questions. Sizes keep a heartbeat well under 32 KB.
export const QUESTION_LIMITS = Object.freeze({ questions: 4, options: 6, question: 200, header: 40, label: 60, description: 120 });
export const MAX_QUESTION_APPROVALS = 3;
const text = (v, max, min = 1) => typeof v === 'string' && v.length >= min && v.length <= max && validSummary(v);
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const KEY = /^[0-9a-f]{64}$/;
const TOOL = /^[A-Za-z0-9_.:-]{1,64}$/;
const object = v => v !== null && typeof v === 'object' && !Array.isArray(v);
const exact = (v, keys) => object(v) && Object.keys(v).length === keys.length && keys.every(k => Object.hasOwn(v, k));
const time = v => Number.isSafeInteger(v) && v >= 0;
function fail() { throw new Error('invalid_approval'); }

export function validSummary(s) {
  if (typeof s !== 'string' || s.length > MAX_SUMMARY) return false;
  for (let i = 0; i < s.length; i++) { const c = s.charCodeAt(i); if (c < 32 || c === 127) return false; }
  return true;
}
export function parseQuestions(v) {
  const L = QUESTION_LIMITS;
  if (!Array.isArray(v) || v.length < 1 || v.length > L.questions) fail();
  const seen = new Set();
  return v.map(q => {
    if (!exact(q, ['question', 'header', 'multiSelect', 'options']) || !text(q.question, L.question) || !text(q.header, L.header, 0) || typeof q.multiSelect !== 'boolean') fail();
    if (seen.has(q.question) || !Array.isArray(q.options) || q.options.length < 1 || q.options.length > L.options) fail();
    seen.add(q.question);
    const labels = new Set();
    const options = q.options.map(o => {
      if (!exact(o, ['label', 'description']) || !text(o.label, L.label) || o.label.includes(',') || !text(o.description, L.description, 0) || labels.has(o.label)) fail();
      labels.add(o.label); return { label: o.label, description: o.description };
    });
    return { question: q.question, header: q.header, multiSelect: q.multiSelect, options };
  });
}
/** Answers must name every question and only its listed labels (multi-select joined with ", "). */
export function validAnswers(questions, answers) {
  if (!object(answers) || Object.keys(answers).length !== questions.length) return false;
  return questions.every(q => {
    const a = answers[q.question];
    if (typeof a !== 'string') return false;
    const picked = a.split(', ');
    const labels = new Set(q.options.map(o => o.label));
    return (q.multiSelect || picked.length === 1) && new Set(picked).size === picked.length && picked.every(l => labels.has(l));
  });
}
/** "Always allow" choices the PC offers with a prompt (native/agent/src/rules.rs): at most one per scope. */
export const REMEMBER_SCOPES = Object.freeze(['session', 'project']);
export function parseRemember(v) {
  if (!Array.isArray(v) || v.length < 1 || v.length > 2) fail();
  const seen = new Set();
  return v.map(o => {
    if (!exact(o, ['scope', 'label']) || !REMEMBER_SCOPES.includes(o.scope) || seen.has(o.scope) || !text(o.label, 160)) fail();
    seen.add(o.scope); return { scope: o.scope, label: o.label };
  });
}
export function parseApproval(v) {
  const keys = ['approvalId', 'sessionKey', 'tool', 'summary', 'createdAt', 'expiresAt', ...(object(v) && Object.hasOwn(v, 'questions') ? ['questions'] : []), ...(object(v) && Object.hasOwn(v, 'provider') ? ['provider'] : []), ...(object(v) && Object.hasOwn(v, 'remember') ? ['remember'] : [])];
  if (!exact(v, keys)) fail();
  if (typeof v.approvalId !== 'string' || !UUID.test(v.approvalId)) fail();
  if (typeof v.sessionKey !== 'string' || !KEY.test(v.sessionKey)) fail();
  if (typeof v.tool !== 'string' || !TOOL.test(v.tool) || !validSummary(v.summary)) fail();
  if (!time(v.createdAt) || !time(v.expiresAt) || v.expiresAt <= v.createdAt || v.expiresAt - v.createdAt > APPROVAL_TTL_MS) fail();
  const questions = Object.hasOwn(v, 'questions') ? parseQuestions(v.questions) : undefined;
  if (questions && v.tool !== 'AskUserQuestion') fail();
  if (Object.hasOwn(v, 'provider') && !['claude-code', 'codex', 'cursor', 'qwen-code', 'kiro'].includes(v.provider)) fail();
  const remember = Object.hasOwn(v, 'remember') ? parseRemember(v.remember) : undefined;
  if (remember && questions) fail();
  return { approvalId: v.approvalId, sessionKey: v.sessionKey, tool: v.tool, summary: v.summary, createdAt: v.createdAt, expiresAt: v.expiresAt, ...(questions ? { questions } : {}), ...(v.provider ? { provider: v.provider } : {}), ...(remember ? { remember } : {}) };
}
export function parseApprovals(v) {
  if (!Array.isArray(v) || v.length > MAX_APPROVALS) fail();
  const seen = new Set();
  const out = v.map(a => { const p = parseApproval(a); if (seen.has(p.approvalId)) fail(); seen.add(p.approvalId); return p; });
  if (out.filter(a => a.questions).length > MAX_QUESTION_APPROVALS) fail();
  return out;
}
export function parseAway(v) {
  if (!exact(v, ['on', 'changedAt']) || typeof v.on !== 'boolean' || !time(v.changedAt)) fail();
  return { on: v.on, changedAt: v.changedAt };
}
export function parseDecision(v) {
  const keys = ['deviceId', 'approvalId', 'behavior', ...(object(v) && Object.hasOwn(v, 'answers') ? ['answers'] : []), ...(object(v) && Object.hasOwn(v, 'remember') ? ['remember'] : [])];
  if (!exact(v, keys)) fail();
  if (typeof v.deviceId !== 'string' || !UUID.test(v.deviceId) || typeof v.approvalId !== 'string' || !UUID.test(v.approvalId) || !BEHAVIORS.includes(v.behavior)) fail();
  if (Object.hasOwn(v, 'answers') && (v.behavior !== 'allow' || !object(v.answers))) fail();
  if (Object.hasOwn(v, 'remember') && (v.behavior !== 'allow' || !REMEMBER_SCOPES.includes(v.remember))) fail();
  return { deviceId: v.deviceId, approvalId: v.approvalId, behavior: v.behavior, ...(v.answers ? { answers: v.answers } : {}), ...(v.remember ? { remember: v.remember } : {}) };
}
export function parseAwayRequest(v) {
  if (!exact(v, ['deviceId', 'on']) || typeof v.deviceId !== 'string' || !UUID.test(v.deviceId) || typeof v.on !== 'boolean') fail();
  return { deviceId: v.deviceId, on: v.on };
}
