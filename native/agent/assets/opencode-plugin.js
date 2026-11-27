// Pygg Sync — installed and managed by Pygg Sync; reinstalling overwrites this file, uninstalling removes it.
// Reports session state (started, prompt, tool used, waiting for permission, finished) to the local
// Pygg Sync agent by running its hook. Fail-open: errors are ignored and nothing is awaited, so the
// agent is never blocked. Prompts, tool inputs and outputs are never sent.
// The end of a turn (idle, error) is sent synchronously, capped at 1.5 s: `opencode run` exits right
// after it and takes running child processes with it, detached ones included.
import { spawn, spawnSync } from "node:child_process";

const HOOK = __PYGG_HOOK__;
const PROVIDER = __PYGG_PROVIDER__;
const children = new Set();
// OpenCode reports idle right after an error: keep the turn shown as failed.
const failed = new Set();

function payload(name, sessionID, cwd, extra) {
  return JSON.stringify({ hook_event_name: name, session_id: sessionID, cwd, ...(extra || {}) });
}

function send(name, sessionID, cwd, extra) {
  if (typeof sessionID !== "string" || !sessionID || children.has(sessionID)) return;
  try {
    const child = spawn(HOOK, [PROVIDER, "terminal"], { stdio: ["pipe", "ignore", "ignore"], windowsHide: true });
    child.on("error", () => {});
    child.stdin.on("error", () => {});
    child.stdin.end(payload(name, sessionID, cwd, extra));
    child.unref?.();
  } catch {}
}

function sendNow(name, sessionID, cwd) {
  if (typeof sessionID !== "string" || !sessionID || children.has(sessionID)) return;
  try {
    spawnSync(HOOK, [PROVIDER, "terminal"], { input: payload(name, sessionID, cwd), stdio: ["pipe", "ignore", "ignore"], windowsHide: true, timeout: 1500 });
  } catch {}
}

export const PyggSyncPlugin = async (ctx) => {
  const cwd = (ctx && (ctx.directory || ctx.worktree)) || process.cwd();
  return {
    "chat.message": async (input) => send("UserPromptSubmit", input?.sessionID, cwd),
    "tool.execute.after": async (input) => send("PostToolUse", input?.sessionID, cwd, { tool_name: typeof input?.tool === "string" ? input.tool : undefined }),
    event: async ({ event }) => {
      try {
        const props = event?.properties || {};
        const info = props.info;
        // Subagent sessions have a parent: they belong to the main session.
        if (info?.id && info.parentID) children.add(info.id);
        const id = typeof props.sessionID === "string" ? props.sessionID : info?.id;
        switch (event?.type) {
          case "session.created": send("SessionStart", id, cwd); break;
          case "permission.asked":
          case "question.asked": send("Notification", id, cwd, { notification_type: "permission_prompt" }); break;
          case "session.idle": if (!failed.delete(id)) sendNow("Stop", id, cwd); break;
          case "session.error": if (typeof id === "string") failed.add(id); sendNow("StopFailure", id, cwd); break;
          case "session.deleted": send("SessionEnd", id, cwd); break;
          default: break;
        }
      } catch {}
    },
  };
};

export default { id: "pygg-sync", server: PyggSyncPlugin };
