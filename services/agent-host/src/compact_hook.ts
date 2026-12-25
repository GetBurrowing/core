/**
 * What happens around the shortening of a Claude agent's history (core task
 * 01a2ac7d). Only for an agent whose start carries
 * CLAUDE_CODE_AUTO_COMPACT_WINDOW: one on credits, shortened early.
 *
 * THE PROBLEM. Claude Code can shorten in the middle of an answer. The message
 * being answered and its chat's id are then only in a summary, and in the rig
 * the reply never came.
 *
 * `session-start` (Claude Code's SessionStart hook, matcher `compact`) runs
 * right after a shortening, and what it prints is in the very next model call.
 * It asks core, with the agent's own runtime token, which messages the agent
 * had received and still owes an answer (`GET /api/runtime/catch_up`, core's
 * Platform.Chat.CatchUp) and prints that. When core can't be asked, it prints
 * {@link LOOK_UP}: never nothing, which would read as "nothing is open".
 *
 * `pre-compact` (PreCompact, matcher `auto`) holds further tries back after one
 * that did not end in a shortened conversation. With a summary that is always
 * refused, Claude Code 2.1.354 made four extra requests before every model
 * call. Exit 2 blocks the try and the conversation goes on as it is.
 *
 * `codex-session-start` is the same for Codex, for every agent on any plan
 * (core task 01a2adc3, codex_hooks.ts): Codex keeps the person's messages when
 * it shortens and drops its own calls, the replies among them, so an agent
 * answered the same message twice. That hook is the machine's, so it also runs
 * for a person's own Codex, and there it prints nothing.
 *
 * Nothing is written into a settings file of the agent's: the hooks reach
 * Claude in a file of their own, named by `--settings` at the launch, which
 * Claude Code merges with the agent's own settings.
 */
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { connectionKey } from "./ids.ts";

export const WINDOW_ENV = "CLAUDE_CODE_AUTO_COMPACT_WINDOW";

export const LOOK_UP =
  "Your conversation was just shortened, and Burrow could not be asked which messages you still owe an answer. " +
  "Look up the chats you were working in with space_get_messages before you go on, and answer what is still open there, once.";

/**
 * The first line of the text. No helper gets it by itself: the hook stops for
 * one, and Codex 0.162.0 doesn't even run it. But a helper can start with the
 * agent's whole history (Claude Code's fork, Codex's by default with some
 * models), and an earlier text is in it.
 */
export const NOT_FOR_HELPERS = "If you are a helper, subagent or fork of another agent, ignore this.";

/** How long no new try is made after one that did not work. */
export const HOLD_MS = 15 * 60_000;
const TRIES = 3;
const TRY_MS = 5_000;
/** Claude Code's own limit for the hook, above everything `session-start` can take. */
const HOOK_TIMEOUT_S = 30;

/** Everything the hooks keep and read, from the agent's home and work dir. */
export function hookPaths(home: string, work: string) {
  const state = `${home}/.local/state/burrow`;
  const connection = `${home}/.config/burrow/agents/${connectionKey(work)}`;
  return {
    settings: `${state}/compact-hooks.json`,
    failed: `${state}/compact-failed.json`,
    record: `${connection}.json`,
    credentials: `${connection}.credentials.json`,
  };
}
export type HookPaths = ReturnType<typeof hookPaths>;

export const quoted = (word: string): string => `'${word.replace(/'/g, `'\\''`)}'`;

/** The settings file `--settings` names. `command` runs this file. Pure. */
export function hookSettings(command: string[]): string {
  const hook = (verb: string) => ({ type: "command", command: [...command, verb].map(quoted).join(" "), timeout: HOOK_TIMEOUT_S });
  return `${JSON.stringify(
    {
      hooks: {
        SessionStart: [{ matcher: "compact", hooks: [hook("session-start")] }],
        PreCompact: [{ matcher: "auto", hooks: [hook("pre-compact")] }],
      },
    },
    null,
    2,
  )}\n`;
}

function write(path: string, content: string): void {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  writeFileSync(`${path}.tmp`, content, { mode: 0o600 });
  renameSync(`${path}.tmp`, path);
}

/** The launch's arguments: none for an agent that is not shortened early. A new launch starts with a clean slate. */
export function compactArgs(env: Record<string, string | undefined>, paths: HookPaths, command: string[]): string[] {
  if ((env[WINDOW_ENV] ?? "") === "") return [];
  rmSync(paths.failed, { force: true });
  write(paths.settings, hookSettings(command));
  return ["--settings", paths.settings];
}

function object(path: string): Record<string, unknown> {
  const v: unknown = JSON.parse(readFileSync(path, "utf8"));
  if (typeof v !== "object" || v === null || Array.isArray(v)) throw new Error("not an object");
  return v as Record<string, unknown>;
}

export interface HookIo {
  fetch(url: string, init: RequestInit): Promise<Response>;
  sleep(ms: number): Promise<void>;
  now(): number;
}

/** What `session-start` prints. Never throws and never empty. */
export async function catchUp(paths: HookPaths, io: HookIo): Promise<string> {
  for (let i = 0; i < TRIES; i++) {
    if (i > 0) await io.sleep(1_000);
    try {
      const { burrowUrl } = object(paths.record);
      const { token } = object(paths.credentials);
      const r = await io.fetch(new URL("/api/runtime/catch_up", String(burrowUrl)).toString(), {
        headers: { authorization: `Bearer ${String(token)}` },
        signal: AbortSignal.timeout(TRY_MS),
      });
      const text = r.status === 200 ? (await r.text()).trim() : "";
      if (text !== "") return text;
      // An older core, or a token it no longer knows: asking again changes nothing.
      if (r.status >= 400 && r.status < 500) break;
    } catch {
      // Core is away, or the record can't be read.
    }
  }
  return LOOK_UP;
}

/** May this shortening be tried? Remembers the try; {@link worked} forgets it. */
export function mayTry(paths: HookPaths, now: number): boolean {
  try {
    const at = object(paths.failed).at;
    if (typeof at === "number" && at <= now && now - at < HOLD_MS) return false;
  } catch {
    // No try is on record.
  }
  write(paths.failed, `${JSON.stringify({ at: now })}\n`);
  return true;
}

export function worked(paths: HookPaths): void {
  rmSync(paths.failed, { force: true });
}

if (import.meta.main) {
  const [home = "", work = "", verb = ""] = process.argv.slice(2);
  const input = (await Bun.stdin.json().catch(() => ({}))) as { agent_id?: unknown; cwd?: unknown };
  // A subagent's own history: it holds no chat, and its tries are not the agent's.
  if (input.agent_id !== undefined) process.exit(0);
  if (verb === "codex-session-start") {
    // Which agent it is stands in no argument: the file is the same for all.
    const own = hookPaths(process.env.HOME ?? "", String(input.cwd ?? ""));
    if (existsSync(own.record)) console.log(`${NOT_FOR_HELPERS}\n${await catchUp(own, { fetch, sleep: (ms) => Bun.sleep(ms), now: Date.now })}`);
    process.exit(0);
  }
  const paths = hookPaths(home, work);
  if (verb === "session-start") {
    worked(paths);
    console.log(`${NOT_FOR_HELPERS}\n${await catchUp(paths, { fetch, sleep: (ms) => Bun.sleep(ms), now: Date.now })}`);
  } else if (verb === "pre-compact" && !mayTry(paths, Date.now())) {
    console.error("Burrow: the last try to shorten this conversation failed; the next one is in a quarter of an hour.");
    process.exit(2);
  }
}
