/**
 * Codex's own device-code login, driven for a native agent that has no
 * terminal (core task 01a10315 stage 4).
 *
 * `codex login --device-auth` prints a URL on auth.openai.com and a one-time
 * code, then polls OpenAI until the person enters that code on OpenAI's own
 * page in their own browser. The code grants nothing by itself: the login
 * finishes only when the person approves it there. So the code and the URL
 * may be shown to the agent's owner in Burrow, and nothing else may: the
 * token Codex then saves (`auth.json` in CODEX_HOME) is never read, logged
 * or sent by anything here. This module only ever runs `codex login
 * --device-auth` and `codex login status`, and writes the agent's status file.
 *
 * This is NOT a Claude login; nothing here is used for the `claude_code`
 * harness. Until core task 01a1b365 Burrow never relayed a Claude login (core
 * task 01a17b10). That task changed it: the owner signs in on Anthropic's
 * page and pastes the code it shows, which reaches the agent's own `claude
 * auth login` on its stdin (claude_login.ts). Unlike this module's device
 * code, that code is never shown, written to a status file or reported.
 *
 * MEASURED, not remembered (codex-cli 0.162.0, a throwaway node:22 container,
 * fresh HOME and CODEX_HOME, 2026-10-30; the transcript, with the code
 * replaced, is test/fixtures/codex-device-auth-0.162.0.txt):
 *
 *   - stdout, coloured with ANSI escapes even when it is a pipe;
 *   - "1. Open this link in your browser and sign in to your account", then
 *     an indented `https://auth.openai.com/codex/device`;
 *   - "2. Enter this one-time code (expires in 15 minutes)", then an indented
 *     code shaped `XXXX-XXXXX` (upper-case letters and digits);
 *   - `codex login status` exits 1 and prints "Not logged in" when it is not;
 *   - left alone, the login ends exactly 15 minutes later with exit 1 and, on
 *     stderr, "Error logging in with device code: device auth timed out after
 *     15 minutes" (measured 21:18:24Z to 21:33:24Z);
 *   - killed with SIGTERM it exited 0 without logging in, so an exit code is
 *     never taken as a login: `codex login status` decides.
 *
 * Runs inside the agent's unit (runner.ts), so as the agent's own uid, with
 * CODEX_HOME at the path burrow-cli's `codexHomeFor` resolves for the work
 * dir (`<work dir>/.codex`, burrow-cli 9a8ef75 src/commands/codex.ts).
 */
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { MODELS_FILE, modelsFileProblem, writeCreditsLines } from "./codex_models.ts";

/** Status file shapes this module writes (the agent host reads them, agents.ts `observe`). */
export type CodexStatus =
  | { state: "starting"; detail?: string }
  | { state: "needs_login"; login: { step: "device_code"; url: string; code: string } }
  | { state: "ready" };

export interface DeviceAuth {
  url: string;
  code: string;
  /** From "(expires in N minutes)", in seconds; null when the line is not there. */
  expiresInS: number | null;
}

/** At most one `codex login --device-auth` start per this window. */
export const RESTART_THROTTLE_MS = 60_000;

const ANSI = /\x1b\[[0-9;?]*[A-Za-z]/g;
/** Only OpenAI's own sign-in host. Anything else is not a Codex device login and is not shown. */
const DEVICE_URL = /^https:\/\/auth\.openai\.com\/[A-Za-z0-9/_-]*$/;
/** Core keeps a code only when it matches this (reconciler.ex); so does the host. */
export const DEVICE_CODE = /^[A-Z0-9-]{4,16}$/;
const CODE_SHAPE = /^[A-Z0-9]+(?:-[A-Z0-9]+)+$/;

export function stripAnsi(text: string): string {
  return text.replace(ANSI, "");
}

/**
 * The URL and code from `codex login --device-auth`'s stdout so far, or null
 * until both have been printed. Each value is the trimmed line FOLLOWING its
 * numbered instruction, as measured; a value of any other shape is refused.
 */
export function parseDeviceAuth(stdout: string): DeviceAuth | null {
  const lines = stripAnsi(stdout).split(/\r?\n/).map((l) => l.trim());
  let url: string | null = null;
  let code: string | null = null;
  let expiresInS: number | null = null;
  for (let i = 0; i < lines.length - 1; i++) {
    const line = lines[i]!;
    const next = lines[i + 1]!;
    if (/^1\.\s.*\blink\b/i.test(line) && DEVICE_URL.test(next)) url = next;
    if (/^2\.\s.*\bone-time code\b/i.test(line) && CODE_SHAPE.test(next) && DEVICE_CODE.test(next)) {
      code = next;
      const m = /expires in (\d+) minutes?/i.exec(line);
      expiresInS = m ? Number(m[1]) * 60 : null;
    }
  }
  return url !== null && code !== null ? { url, code, expiresInS } : null;
}

/** burrow-cli's `codexHomeFor({}, root)`: the agent's Codex home inside its work dir. */
export function codexHomeFor(workDir: string): string {
  return join(workDir, ".codex");
}

/**
 * Codex's environment: what a CLI needs to run and reach OpenAI, plus its
 * home. Nothing from the agent's env file (an API key there is not Codex's).
 */
export function codexEnv(env: Record<string, string | undefined>, codexHome: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const k of ["PATH", "HOME", "USER", "LANG", "LC_ALL", "TMPDIR", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "HTTPS_PROXY", "NO_PROXY"]) {
    const v = env[k];
    if (v !== undefined && v !== "") out[k] = v;
  }
  out.CODEX_HOME = codexHome;
  return out;
}

