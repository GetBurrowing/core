/**
 * Does an agent's API key still work? (task 01a10322 stage 7, round 2)
 *
 * THE GAP. An agent that worked on a valid key and is then given an invalid
 * one resumes its Claude Code session; the launch reads ready, no 401 notice
 * is drawn in the pane, and the dev channel drops every inbound message
 * (gate case 7009, measured). suite-cli's status file says `ready`, so
 * nothing the host observes changes, and the mention ends with no reply and
 * no notice.
 *
 * THE CHECK. When core's no-reply watchdog fires for an agent, it asks the
 * host (`agent.check_auth`). The host reads the agent's own env file and, if
 * it holds an `ANTHROPIC_API_KEY`, sends ONE request to the API's model list
 * with that key, which is where Claude Code itself sends it. 401 is
 * `rejected`; a 2xx is `ok`; anything else, including no key, is `unknown`.
 *
 * A metered agent (task 01a22e24 stage 3) carries no `ANTHROPIC_API_KEY`:
 * core gives it `ANTHROPIC_AUTH_TOKEN` (its per-agent `brk_` relay key) and
 * `ANTHROPIC_BASE_URL` pointing at core's LLM relay, and Claude Code sends
 * that token as `authorization: Bearer`. The check does the same, against
 * the relay's `/v1/models`. An `ANTHROPIC_API_KEY` wins when both are set,
 * as it does in Claude Code.
 *
 * A SUBSCRIPTION LOGIN (task 01a27560 stage 1). A Claude Code agent signed
 * in with the person's own subscription has no key in its env, so the check
 * above answers `unknown`. Its sign-in can still expire: every turn then
 * ends in "Login expired · Please run /login" while the unit, and the
 * status file, read running. For that agent the host reads the agent's PANE
 * (the same read-only capture as "Recent output", pane.ts), at every watch
 * and not only on check_auth (task 01a29d2c), and asks Claude Code itself
 * whether it is signed in when the pane gives a reason to (sign_in.ts, which
 * says when and why). The pane alone decides only what Claude Code's own
 * answer cannot: check_auth is `rejected` too when the last turn above the
 * input box failed with an auth error a signed-in agent can have
 * ({@link paneAuthFailure}, host.ts `handleCheckAuth`). The pane is read; the
 * credential never is: Claude Code's OAuth credentials are never read, sent
 * or checked here, that login stays the person's, through Anthropic's own
 * flow. Pane text never leaves the host on this path: only the enum does,
 * and the log names only the matched constant.
 *
 * The key travels in a request header from this process, never in an argv,
 * and is never logged.
 */
import { existsSync, lstatSync, readFileSync } from "node:fs";
import { envFile } from "./ids.ts";

export type AuthResult = "ok" | "rejected" | "unknown" | "endpoint_unreachable";

/**
 * `agent.check_auth` for the sandboxed `openai_compatible` harness (core task
 * 01a2337d stage 3): no request from here (this host never holds a route the
 * sandbox lacks, and the key is the bridge's). The bridge's own status file
 * answers: `ok`, `endpoint_unreachable`, anything else `unknown`. Pure.
 */
export function piAuthResult(status: { state?: unknown } | null): AuthResult {
  if (status?.state === "ok") return "ok";
  if (status?.state === "endpoint_unreachable") return "endpoint_unreachable";
  return "unknown";
}

export const DEFAULT_API_BASE = "https://api.anthropic.com";
export const CHECK_TIMEOUT_MS = 8_000;

