/**
 * An agent's recent pane text, for Burrow's read-only "Recent output"
 * disclosure (core task 01a10322 stage 6).
 *
 * READ ONLY. This captures the pane; nothing in this daemon ever types into
 * it, and no command from core carries keystrokes. The one value core may
 * now pass on for a Claude login (task 01a1b365: the code the owner pastes
 * after signing in on Anthropic's page) goes to a separate `claude auth
 * login` child's stdin (claude_login.ts), never to this pane or any tmux
 * session.
 *
 * WHAT IT WITHHOLDS. A pane that shows a Claude login screen (the method
 * chooser, the sign-in URL and paste prompt, the API-key confirmation) is not
 * sent at all: `hidden: "login"`, no lines. Every other line is scrubbed of
 * anything shaped like a credential. Core applies the same rules again
 * (`Platform.AgentHost.Redact`), so neither side is trusted alone.
 */
import type { Runner } from "./exec.ts";
import { SESSION, isAgentId, runDir, userName } from "./ids.ts";

export const MAX_LINES = 200;
export const MAX_LINE = 500;

export const LOGIN_MARKERS = [
  "Select login method",
  "Paste code here",
  // Up to 2.1.295, then 2.1.354.
  "Browser didn't open? Use the url below to sign in",
  "Browser didn't open? Use the URL below to sign in",
  "/oauth/authorize",
  "/oauth/code/callback",
  "Detected a custom API key in your environment",
] as const;

const SCRUBS: [RegExp, string][] = [
  // `+`, not `*`: scrubbing is idempotent, so core's second pass over this
  // output leaves "sk-ant-[redacted]" as it is.
  [/sk-ant-[A-Za-z0-9_.-]+/g, "sk-ant-[redacted]"],
  [/\b((?:ANTHROPIC_API_KEY|ANTHROPIC_AUTH_TOKEN|CLAUDE_CODE_OAUTH_[A-Z_]+)\s*[:=]\s*)\S+/g, "$1[redacted]"],
  [/([?&](?:code|state|code_challenge)=)[^&\s]+/g, "$1[redacted]"],
  [/\b(Bearer\s+)\S+/gi, "$1[redacted]"],
];

/**
 * The sandboxed harness's output rules (core task 01a2337d stage 3), the same
 * as burrow-cli's `burrow pi` redactor (src/pi/redact.ts), which already ran
 * on every line before it reached the journal. Applied again here, and a
 * third time in core (`Platform.AgentHost.Redact`), so no side is trusted
 * alone:
 *   - known values: the agent's endpoint key and runtime token, wherever they appear;
 *   - a `Bearer` value; an `sk-`-shaped key; URL userinfo;
 *   - a `token=`, `access_token=`, `api_key=`, `apikey=` or `key=` query value;
 *   - JSON `"apiKey"` / `"api_key"` / `"token"` / `"secret"` / `"password"` /
 *     `"authorization"` / `"auth"` values, and YAML / env / CLI
 *     `apiKey: v`, `api_key=v`, `token: v`, `secret=v`, `password: v`.
 * Idempotent: a second pass over its own output changes nothing.
 */
export const ENDPOINT_REDACTED = "[redacted]";
/** A known value shorter than this is not replaced literally (it would shred every line). */
export const MIN_KNOWN_SECRET = 6;

export const ENDPOINT_SCRUBS: [RegExp, string][] = [
  [/\b(Bearer)\s+[^\s"',;}]+/gi, `$1 ${ENDPOINT_REDACTED}`],
  [/\bsk-[A-Za-z0-9_-]{6,}/g, ENDPOINT_REDACTED],
  [/\b([a-z][a-z0-9+.-]*:\/\/)[^\s/@"']+@/gi, `$1${ENDPOINT_REDACTED}@`],
  [/([?&](?:token|access_token|api_key|apikey|key)=)[^&\s"']+/gi, `$1${ENDPOINT_REDACTED}`],
  [/("(?:api[_-]?key|apikey|token|secret|password|authorization|auth)"\s*:\s*)"[^"]*"/gi, `$1"${ENDPOINT_REDACTED}"`],
  [/\b((?:api[_-]?key|apikey|token|secret|password)\s*[:=]\s*)(['"]?)[^\s'",}&]+\2/gi, `$1$2${ENDPOINT_REDACTED}$2`],
];

const escapeRe = (v: string): string => v.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** One line or text through the known values, then {@link ENDPOINT_SCRUBS}. Pure. */
export function scrubEndpointText(text: string, known: readonly string[] = []): string {
  const values = [...new Set(known.filter((v) => v.length >= MIN_KNOWN_SECRET))].sort((a, b) => b.length - a.length);
  let out = values.length === 0 ? text : text.replace(new RegExp(values.map(escapeRe).join("|"), "g"), ENDPOINT_REDACTED);
  for (const [re, rep] of ENDPOINT_SCRUBS) out = out.replace(re, rep);
  return out;
}

/**
 * "Recent output" for the sandboxed harness. It has no pane: the lines are
 * the unit's journal (the bridge's own, already redacted output), scrubbed
 * with the Claude rules, then {@link scrubEndpointText}, capped like a pane.
 */
export function redactSandboxedOutput(lines: string[], known: readonly string[]): PaneOutput {
  return { lines: lines.slice(-MAX_LINES).map((l) => scrubEndpointText(scrubLine(l), known).slice(0, MAX_LINE)), hidden: null };
}

export interface PaneOutput {
  lines: string[];
  hidden: "login" | null;
}

export function isLoginScreen(lines: string[]): boolean {
  return lines.some((l) => LOGIN_MARKERS.some((m) => l.includes(m)));
}

export function scrubLine(line: string): string {
  let out = line;
  for (const [re, rep] of SCRUBS) out = out.replace(re, rep);
  return out.slice(0, MAX_LINE);
}

/** Captured text → what may leave this machine. Pure. */
export function redactPane(text: string, statusSaysLogin: boolean): PaneOutput {
  const lines = text.split("\n").map((l) => l.trimEnd());
  while (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
  if (statusSaysLogin || isLoginScreen(lines)) return { lines: [], hidden: "login" };
  return { lines: lines.slice(-MAX_LINES).map(scrubLine), hidden: null };
}

/** The argv that captures the last `n` lines of the agent's pane, as the agent. */
export function captureArgv(agentId: string, n: number): string[] {
  if (!isAgentId(agentId)) throw new Error("not an agent id");
  const lines = Math.max(1, Math.min(MAX_LINES, Math.floor(n)));
  return [
    "runuser",
    "-u",
    userName(agentId),
    "--",
    "env",
    `TMUX_TMPDIR=${runDir(agentId)}`,
    "tmux",
    "capture-pane",
    "-p",
    "-J",
    "-t",
    `=${SESSION}:`,
    "-S",
    `-${lines}`,
  ];
}

export async function agentPane(runner: Runner, agentId: string, n: number, statusSaysLogin: boolean): Promise<PaneOutput> {
  if (statusSaysLogin) return { lines: [], hidden: "login" };
  const r = await runner.run(captureArgv(agentId, n));
  if (r.exitCode !== 0) return { lines: [], hidden: null };
  return redactPane(r.stdout, false);
}