export interface LoginChild {
  /** Resolves with the exit code. */
  exited: Promise<number>;
  kill(): void;
}

export interface CodexLoginIo {
  /** Start a child; `onStdout` receives each stdout chunk as text. Its stderr is the unit's journal. */
  start(argv: string[], env: Record<string, string>, onStdout: (chunk: string) => void): LoginChild;
  /** Run a child to completion; only its exit code is read. */
  exitCode(argv: string[], env: Record<string, string>): Promise<number>;
  /**
   * Run a child to completion with `stdin` as its whole standard input; only
   * its exit code is read (its stdout and stderr are discarded, never logged).
   */
  feed(argv: string[], env: Record<string, string>, stdin: string): Promise<number>;
  writeStatus(status: CodexStatus): void;
  now(): number;
  sleep(ms: number): Promise<void>;
  log(line: string): void;
  stopping(): boolean;
}

export interface CodexLoginOptions {
  codexBin: string;
  codexHome: string;
  env: Record<string, string>;
  /** The description of Burrow's models, for an agent on credits. Default {@link MODELS_FILE}. */
  modelsFile?: string;
}

/** `codex login status`: exit 0 is logged in (burrow-cli codex.ts `codexLoggedIn`, re-measured on 0.162.0). */
export async function codexLoggedIn(io: CodexLoginIo, opts: CodexLoginOptions): Promise<boolean> {
  return (await io.exitCode([opts.codexBin, "login", "status"], opts.env)) === 0;
}

/**
 * One `codex login --device-auth`, as this agent. As soon as its stdout
 * carries the URL and the code, the status file says
 * `{state: "needs_login", login: {step: "device_code", url, code}}`; nothing
 * else from that output is kept. Resolves with the child's exit code.
 */
export async function startDeviceLogin(agentId: string, io: CodexLoginIo, opts: CodexLoginOptions): Promise<number> {
  let seen = "";
  let shown = false;
  const child = io.start([opts.codexBin, "login", "--device-auth"], opts.env, (chunk) => {
    if (shown) return;
    seen += chunk;
    const auth = parseDeviceAuth(seen);
    if (auth === null) return;
    shown = true;
    seen = "";
    io.writeStatus({ state: "needs_login", login: { step: "device_code", url: auth.url, code: auth.code } });
    const expiry = auth.expiresInS === null ? "" : `, expires in ${Math.round(auth.expiresInS / 60)} min`;
    // The code is not a credential, but there is no reason for it in a log.
    io.log(`agent ${agentId}: codex device login waiting for its owner on auth.openai.com${expiry}`);
  });
  const exitCode = await child.exited;
  if (!shown) io.log(`agent ${agentId}: codex login --device-auth exited ${exitCode} before printing a code`);
  return exitCode;
}

/**
 * Until Codex is logged in: a device login, and another when one ends
 * without a login (the code expired), at most one start per
 * {@link RESTART_THROTTLE_MS}. True once `codex login status` exits 0; false
 * when the unit is stopping. For an agent with its own login only.
 */
