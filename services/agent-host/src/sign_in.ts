/**
 * Is a Claude Code agent on its owner's own subscription still signed in?
 * (core task 01a29d2c)
 *
 * THE RULE: the screen only decides WHEN to ask, never the answer. Claude Code
 * itself is asked, by `claude auth status --json` with no network
 * (claude_login.ts `statusOffline`, nonet.ts). Its wording and layout change
 * between versions; and after a good sign-in and a restart it draws the old
 * "Login expired" again as the last turn. A rule that believed the screen
 * would mark that agent as signed out, core would stop sending it messages,
 * and nothing would ever clear it.
 *
 * WHEN IT ASKS (an agent whose own observation is `running`):
 *   - 30 s and 120 s after it is first seen ready: at every start, at every
 *     restart of its unit, and for an agent already running when this daemon
 *     starts;
 *   - when its pane shows evidence (auth.ts `paneSignInEvidence`) on a screen
 *     not asked about yet: at most 3 times per screen, 30 s apart;
 *   - when core sends agent.check_auth;
 *   - every 30 s while it is held as signed out.
 *
 * THE VERDICT. "Not signed in" twice in a row, 5 s apart, holds the agent as
 * signed out. "Signed in" clears it. No answer changes nothing.
 *
 * An agent that starts with an expired login says "signed in" until Claude
 * Code has tried the login and been refused: hence the second start check,
 * and why one `true` proves nothing.
 *
 * One ask per agent at a time, outside the agent's command queue: a slow one
 * delays no start, stop or log. An answer that arrives after a newer start or
 * stop ({@link SignIn.forget}) is dropped.
 *
 * Logs say why it asked and the answer. Never a pane line, account or JSON.
 */
import { createHash } from "node:crypto";
import { aboveInput, paneAuthFailure, paneSignInEvidence } from "./auth.ts";

export const START_CHECKS_MS = [30_000, 120_000] as const;
export const SCREEN_ASKS = 3;
export const SCREEN_GAP_MS = 30_000;
export const HELD_GAP_MS = 30_000;
export const CONFIRM_MS = 5_000;
/** How many different screens an agent's memory holds. */
const SCREENS_KEPT = 20;

export type Why = "start" | "screen" | "core" | "signed out";

export interface SignInDeps {
  now(): number;
  sleep(ms: number): Promise<void>;
  /** True or false as Claude Code says it; null is no answer. */
  status(agentId: string): Promise<boolean | null>;
  log(line: string): void;
  /** The verdict changed: report the agent again. */
  changed(agentId: string): void;
}

/** What one look at the agent found. */
export interface Look {
  /** Its own observation is `running` and it is a subscription agent. */
  ready: boolean;
  /** Its unit's systemd invocation: another value is another launch. */
  launch: string;
  /** Its pane, or null when it could not be read. */
  pane: string | null;
}

interface Agent {
  launch: string;
  readySince: number | null;
  /** How many of {@link START_CHECKS_MS} were asked. */
  startAsks: number;
  held: boolean;
  /** Held after a sign-in that had worked (detail `auth_error`), not one never made. */
  failed: boolean;
  /** The last pane read showed a sign-in that failed. */
  failureShown: boolean;
  lastAsk: number;
  screens: Map<string, { asks: number; last: number }>;
  /** The error screen Claude Code was signed in on at this launch's 30 s check. */
  redrawn: string | null;
  running: Promise<boolean | null> | null;
  saidNoAnswer: boolean;
}

const fresh = (): Agent => ({
  launch: "",
  readySince: null,
  startAsks: 0,
  held: false,
  failed: false,
  failureShown: false,
  lastAsk: 0,
  screens: new Map(),
  redrawn: null,
  running: null,
  saidNoAnswer: false,
});

/** Claude Code's header says the login expired: it is drawn above the first turn. An old error in the conversation is not it. */
function headerSaysExpired(pane: string): boolean {
  const lines = aboveInput(pane);
  const turn = lines.findIndex((l) => /^\s*[←❯●⏺∷⎿✻]/.test(l));
  return (turn === -1 ? lines : lines.slice(0, turn)).some((l) => l.includes("Login expired"));
}

/** The evidence and the conversation it stands in: what makes two screens the same. Spinner and done lines tick, so they are left out. */
function screenOf(pane: string, evidence: string): string {
  const lines = aboveInput(pane)
    .map((l) => l.trim())
    .filter((l) => l !== "" && !/^[✻✢✳✶✽·*] /.test(l));
  return createHash("sha256").update(JSON.stringify([evidence, lines])).digest("hex");
}

export class SignIn {
  private readonly agents = new Map<string, Agent>();

  constructor(private readonly deps: SignInDeps) {}

  private of(agentId: string): Agent {
    let a = this.agents.get(agentId);
    if (a === undefined) this.agents.set(agentId, (a = fresh()));
    return a;
  }

