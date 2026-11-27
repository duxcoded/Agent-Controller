// Pygg Sync — installed and managed by Pygg Sync; reinstalling overwrites this file, uninstalling removes it.
// Reports session state (started, working, finished) to the local Pygg Sync agent by running its
// hook. Fail-open: errors are ignored and nothing is awaited. Prompts and outputs are never sent.
// @ts-nocheck
import { spawn } from "node:child_process";

const HOOK = __PYGG_HOOK__;
const PROVIDER = __PYGG_PROVIDER__;

function send(name: string, ctx: any) {
  try {
    const id = ctx?.sessionManager?.getSessionId?.();
    if (typeof id !== "string" || !id) return;
    const cwd = typeof ctx?.cwd === "string" ? ctx.cwd : process.cwd();
    const child = spawn(HOOK, [PROVIDER, "terminal"], { stdio: ["pipe", "ignore", "ignore"], windowsHide: true });
    child.on("error", () => {});
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify({ hook_event_name: name, session_id: id, cwd }));
    child.unref?.();
  } catch {}
}

export default function (pi: any) {
  try {
    pi.on("session_start", (_event: any, ctx: any) => send("SessionStart", ctx));
    pi.on("agent_start", (_event: any, ctx: any) => send("UserPromptSubmit", ctx));
    pi.on("agent_settled", (_event: any, ctx: any) => { if (ctx?.isIdle?.() !== false) send("Stop", ctx); });
  } catch {}
}