/** The inverse of agents.ts `renderEnvFile`: `KEY='value'` lines, comments skipped. Pure. */
export function parseEnvFile(content: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const line of content.split("\n")) {
    const m = /^([A-Z_][A-Z0-9_]*)=(.*)$/.exec(line);
    if (m === null) continue;
    const [, name, raw] = m as unknown as [string, string, string];
    if (raw.length >= 2 && raw.startsWith("'") && raw.endsWith("'")) {
      out[name] = raw.slice(1, -1).replace(/\\(['\\])/g, "$1");
    } else {
      out[name] = raw;
    }
  }
  return out;
}

/** The agent's env, from its root-owned-directory env file, or null. */
export function readAgentEnv(agentId: string): Record<string, string> | null {
  const path = envFile(agentId);
  try {
    if (!existsSync(path) || !lstatSync(path).isFile()) return null;
    return parseEnvFile(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

export type Fetch = (url: string, init: { method: string; headers: Record<string, string>; signal: AbortSignal }) => Promise<{ status: number }>;

/**
 * The credential header Claude Code would send for this env, or null for
 * none: `x-api-key` for `ANTHROPIC_API_KEY`, else `authorization: Bearer`
 * for `ANTHROPIC_AUTH_TOKEN`. Pure.
 */
export function authHeaders(env: Record<string, string> | null): Record<string, string> | null {
  const key = env?.ANTHROPIC_API_KEY;
  if (key !== undefined && key !== "") return { "x-api-key": key };
  const token = env?.ANTHROPIC_AUTH_TOKEN;
  if (token !== undefined && token !== "") return { authorization: `Bearer ${token}` };
  return null;
}

/** Classify one key, with one request. Never throws. */
export async function checkApiKey(env: Record<string, string> | null, fetchImpl: Fetch, timeoutMs = CHECK_TIMEOUT_MS): Promise<AuthResult> {
  const credential = authHeaders(env);
  if (credential === null) return "unknown";
  const base = (env?.ANTHROPIC_BASE_URL || DEFAULT_API_BASE).replace(/\/+$/, "");
  if (!/^https?:\/\//.test(base)) return "unknown";
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const res = await fetchImpl(`${base}/v1/models?limit=1`, {
      method: "GET",
      headers: { ...credential, "anthropic-version": "2023-06-01" },
      signal: controller.signal,
    });
    if (res.status === 401) return "rejected";
    if (res.status >= 200 && res.status < 300) return "ok";
    return "unknown";
  } catch {
    return "unknown";
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Claude Code's auth failures, all six in the 2.1.295 and the 2.1.354 binary
 * (`·` is stored there as the single byte 0xB7: a UTF-8 grep finds none of
 * them), copied word for word from burrow-cli
 * src/claude_login.ts `AUTH_ERRORS` at burrow-cli commit 9e444ad (core
 * cannot import burrow-cli). test/fixtures/burrow-cli-auth-errors-9e444ad.txt
 * holds the same list with the commit, so a change on one side is a diff.
 */
export const PANE_AUTH_ERRORS = [
  "Invalid API key · Fix external API key",
  "Invalid auth token · Fix external auth token",
  "Not logged in · Please run /login",
  "Authentication required · Sign in again to continue",
  "OAuth token revoked · Please run /login",
  "Login expired · Please run /login",
] as const;

export type PaneAuthError = (typeof PANE_AUTH_ERRORS)[number];

/** How far up the pane the check looks. */
export const PANE_AUTH_LINES = 60;

const PANE_RULE = /^─{10,}$/;

/** The pane's last {@link PANE_AUTH_LINES} lines, and its input box as [upper rule, lower rule], or null. */
function readPane(pane: string): { lines: string[]; box: [number, number] | null } {
  const all = pane.split("\n").map((l) => l.trimEnd());
  while (all.length > 0 && all[all.length - 1]!.trim() === "") all.pop();
  const lines = all.slice(-PANE_AUTH_LINES);
  const rules: number[] = [];
  for (let i = lines.length - 1; i >= 0 && rules.length < 2; i--) {
    if (PANE_RULE.test(lines[i]!.trim())) rules.push(i);
  }
  return { lines, box: rules.length === 2 ? [rules[1]!, rules[0]!] : null };
}

/** The lines above the input box; all of them when there is none. Pure. */
export function aboveInput(pane: string): string[] {
  const { lines, box } = readPane(pane);
  return box === null ? lines : lines.slice(0, box[0]);
}

/**
 * Claude Code's signed-out mark, at the end of a line. Both spellings are
 * burrow-cli's (src/claude_login.ts `notLoggedIn`): 2.1.295 writes `Run`,
 * 2.1.354 `run`.
 */
const SIGNED_OUT_MARK = /Not logged in · [Rr]un \/login$/;

export type SignInEvidence = PaneAuthError | "signed-out mark";

/**
 * A reason to ask Claude Code whether it is signed in, or null. Pure. Never
 * the answer: an agent can quote every one of these words (sign_in.ts).
 *
 * {@link paneAuthFailure}'s error, or the signed-out mark. The mark counts at
 * the end of a line below the input box (its own line, or the footer's), or
 * alone on the line directly above the box's upper rule. A reply is always
 * kept apart from the box by a blank line, which is what tells a quote of the
 * mark from the mark. The box counts only with its input line, which is `❯`
 * and a no-break space.
 */
export function paneSignInEvidence(pane: string): SignInEvidence | null {
  const error = paneAuthFailure(pane);
  if (error !== null) return error;
  const { lines, box } = readPane(pane);
  if (box === null || !/^❯(?:[\u00a0 ]|$)/.test(lines[box[0] + 1] ?? "")) return null;
  if (lines.slice(box[1] + 1).some((l) => SIGNED_OUT_MARK.test(l))) return "signed-out mark";
  const above = (lines[box[0] - 1] ?? "").trimStart();
  return SIGNED_OUT_MARK.test(above) && above.startsWith("Not logged in") ? "signed-out mark" : null;
}

/**
 * The auth error of the last turn above Claude Code's input box, or null. Pure.
 *
 * Deliberately looser than burrow-cli's `authError`, and with no launch
 * baseline. It says what the last turn did, not whether the agent is signed
 * in: Claude Code draws an old error again after a good sign-in and a restart.
 * Its callers know that (sign_in.ts `isRedrawn`).
 *
 * The pane's bottom is the input box: a rule line, the `❯` line (which may
 * hold text the person typed and never sent, or, on 2.1.354, a placeholder
 * such as `Once fixed, send a message`), a rule line, then the footer
 * (`⏵⏵ …`). Everything from the upper of those two rules down is skipped,
 * whatever it says. Above it, scanning the last {@link PANE_AUTH_LINES}
 * lines bottom-up:
 *   - passed over (neither a match nor a stop): blank lines, rule lines, an
 *     empty `❯`, `✻` lines (a turn's "done" line or a spinner; 2.1.354 may
 *     draw none after a failed turn);
 *   - a `←` line (an inbound channel message) reached before any error is a
 *     newer turn that has not failed: null;
 *   - a line that contains an auth error (a leading `⎿`, `●` or `⏺` stripped)
 *     is the answer. This test comes BEFORE the reply stop: Claude Code draws
 *     a failed channel turn's error as a `●` line (measured on a field pane);
 *   - a `●` / `⏺` line with no auth error is a newer reply or tool call: null;
 *   - a submitted `❯ <text>` prompt with turn output below it (any line the
 *     rules above did not skip, e.g. `/login` and what it printed) is newer
 *     than any error above it: null.
 */
export function paneAuthFailure(pane: string): PaneAuthError | null {
  const lines = aboveInput(pane);
  let output = false;
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i]!.trim();
    if (line === "" || PANE_RULE.test(line) || line === "❯") continue;
    if (line.startsWith("←")) return null;
    const body = line.replace(/^[⎿●⏺]\s*/, "").trim();
    const error = PANE_AUTH_ERRORS.find((a) => body.includes(a));
    if (error !== undefined) return error;
    if (line.startsWith("●") || line.startsWith("⏺")) return null;
    if (line.startsWith("❯ ")) {
      if (output) return null;
      continue;
    }
    // `✻`, a non-auth `⎿`, a dialog: any of it below a prompt is that prompt's output.
    output = true;
  }
  return null;
}
