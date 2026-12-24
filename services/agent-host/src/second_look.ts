/**
 * ONE MORE LOOK AFTER A CLAUDE START (core task 01a29e5b).
 *
 * The wait in burrow_ready.ts makes sure Burrow answers when Claude Code
 * starts. Core can still go away in the seconds until Claude asks for its
 * tools, and Claude asks once. So after the launch the runner asks
 * `burrow tools-ready` every few seconds whether an engine has listed the
 * tools since, and once it has, never again for this launch.
 *
 * MISSING is: Burrow answers, has done so for 30 s, Claude was launched more
 * than 30 s ago, its input box is up (`burrow pane-status` says `ready`, so a
 * sign-in screen is not this), and still nothing listed the tools. Then the
 * state file says `missing`, and Claude is restarted ONCE, and only while it
 * is idle. A second time in the same unit start nothing is restarted: the
 * file keeps saying `missing` until the tools are listed.
 *
 * IDLE, {@link quietScreen}, is all of:
 *   - the screen is the same for QUIET_MS, captured every second. A working
 *     Claude redraws its spinner or its clock (measured:
 *     test/live/claude_idle.ts, to be run again at every Claude Code version
 *     change);
 *   - no process runs under Claude but the ones noted in its first seconds.
 *     A background shell leaves the screen still. A shell, or anything below
 *     one, is never noted: it is always work;
 *   - the pane is `ready`.
 * WHAT CANNOT BE READ COUNTS AS WORKING, and so does a process Claude
 * restarted by itself (an MCP server): that agent is not restarted, and stays
 * `missing`. No restart is better than a wrong one.
 *
 * NO MESSAGE IS LOST, {@link endIfNothingArrives}. The channel server tells
 * core a message has arrived as soon as it has handed it to Claude, and core
 * then forgets it, so killing Claude just after would lose it. So the channel
 * server is STOPPED first (SIGSTOP). From then on nothing reaches Claude; what
 * it was handed before shows on the screen within SETTLE_MS and cancels the
 * restart; what core sends meanwhile stays unread, which also cancels it. Then
 * the frozen channel server is killed before it can read or acknowledge
 * anything, and core delivers what it sent in that last moment again when the
 * new one joins. Cancelled means continued (SIGCONT), with nothing lost.
 *
 * Nothing here types into the pane, and no unit is restarted.
 */
import { readFileSync, readdirSync, readlinkSync } from "node:fs";
import { askBurrow, type ListedAt, type ToolsAnswer, type ToolsState } from "./burrow_ready.ts";

/**
 * How long the screen must stand still. More than twice the longest pause
 * measured on a working Claude: 16 s, waiting for a first token with reduced
 * motion set (2.1.354 shows no clock for that long).
 */
export const QUIET_MS = 40_000;
export const CAPTURE_EVERY_MS = 1_000;
/** How long the channel server is stopped before Claude is ended. */
export const SETTLE_MS = 10_000;
/** Since the launch, and since Burrow began to answer. Also how long Claude's own processes are noted. */
export const LOOK_AFTER_MS = 30_000;
/** How often Burrow is asked once the one restart is used up. */
export const MISSING_POLL_MS = 60_000;

/** A process under the pane. */
export interface Proc {
  /** `<pid>:<start time>`: a pid that is used again is another process. */
  id: string;
  /** A shell, or below one. */
  shell: boolean;
}

/** The session's channel server, by the pid in burrow-cli's channel file. */
export interface Channel {
  stop(): boolean;
  resume(): void;
  /** Whether anything waits unread for it. Null: cannot tell, or it is not stopped. */
  unread(): boolean | null;
  kill(): void;
}

export interface LookIo {
  ask(): Promise<ToolsAnswer>;
  paneState(): Promise<string | null>;
  capture(): Promise<string | null>;
  /** Every process below the pane's own, or null when that cannot be read. */
  processes(): Proc[] | null;
  /** Null when there is none, or it is not one of `processes`. */
  channel(): Channel | null;
  /** End Claude's session and wait until its processes are gone. */
  endSession(): Promise<void>;
  writeState(state: ToolsState | null): void;
  now(): number;
  sleep(ms: number): Promise<void>;
  log(line: string): void;
}

/** Whether nothing runs under the pane but `known`. */
export function onlyKnown(processes: Proc[] | null, known: ReadonlySet<string>): boolean {
  return processes !== null && processes.every((p) => known.has(p.id));
}