export async function ensureCodexLogin(agentId: string, io: CodexLoginIo, opts: CodexLoginOptions): Promise<boolean> {
  // An agent that left credits has Codex's own list of models and its web search again, before Codex runs.
  writeCreditsLines(opts.codexHome, null, opts.modelsFile);
  let lastStart: number | null = null;
  for (;;) {
    if (io.stopping()) return false;
    if (await codexLoggedIn(io, opts)) {
      io.writeStatus({ state: "starting" });
      return true;
    }
    if (lastStart !== null) {
      const wait = lastStart + RESTART_THROTTLE_MS - io.now();
      if (wait > 0) await io.sleep(wait);
      if (io.stopping()) return false;
    }
    lastStart = io.now();
    const exitCode = await startDeviceLogin(agentId, io, opts);
    // Exit 0 is not trusted on its own: `codex login status` decides.
    if (exitCode !== 0) io.log(`agent ${agentId}: codex device login ended (exit ${exitCode}); starting a fresh one`);
  }
}

/** Write the status file the agent host reads: temp file and rename, so a reader never sees half of it. */
export function writeStatusFile(path: string, status: CodexStatus): void {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const tmp = `${path}.tmp.${process.pid}`;
  writeFileSync(tmp, `${JSON.stringify(status)}\n`, { mode: 0o600 });
  renameSync(tmp, path);
}

/**
 * METERED agents (credits step 4, core task 01a22e45 stage 3): Codex reaches
 * the model through core's per-agent relay instead of an OpenAI login. Core
 * puts three names in the agent's env file (NativeLogin.start_env):
 * CODEX_RELAY_KEY (the agent's own brk_ key for core's relay; never a gateway
 * or provider key), CODEX_RELAY_BASE_URL (`<core>/api/agents/llm/openai/v1`)
 * and CODEX_RELAY_MODEL. With them the runner, before anything else:
 *
 *   1. pipes the key on STDIN to `codex login --with-api-key` (never argv, so
 *      no `ps` and no journal line can show it), and confirms with `codex
 *      login status`;
 *   2. writes `openai_base_url` and `model` into `$CODEX_HOME/config.toml`,
 *      replacing only those two top-level keys and rewriting them on every
 *      start, so an owner's edit cannot strand the agent;
 *   3. skips the device login.
 *
 * Before step 1 it points Codex at the description of Burrow's models, or takes
 * that line out again when the file is no good, and switches Codex's web search
 * off, which core's relay does not have (codex_models.ts).
 *
 * MEASURED on codex-cli 0.162.0 (throwaway node:22 container, fresh HOME and
 * CODEX_HOME, against a local fake Responses server, 2026-11-30; transcript
 * with the key redacted in test/fixtures/codex-relay-0.162.0.txt):
 *
 *   - `codex login --with-api-key` exists and reads the key from stdin
 *     (trailing newline trimmed); `codex login status` exits 1 before and 0
 *     after, printing a masked key (so its output is discarded here);
 *   - `openai_base_url` in `$CODEX_HOME/config.toml` is honoured: every
 *     request went to `<openai_base_url>/responses`, with the key as Bearer;
 *   - Codex first tries a WebSocket upgrade (GET `/responses`, 7 tries per
 *     session) and falls back to HTTPS POST `/responses` on a non-101 answer;
 *   - each POST body carries `store: false`, `stream: true`, NO
 *     `previous_response_id` and NO `max_output_tokens` (the whole history is
 *     re-sent each turn); no `/models` call was made.
 */
export interface CodexRelay {
  key: string;
  baseUrl: string;
  model: string;
}

export const RELAY_ENV = { key: "CODEX_RELAY_KEY", baseUrl: "CODEX_RELAY_BASE_URL", model: "CODEX_RELAY_MODEL" } as const;

const RELAY_MODEL = /^[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,199}$/;

/**
 * The relay settings from the agent's env, `null` when CODEX_RELAY_KEY is not
 * set (an own-login agent: the device login, unchanged), or a reason string
 * when the key is set but the rest cannot be used. The reason never carries a
 * value.
 */
