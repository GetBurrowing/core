/**
 * NO ENGINE STARTS BEFORE BURROW ANSWERS (core task 01a29e5b).
 *
 * An engine asks Burrow for its tools once, as it starts. Started while core
 * is down or still starting, it gets none and works on without them, and
 * nothing asks again. So the runner waits first, for every harness:
 *
 *   `burrow tools-ready --wait`   (burrow-cli 0.34.0, its src/tools_ready.ts)
 *
 * It asks Burrow for the tools list with this agent's own token until it gets
 * one, and prints its waiting to the journal. How long is up to Burrow: there
 * is no time limit here, a stop ends the wait at once.
 *
 *   exit 0          the tools are there: start
 *   exit 3          Burrow refuses the token: do not start; the runner exits 1
 *                   and systemd tries again within its start limit
 *   anything else   a burrow-cli without the verb, or nothing to ask with:
 *                   start, as before this task
 *
 * THE STATE FILE, `<state>/burrow/sessions/suite-agent.burrow-tools.json` in the
 * agent's home (0600, `{state, since}`; burrow-cli's src/tools_ready.ts has
 * the same shape, and `burrow pi` writes it too when it restarts its engine):
 *
 *   waiting   the wait above
 *   refused   Burrow refuses the token
 *   missing   a running Claude has not asked for its tools (second_look.ts)
 *
 * No file: nothing to say. agents.ts `overlayTools` turns it into what core
 * shows, and {@link WaitLog} into the host's own log.
 */
import { chmodSync, lstatSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";

export type ToolsState = "waiting" | "refused" | "missing";

export interface ToolsStateFile {
  state: ToolsState;
  /** ISO time the state began. */
  since: string;
}

const STATES: readonly unknown[] = ["waiting", "refused", "missing"];

/** The state file, a plain file only (it is in the agent's home), or null. */
export function readToolsState(path: string): ToolsStateFile | null {
  try {
    if (!lstatSync(path).isFile()) return null;
    const v = JSON.parse(readFileSync(path, "utf8")) as { state?: unknown; since?: unknown } | null;
    if (v === null || !STATES.includes(v.state) || typeof v.since !== "string") return null;
    return { state: v.state as ToolsState, since: v.since };
  } catch {
    return null;
  }
}

/** Write or (null) remove the state file. `since` stays while the state does. */
export function writeToolsState(path: string, state: ToolsState | null, now: Date = new Date()): void {
  if (state === null) {
    try {
      unlinkSync(path);
    } catch (e) {
      if ((e as { code?: string }).code !== "ENOENT") throw e;
    }
    return;
  }
  const old = readToolsState(path);
  const doc: ToolsStateFile = { state, since: old?.state === state ? old.since : now.toISOString() };
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const tmp = `${path}.tmp.${process.pid}`;
  writeFileSync(tmp, `${JSON.stringify(doc)}\n`, { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, path);
}

/** `burrow tools-ready`'s exit code for a refused token (burrow-cli src/commands/tools_ready.ts). */
export const REFUSED_EXIT = 3;

export interface ReadyIo {
  /** Run to completion with the unit's own env; stderr goes to the journal. */
  spawn(argv: string[]): Promise<{ exitCode: number; stdout: string }>;
  /** {@link writeToolsState} on this agent's file. A failure is the io's to log: it never decides a start. */
  writeState(state: ToolsState | null): void;
  log(line: string): void;
}

/**
 * When Burrow last listed the tools to an engine of this agent: an opaque
 * value, null when it never has, undefined when it does not say (an older
 * core, or an older burrow-cli).
 */
export type ListedAt = string | null | undefined;

/** One answer of `burrow tools-ready`: is Burrow answering this agent, and what does it say. */
export interface ToolsAnswer {
  ready: boolean;
  refused: boolean;
  listedAt: ListedAt;
}

export async function askBurrow(io: Pick<ReadyIo, "spawn">, wait: boolean): Promise<ToolsAnswer & { exitCode: number }> {
  const r = await io.spawn(["burrow", "tools-ready", ...(wait ? ["--wait"] : [])]);
  let listedAt: ListedAt;
  if (r.exitCode === 0) {
    try {
      const v = (JSON.parse(r.stdout) as { listed_at?: unknown }).listed_at;
      if (v === null || typeof v === "string") listedAt = v;
    } catch {
      // Not the line this host knows: nothing is known about the listing.
    }
  }
  return { ready: r.exitCode === 0, refused: r.exitCode === REFUSED_EXIT, listedAt, exitCode: r.exitCode };
}

export type StartAnswer = { start: false } | { start: true; listedAt: ListedAt };

/** The wait before an engine starts. See the top of this file. */
export async function waitForBurrow(io: ReadyIo): Promise<StartAnswer> {
  io.writeState("waiting");
  const answer = await askBurrow(io, true);
  if (answer.refused) {
    io.writeState("refused");
    io.log("Burrow refuses this agent's token; not starting");
    return { start: false };
  }
  io.writeState(null);
  if (!answer.ready) io.log(`burrow tools-ready exited ${answer.exitCode}; starting without waiting for Burrow`);
  return { start: true, listedAt: answer.listedAt };
}

/** How long an agent waits before the host's log says so, and how often it says it again. */
export const WAIT_LOG_AFTER_MS = 2 * 60_000;
export const WAIT_LOG_EVERY_MS = 10 * 60_000;
/** How often main.ts looks. */
export const WAIT_LOG_CHECK_MS = 30_000;

export interface WaitLogIo {
  agents(): string[];
  state(agentId: string): ToolsStateFile | null;
  /** Whether the agent's unit is up: a stop or a crash can leave the file behind. */
  active(agentId: string): Promise<boolean>;
  log(line: string): void;
}

const minutes = (ms: number): string => {
  const n = Math.max(1, Math.floor(ms / 60_000));
  return `${n} minute${n === 1 ? "" : "s"}`;
};

/**
 * Agents waiting for Burrow, in the HOST's log. It reads the state files and
 * nothing else, so it works exactly when it is needed: while core is away.
 */
export class WaitLog {
  private readonly told = new Map<string, { since: number; at: number }>();

  constructor(private readonly io: WaitLogIo) {}

  async check(now: number): Promise<void> {
    const waiting = new Set<string>();
    for (const id of this.io.agents()) {
      const s = this.io.state(id);
      const since = s?.state === "waiting" ? Date.parse(s.since) : Number.NaN;
      if (!Number.isFinite(since) || now - since < WAIT_LOG_AFTER_MS || !(await this.io.active(id))) continue;
      waiting.add(id);
      const told = this.told.get(id);
      if (told !== undefined && told.since === since && now - told.at < WAIT_LOG_EVERY_MS) continue;
      this.told.set(id, { since, at: now });
      this.io.log(`agent ${id}: waiting for Burrow for ${minutes(now - since)}`);
    }
    for (const [id, told] of this.told) {
      if (waiting.has(id)) continue;
      this.told.delete(id);
      this.io.log(`agent ${id}: no longer waiting for Burrow, after ${minutes(now - told.since)}`);
    }
  }
}