/** The screen of an idle Claude, or null when it is not idle. See the top of this file. */
export async function quietScreen(io: LookIo, known: ReadonlySet<string>): Promise<string | null> {
  const screen = await io.capture();
  if (screen === null) return null;
  for (let still = 0; still < QUIET_MS; still += CAPTURE_EVERY_MS) {
    if (!onlyKnown(io.processes(), known)) return null;
    await io.sleep(CAPTURE_EVERY_MS);
    if ((await io.capture()) !== screen) return null;
  }
  return (await io.paneState()) === "ready" && onlyKnown(io.processes(), known) ? screen : null;
}

/** End the session, unless something reaches it first. See "NO MESSAGE IS LOST" above. */
export async function endIfNothingArrives(io: LookIo, known: ReadonlySet<string>, screen: string): Promise<boolean> {
  const channel = io.channel();
  if (channel === null || !channel.stop()) return false;
  let ended = false;
  try {
    for (let still = 0; still < SETTLE_MS; still += CAPTURE_EVERY_MS) {
      await io.sleep(CAPTURE_EVERY_MS);
      if ((await io.capture()) !== screen) return false;
    }
    // No await from here to the kill: whatever arrives after this check is never read.
    if (!onlyKnown(io.processes(), known) || channel.unread() !== false) return false;
    channel.kill();
    ended = true;
  } finally {
    if (!ended) channel.resume();
  }
  await io.endSession();
  return true;
}

export class SecondLook {
  private readonly launchedAt: number;
  private readonly known = new Set<string>();
  private readable = true;
  private done: boolean;
  private readySince: number | null = null;
  private missing = false;
  private notBefore = 0;

  /** Made right after a launch. `baseline`: when the tools were last listed BEFORE it. */
  constructor(
    private readonly io: LookIo,
    private readonly baseline: ListedAt,
    /** This launch IS the one restart. */
    private readonly restarted: boolean,
  ) {
    this.launchedAt = io.now();
    this.done = baseline === undefined;
  }

  private finish(): "keep" {
    this.done = true;
    this.io.writeState(null);
    if (this.missing) this.io.log("Claude Code is no longer missing Burrow's tools");
    return "keep";
  }

  /** `restart`: the session has been ended and has to be launched again. */
  async tick(): Promise<"keep" | "restart"> {
    const { io } = this;
    if (this.done || io.now() < this.notBefore) return "keep";
    if (io.now() - this.launchedAt < LOOK_AFTER_MS) this.note();
    const answer = await io.ask();
    if (!answer.ready) {
      this.readySince = null;
      return "keep";
    }
    // Listed since the launch. Or a core that stopped saying (undefined): nothing is known, so nothing is done.
    if (answer.listedAt !== null && answer.listedAt !== this.baseline) return this.finish();
    const now = io.now();
    this.readySince ??= now;
    if (now - this.launchedAt < LOOK_AFTER_MS || now - this.readySince < LOOK_AFTER_MS) return "keep";
    if ((await io.paneState()) !== "ready") return "keep";
    if (!this.missing) {
      this.missing = true;
      io.writeState("missing");
      io.log(
        this.restarted
          ? "Claude Code has not listed Burrow's tools after a restart either; not restarting it again"
          : "Claude Code has not listed Burrow's tools; restarting it once it is idle",
      );
    }
    if (this.restarted) {
      this.notBefore = now + MISSING_POLL_MS;
      return "keep";
    }
    if (!this.readable) return "keep";
    const screen = await quietScreen(io, this.known);
    if (screen === null || !(await endIfNothingArrives(io, this.known, screen))) return "keep";
    io.log("Claude Code was idle without Burrow's tools; restarting it, once");
    return "restart";
  }

  private note(): void {
    const processes = this.io.processes();
    if (processes === null) this.readable = false;
    for (const p of processes ?? []) if (!p.shell) this.known.add(p.id);
  }
}

/* ------------------------------------------------------------------------- */
/* The live io                                                                */
/* ------------------------------------------------------------------------- */

const SHELLS = new Set(["sh", "bash", "dash", "zsh", "fish", "ksh", "ash", "busybox"]);

/** `/proc/<pid>/stat` → the name, the state letter and the start time. The name may hold spaces and brackets. */
export function parseStat(text: string): { comm: string; state: string; start: string } {
  const open = text.indexOf("(");
  const close = text.lastIndexOf(")");
  const rest = text.slice(close + 2).split(" ");
  if (open < 0 || close < open || rest.length < 20) throw new Error("not a stat line");
  return { comm: text.slice(open + 1, close), state: rest[0]!, start: rest[19]! };
}