export function relayFromEnv(env: Record<string, string | undefined>): CodexRelay | null | string {
  const key = env[RELAY_ENV.key];
  if (key === undefined || key === "") return null;
  if (!/^[\x21-\x7e]{1,512}$/.test(key)) return `${RELAY_ENV.key} is not a single printable token`;
  const baseUrl = env[RELAY_ENV.baseUrl] ?? "";
  let url: URL;
  try {
    url = new URL(baseUrl);
  } catch {
    return `${RELAY_ENV.baseUrl} is not a URL`;
  }
  if ((url.protocol !== "https:" && url.protocol !== "http:") || url.username !== "" || url.password !== "" || url.search !== "" || url.hash !== "") {
    return `${RELAY_ENV.baseUrl} is not a plain http(s) URL`;
  }
  const model = env[RELAY_ENV.model] ?? "";
  if (!RELAY_MODEL.test(model)) return `${RELAY_ENV.model} is not a model id`;
  return { key, baseUrl: baseUrl.replace(/\/+$/, ""), model };
}

/** The two config.toml keys the relay owns. */
export const RELAY_CONFIG_KEYS = ["openai_base_url", "model"] as const;

const TOML_TABLE = /^\s*\[/;
const tomlKeyLine = (key: string) => new RegExp(`^\\s*(?:${key}|"${key}"|'${key}')\\s*=`);

/**
 * `text` with the top-level `openai_base_url` and `model` set to the relay's,
 * every other line kept as it was. Only lines before the first `[table]`
 * header are top-level; a `model` inside a table (a profile, a provider) is
 * not touched. JSON string escaping is valid TOML basic-string escaping.
 */
export function setRelayConfig(text: string, relay: Pick<CodexRelay, "baseUrl" | "model">): string {
  const lines = text === "" ? [] : text.replace(/\r\n/g, "\n").replace(/\n$/, "").split("\n");
  const firstTable = lines.findIndex((l) => TOML_TABLE.test(l));
  const top = firstTable === -1 ? lines : lines.slice(0, firstTable);
  const rest = firstTable === -1 ? [] : lines.slice(firstTable);
  const kept = top.filter((l) => !RELAY_CONFIG_KEYS.some((k) => tomlKeyLine(k).test(l)));
  const ours = [`openai_base_url = ${JSON.stringify(relay.baseUrl)}`, `model = ${JSON.stringify(relay.model)}`];
  return `${[...ours, ...kept, ...rest].join("\n")}\n`;
}

/** Rewrite `$CODEX_HOME/config.toml` with the relay's two keys (temp file and rename, 0600). */
export function writeRelayConfig(codexHome: string, relay: CodexRelay): void {
  mkdirSync(codexHome, { recursive: true, mode: 0o700 });
  const path = join(codexHome, "config.toml");
  const before = existsSync(path) ? readFileSync(path, "utf8") : "";
  const tmp = `${path}.tmp.${process.pid}`;
  writeFileSync(tmp, setRelayConfig(before, relay), { mode: 0o600 });
  renameSync(tmp, path);
}

export type RelayLoginResult = "ready" | "failed" | "stopping";

/**
 * Steps 1-3 of the relay path. "ready" once `codex login status` exits 0 and
 * the config is written; "failed" when Codex did not take the key. Nothing
 * logged or written to the status file carries the key.
 */
export async function ensureRelayLogin(
  agentId: string,
  io: CodexLoginIo,
  opts: CodexLoginOptions,
  relay: CodexRelay,
  writeConfig: (codexHome: string, relay: CodexRelay) => void = writeRelayConfig,
): Promise<RelayLoginResult> {
  if (io.stopping()) return "stopping";
  // Before Codex runs at all: with a bad file even its login fails.
  const file = opts.modelsFile ?? MODELS_FILE;
  const problem = modelsFileProblem(relay.model, file);
  if (problem !== null) io.log(`agent ${agentId}: Codex runs without Burrow's model list ${file}: ${problem}`);
  writeCreditsLines(opts.codexHome, { list: problem === null ? file : null }, file);
  const exitCode = await io.feed([opts.codexBin, "login", "--with-api-key"], opts.env, `${relay.key}\n`);
  if (io.stopping()) return "stopping";
  if (exitCode !== 0 || !(await codexLoggedIn(io, opts))) {
    io.log(`agent ${agentId}: codex login --with-api-key exited ${exitCode} and codex is not logged in; the relay key was not accepted`);
    io.writeStatus({ state: "starting", detail: "Codex did not accept the relay key" });
    return "failed";
  }
  writeConfig(opts.codexHome, relay);
  io.log(`agent ${agentId}: codex logged in to the relay; model ${relay.model}`);
  io.writeStatus({ state: "starting" });
  return "ready";
}