  /** A start, a stop or a completed sign-in: the old verdict and any answer still on its way are void. */
  forget(agentId: string): void {
    this.agents.set(agentId, fresh());
  }

  /** Something that is another object after every {@link forget}. */
  life(agentId: string): object {
    return this.of(agentId);
  }

  /** The detail to report while the agent is held as signed out, else null. */
  held(agentId: string): "auth_error" | "not_logged_in" | null {
    const a = this.agents.get(agentId);
    if (a === undefined || !a.held) return null;
    return a.failed ? "auth_error" : "not_logged_in";
  }

  /** The same error, on the same screen, that Claude Code was signed in on at this launch. */
  isRedrawn(agentId: string, pane: string): boolean {
    const evidence = paneSignInEvidence(pane);
    return evidence !== null && this.of(agentId).redrawn === screenOf(pane, evidence);
  }

  /** One look at the agent; asks when it is time to. Never waits for the answer. */
  look(agentId: string, { ready, launch, pane }: Look): void {
    const a = this.of(agentId);
    if (!ready || launch !== a.launch) {
      // Held stays: only an answer clears it.
      a.launch = launch;
      a.readySince = null;
      a.startAsks = 0;
      a.redrawn = null;
      a.saidNoAnswer = false;
      a.screens.clear();
    }
    if (!ready) return;
    const now = this.deps.now();
    a.readySince ??= now;
    this.saw(a, pane);
    if (a.running !== null) return;

    const up = now - a.readySince;
    const due = START_CHECKS_MS.filter((ms) => up >= ms).length;
    if (due > a.startAsks) {
      const first = a.startAsks === 0;
      a.startAsks = due;
      const asked = this.ask(agentId, "start");
      if (first && pane !== null) {
        const evidence = paneSignInEvidence(pane);
        if (evidence !== null) {
          void asked.then((signedIn) => {
            if (signedIn === true) a.redrawn = screenOf(pane, evidence);
          });
        }
      }
      return;
    }
    if (a.held) {
      if (now - a.lastAsk >= HELD_GAP_MS) void this.ask(agentId, "signed out");
      return;
    }
    const evidence = pane === null ? null : paneSignInEvidence(pane);
    if (pane === null || evidence === null) return;
    const screen = screenOf(pane, evidence);
    const seen = a.screens.get(screen) ?? { asks: 0, last: Number.NEGATIVE_INFINITY };
    if (seen.asks >= SCREEN_ASKS || now - seen.last < SCREEN_GAP_MS) return;
    a.screens.delete(screen);
    a.screens.set(screen, { asks: seen.asks + 1, last: now });
    if (a.screens.size > SCREENS_KEPT) a.screens.delete(a.screens.keys().next().value!);
    void this.ask(agentId, "screen");
  }

  private saw(a: Agent, pane: string | null): void {
    if (pane === null) return;
    a.failureShown = paneAuthFailure(pane) !== null || headerSaysExpired(pane);
    if (a.held && a.failureShown) a.failed = true;
  }

  /**
   * Ask now, or join the ask under way. True: signed in. False: signed out,
   * said twice. Null: no answer, one lone "signed out", or an answer that came
   * after {@link forget}. Never throws.
   */
  ask(agentId: string, why: Why, pane: string | null = null): Promise<boolean | null> {
    const a = this.of(agentId);
    this.saw(a, pane);
    if (a.running !== null) return a.running;
    const run = this.run(agentId, a, why).finally(() => {
      a.running = null;
    });
    a.running = run;
    return run;
  }

  private async run(agentId: string, a: Agent, why: Why): Promise<boolean | null> {
    const once = async (): Promise<boolean | null> => {
      a.lastAsk = this.deps.now();
      const answer = await this.deps.status(agentId).catch(() => null);
      if (this.agents.get(agentId) !== a) return null;
      if (answer === null && !a.saidNoAnswer) {
        a.saidNoAnswer = true;
        this.say(agentId, "no answer", why);
      }
      return answer;
    };
    let answer = await once();
    if (answer === false && !a.held) {
      await this.deps.sleep(CONFIRM_MS);
      if (this.agents.get(agentId) !== a) return null;
      answer = await once();
    }
    if (answer === null || this.agents.get(agentId) !== a) return null;
    const was = a.held;
    a.held = !answer;
    if (a.held && !was) a.failed = a.failureShown;
    if (a.held !== was || why !== "signed out") this.say(agentId, answer ? "signed in" : "signed out", why);
    if (a.held !== was) this.deps.changed(agentId);
    return answer;
  }

  private say(agentId: string, answer: string, why: Why): void {
    const asked = { start: "after a start", screen: "its screen shows a sign-in error", core: "core asked", "signed out": "it was signed out" }[why];
    this.deps.log(`agent ${agentId}: sign-in check: ${answer} (${asked})`);
  }
}