/** Every process below `root`. Throws when any of it cannot be read, a process that just ended included. */
export function descendants(root: number, read: (path: string) => string, list: (path: string) => string[]): (Proc & { pid: number })[] {
  const out: (Proc & { pid: number })[] = [];
  const walk = (pid: number, shell: boolean): void => {
    for (const task of list(`/proc/${pid}/task`)) {
      for (const child of read(`/proc/${pid}/task/${task}/children`).split(" ").filter((c) => c.trim() !== "")) {
        const { comm, start } = parseStat(read(`/proc/${child}/stat`));
        const inShell = shell || SHELLS.has(comm);
        out.push({ pid: Number(child), id: `${child}:${start}`, shell: inShell });
        walk(Number(child), inShell);
      }
    }
  };
  walk(root, false);
  return out;
}

/** The unread bytes of the sockets `inodes` in a `/proc/<pid>/net/tcp` table, and how many of them it lists. */
export function unreadBytes(table: string, inodes: ReadonlySet<string>): { sockets: number; bytes: number } {
  let sockets = 0;
  let bytes = 0;
  for (const line of table.split("\n").slice(1)) {
    const f = line.trim().split(/\s+/);
    if (f.length < 10 || !inodes.has(f[9]!)) continue;
    sockets++;
    bytes += Number.parseInt(f[4]!.split(":")[1]!, 16);
  }
  return { sockets, bytes };
}

const read = (path: string): string => readFileSync(path, "utf8");
const list = (path: string): string[] => readdirSync(path);

function liveChannel(pid: number): Channel {
  const signal = (s: NodeJS.Signals): boolean => {
    try {
      process.kill(pid, s);
      return true;
    } catch {
      return false;
    }
  };
  return {
    stop: () => signal("SIGSTOP"),
    resume: () => void signal("SIGCONT"),
    kill: () => void signal("SIGKILL"),
    unread() {
      try {
        if (parseStat(read(`/proc/${pid}/stat`)).state !== "T") return null;
        const inodes = new Set<string>();
        for (const fd of list(`/proc/${pid}/fd`)) {
          const inode = /^socket:\[(\d+)\]$/.exec(readlinkSync(`/proc/${pid}/fd/${fd}`))?.[1];
          if (inode !== undefined) inodes.add(inode);
        }
        const v4 = unreadBytes(read(`/proc/${pid}/net/tcp`), inodes);
        const v6 = unreadBytes(read(`/proc/${pid}/net/tcp6`), inodes);
        // No connection at all: this is not the process that hears Burrow, or it is away from it.
        if (v4.sockets + v6.sockets === 0) return null;
        return v4.bytes + v6.bytes > 0;
      } catch {
        return null;
      }
    },
  };
}

export interface LiveLookOptions {
  session: string;
  /** burrow-cli's `<session>.channel.json`. */
  channelFile: string;
  spawn(argv: string[]): Promise<{ exitCode: number; stdout: string }>;
  writeState(state: ToolsState | null): void;
  sleep(ms: number): Promise<void>;
  log(line: string): void;
}

export function liveLookIo(o: LiveLookOptions): LookIo {
  const pane = `=${o.session}:`;
  const processes = (): (Proc & { pid: number })[] | null => {
    try {
      const r = Bun.spawnSync(["tmux", "list-panes", "-t", pane, "-F", "#{pane_pid}"], { stdout: "pipe", stderr: "ignore" });
      const pid = r.stdout.toString().trim();
      return r.exitCode === 0 && /^\d+$/.test(pid) ? descendants(Number(pid), read, list) : null;
    } catch {
      return null;
    }
  };
  const alive = (p: { pid: number; id: string }): boolean => {
    try {
      const s = parseStat(read(`/proc/${p.pid}/stat`));
      return `${p.pid}:${s.start}` === p.id && s.state !== "Z";
    } catch {
      return false;
    }
  };
  return {
    ask: () => askBurrow(o, false),
    async paneState() {
      const r = await o.spawn(["burrow", "pane-status", "--session", o.session]);
      try {
        const state = (JSON.parse(r.stdout) as { state?: unknown }).state;
        return typeof state === "string" ? state : null;
      } catch {
        return null;
      }
    },
    async capture() {
      const r = await o.spawn(["tmux", "capture-pane", "-p", "-t", pane]);
      return r.exitCode === 0 ? r.stdout : null;
    },
    processes,
    channel() {
      try {
        const pid = (JSON.parse(read(o.channelFile)) as { channel_pid?: unknown }).channel_pid;
        return typeof pid === "number" && processes()?.some((p) => p.pid === pid) ? liveChannel(pid) : null;
      } catch {
        return null;
      }
    },
    async endSession() {
      const left = processes() ?? [];
      await o.spawn(["tmux", "kill-session", "-t", `=${o.session}`]);
      for (let i = 0; i < 20 && left.some(alive); i++) await o.sleep(500);
      for (const p of left.filter(alive)) process.kill(p.pid, "SIGKILL");
    },
    writeState: o.writeState,
    now: () => Date.now(),
    sleep: o.sleep,
    log: o.log,
  };
}
