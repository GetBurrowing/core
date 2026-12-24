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
 * or sent by anything here. For an agent on its own login this module runs
 * `codex login --device-auth` and `codex login status`, and `codex logout` for
 * a login that is Burrow's own relay's (leaveRelay, below).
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
import { existsSync, lstatSync, mkdirSync, readFileSync, renameSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

/** Status file shapes this module writes (the agent host reads them, agents.ts `observe`). */
export type CodexStatus =
  | { state: "starting"; detail?: string }
  | { state: "needs_login"; login: { step: "device_code"; url: string; code: string } }
  | { state: "ready"; login_kind: LoginKind }
  | { state: typeof CREDITS_LOGIN_LEFT; reason: LeaveRefusal };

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
  /**
   * `codex login status`: its exit code and stderr. The text can hold part of a
   * key, so {@link loginKind} is its only reader: it is never logged, kept,
   * thrown or put in a status.
   */
  loginStatus(argv: string[], env: Record<string, string>): Promise<{ exitCode: number; stderr: string }>;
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
 * when the unit is stopping.
 */
export async function ensureCodexLogin(agentId: string, io: CodexLoginIo, opts: CodexLoginOptions): Promise<boolean> {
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
 * MEASURED on codex-cli 0.162.0 (throwaway node:22 container, fresh HOME and
 * CODEX_HOME, against a local fake Responses server, 2026-11-30; transcript
 * with the key redacted in test/fixtures/codex-relay-0.162.0.txt):
 *
 *   - `codex login --with-api-key` exists and reads the key from stdin
 *     (trailing newline trimmed); `codex login status` exits 1 before and 0
 *     after, printing a masked key (so only {@link loginKind} reads it);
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

/**
 * What a Codex run that the agent starts itself needs (core task 01a2a5fc): the
 * access the agent's own Codex has (runner.ts CODEX_BRIDGE). Without them a
 * nested `codex exec` uses Codex's own sandbox. Measured with codex-cli 0.162.0
 * on Ubuntu 24.04: bubblewrap can't start ("bwrap: loopback: Failed
 * RTM_NEWADDR: Operation not permitted"), no command runs, exit code 0.
 *
 * The container's image sets both machine-wide (packaging/codex-config.toml). A
 * full_machine host is people's own computer too, so there they go into the
 * agent's own config.toml.
 */
export const NESTED_RUN_DEFAULTS = { sandbox_mode: "danger-full-access", approval_policy: "never" } as const;
export const MACHINE_CODEX_CONFIG = "/etc/codex/config.toml";

/**
 * `text` with the {@link NESTED_RUN_DEFAULTS} that neither it nor the
 * machine-wide config sets, each key by itself; no other byte changes. They go
 * below every other top-level line: Burrow's two relay lines stay lines 1 and 2,
 * where {@link readRelayConfig} looks for them. Null when nothing is to be
 * added, or when the file can't be read as TOML or would not say the same
 * afterwards: then it is left alone. `default_permissions` is Codex's other way
 * to set the sandbox, so with it `sandbox_mode` counts as set.
 */
export function addNestedRunDefaults(text: string, machineWide: string | null): string | null {
  try {
    const own = Bun.TOML.parse(text) as Record<string, unknown>;
    const all = { ...(machineWide === null ? {} : (Bun.TOML.parse(machineWide) as Record<string, unknown>)), ...own };
    const missing = Object.entries(NESTED_RUN_DEFAULTS).filter(([key]) => !(key in all) && !(key === "sandbox_mode" && "default_permissions" in all));
    if (missing.length === 0) return null;
    const lines = text.split(/(?<=\n)/);
    const table = lines.findIndex((l) => TOML_TABLE.test(l));
    const top = (table === -1 ? lines : lines.slice(0, table)).join("");
    const eol = text.includes("\r\n") ? "\r\n" : "\n";
    const added = missing.map(([key, value]) => `${key} = "${value}"${eol}`).join("");
    const out = `${top}${top === "" || top.endsWith("\n") ? "" : eol}${added}${table === -1 ? "" : lines.slice(table).join("")}`;
    return Bun.deepEquals(Bun.TOML.parse(out), { ...own, ...Object.fromEntries(missing) }) ? out : null;
  } catch {
    return null;
  }
}

/**
 * {@link addNestedRunDefaults} on `$CODEX_HOME/config.toml` (temp file and
 * rename; a link is left alone). It never keeps an agent from starting: without
 * the lines only its nested runs fail, and say so.
 */
export function writeNestedRunDefaults(codexHome: string, log: (line: string) => void, machineConfig: string = MACHINE_CODEX_CONFIG): void {
  const path = join(codexHome, "config.toml");
  const tmp = `${path}.tmp.${process.pid}`;
  try {
    const there = existsSync(path);
    if (there && !lstatSync(path).isFile()) return log("codex's config.toml is a link; the settings for nested runs were not added");
    const out = addNestedRunDefaults(there ? readFileSync(path, "utf8") : "", existsSync(machineConfig) ? readFileSync(machineConfig, "utf8") : null);
    if (out === null) return;
    writeFileSync(tmp, out, { mode: there ? lstatSync(path).mode & 0o777 : 0o600 });
    renameSync(tmp, path);
    log("added the settings for nested runs to codex's config.toml");
  } catch {
    rmSync(tmp, { force: true });
    log("the settings for nested runs could not be added to codex's config.toml");
  }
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
  writeRelayMarker(opts.codexHome, relay);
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

/* ------------------------------------------------------------------------- */
/* Leaving credits (core task 01a2a006)                                       */
/* ------------------------------------------------------------------------- */

/**
 * An agent that leaves credits starts without a relay key, but Codex still has
 * the relay login and the two config keys above. `codex login status` exits 0
 * on that dead login, so no sign-in ever started. {@link leaveRelay} takes
 * both away again, and nothing else: each thing is removed only on positive
 * proof that Burrow put it there.
 *
 * MEASURED on codex-cli 0.162.0 (fake keys, 2026-12-22; the texts are
 * test/fixtures/codex-login-status-0.162.0.json):
 *
 *   - `codex login status` prints to stderr which login it has, for an API key
 *     with its first eight characters;
 *   - `codex logout` removes the login, leaves config.toml byte for byte and
 *     exits 0 also when there is none;
 *   - a RESUMED thread keeps the model of its last turn, whatever config.toml
 *     says. Only a new thread takes the config's or Codex's default. So a
 *     conversation from the time on credits would go on asking the person's own
 *     login for the credits model; that is why the thread map is moved aside.
 */
export type LoginKind = "relay" | "chatgpt" | "api_key" | "unknown";

export const LOGIN_KINDS: readonly LoginKind[] = ["relay", "chatgpt", "api_key", "unknown"];

/** The status file's state when {@link leaveRelay} refused, with a {@link LeaveRefusal} as its reason. */
export const CREDITS_LOGIN_LEFT = "credits_login_left";

/** Why an agent was not started. Fixed words, never a value from the machine. */
export const LEAVE_REFUSALS = ["logout_failed", "config_unreadable", "config_is_a_link", "config_multiline_text", "config_not_written"] as const;
export type LeaveRefusal = (typeof LEAVE_REFUSALS)[number];

/** Which login `codex login status` names. Core mints `brk_` keys for its relay only (relay_key.ex). */
export function loginKind(status: { exitCode: number; stderr: string }): LoginKind | "none" {
  if (status.exitCode !== 0) return "none";
  const lines = stripAnsi(status.stderr).split(/\r?\n/).map((l) => l.trim());
  if (lines.includes("Logged in using ChatGPT")) return "chatgpt";
  const key = lines.find((l) => l.startsWith("Logged in using an API key - "));
  if (key === undefined) return "unknown";
  return key.startsWith("Logged in using an API key - brk_") ? "relay" : "api_key";
}

/** The path core's Codex relay is served at (native_login.ex). The host in front of it can change. */
const RELAY_PATH = "/api/agents/llm/openai/v1";

function isRelayUrl(value: string): boolean {
  try {
    const u = new URL(value);
    return (u.protocol === "https:" || u.protocol === "http:") && u.pathname.replace(/\/+$/, "") === RELAY_PATH;
  } catch {
    return false;
  }
}

/** A `key = "string"` line: its value (null when it is not one plain string) and the comment behind it. */
function tomlString(line: string, key: string): { value: string | null; comment: string } | null {
  const start = tomlKeyLine(key).exec(line);
  if (start === null) return null;
  const m = /^\s*(?:("(?:[^"\\]|\\.)*")|'([^']*)')\s*(#.*)?$/.exec(line.slice(start[0].length));
  if (m === null) return { value: null, comment: "" };
  try {
    return { value: m[1] !== undefined ? (JSON.parse(m[1]) as string) : m[2]!, comment: m[3] ?? "" };
  } catch {
    return { value: null, comment: "" };
  }
}

/** What config.toml says about the relay. `ours.text` is the file without Burrow's lines. */
export type RelayConfig =
  | { base: "none" | "foreign" }
  | { base: "ours"; text: string }
  | { base: "ours"; refused: "config_multiline_text" };

/**
 * Whose top-level `openai_base_url` is in `text`, and `text` without the lines
 * Burrow wrote; no other byte changes. A comment behind a removed value stays,
 * on a line of its own.
 *
 * `model` is Burrow's when it is the marker's. Without a marker (an agent that
 * left credits before there was one) only where and how {@link setRelayConfig}
 * writes it: on line 2, below Burrow's base URL on line 1.
 */
export function readRelayConfig(text: string, marker: Pick<CodexRelay, "model"> | null): RelayConfig {
  const lines = text.split(/(?<=\n)/);
  const table = lines.findIndex((l) => TOML_TABLE.test(l));
  const top = table === -1 ? lines : lines.slice(0, table);
  const bare = top.map((l) => l.replace(/\r?\n$/, ""));
  const bases = bare.flatMap((l, i) => {
    const entry = tomlString(l, "openai_base_url");
    return entry === null ? [] : [{ i, ...entry }];
  });
  if (bases.length === 0) return { base: "none" };
  const remove = new Map<number, string>();
  for (const b of bases) if (b.value !== null && isRelayUrl(b.value)) remove.set(b.i, b.comment);
  if (remove.size === 0) return { base: "foreign" };

  bare.forEach((l, i) => {
    const model = tomlString(l, "model");
    if (model === null || model.value === null) return;
    const ours = marker !== null ? model.value === marker.model : i === 1 && remove.has(0) && l === `model = ${JSON.stringify(model.value)}`;
    if (ours) remove.set(i, model.comment);
  });
  // Inside a multi-line string a line can look like a key. Burrow's own lines are above any.
  const quotes = bare.findIndex((l) => l.includes('"""') || l.includes("'''"));
  if (quotes !== -1 && Math.max(...remove.keys()) > quotes) return { base: "ours", refused: "config_multiline_text" };

  const kept = lines.map((l, i) => {
    const comment = remove.get(i);
    if (comment === undefined) return l;
    return comment === "" ? "" : comment + l.slice(bare[i]!.length);
  });
  return { base: "ours", text: kept.join("") };
}

const RELAY_MARKER = "burrow-relay.json";

/** What Burrow is about to write into config.toml, so that it can be told from a person's own later. Never the key. */
function writeRelayMarker(codexHome: string, relay: CodexRelay): void {
  mkdirSync(codexHome, { recursive: true, mode: 0o700 });
  const path = join(codexHome, RELAY_MARKER);
  const tmp = `${path}.tmp.${process.pid}`;
  writeFileSync(tmp, `${JSON.stringify({ base_url: relay.baseUrl, model: relay.model })}\n`, { mode: 0o600 });
  renameSync(tmp, path);
}

function readRelayMarker(codexHome: string): Pick<CodexRelay, "model"> | null {
  try {
    const v = JSON.parse(readFileSync(join(codexHome, RELAY_MARKER), "utf8")) as { model?: unknown } | null;
    return typeof v?.model === "string" ? { model: v.model } : null;
  } catch {
    return null;
  }
}

/** burrow-cli's map from a space to its Codex thread (codex.ts CODEX_STATE_DIR, THREADS_FILE), beside CODEX_HOME. */
export function threadsFile(codexHome: string): string {
  return join(dirname(codexHome), ".burrow-codex", "threads.json");
}

/** The three writes of {@link leaveRelay}, in its order. */
export interface LeaveFiles {
  moveThreads(codexHome: string, now: number): void;
  writeConfig(codexHome: string, text: string): void;
  removeMarker(codexHome: string): void;
}

export const liveLeaveFiles: LeaveFiles = {
  moveThreads(codexHome, now) {
    const path = threadsFile(codexHome);
    if (existsSync(path)) renameSync(path, join(dirname(path), `threads.left-credits-${now}.json`));
  },
  writeConfig(codexHome, text) {
    const path = join(codexHome, "config.toml");
    const tmp = `${path}.tmp.${process.pid}`;
    try {
      writeFileSync(tmp, text, { mode: lstatSync(path).mode & 0o777 });
      renameSync(tmp, path);
    } catch (e) {
      rmSync(tmp, { force: true }); // half a file on a full disk
      throw e;
    }
  },
  removeMarker(codexHome) {
    const path = join(codexHome, RELAY_MARKER);
    if (existsSync(path)) unlinkSync(path);
  },
};

type ConfigState = RelayConfig | { base: "unreadable" };

function configState(codexHome: string): { config: ConfigState; link: boolean } {
  const path = join(codexHome, "config.toml");
  try {
    if (!existsSync(path)) return { config: { base: "none" }, link: false };
    return { config: readRelayConfig(readFileSync(path, "utf8"), readRelayMarker(codexHome)), link: !lstatSync(path).isFile() };
  } catch {
    return { config: { base: "unreadable" }, link: false };
  }
}

/**
 * The login of an agent that is not on credits. A `brk_` key beside a base URL
 * that is not Burrow's, with no marker, may be a person's own: `unknown`.
 */
async function ownLogin(io: CodexLoginIo, opts: CodexLoginOptions, config: ConfigState): Promise<LoginKind | "none"> {
  const kind = loginKind(await io.loginStatus([opts.codexBin, "login", "status"], opts.env));
  return kind === "relay" && config.base === "foreign" && readRelayMarker(opts.codexHome) === null ? "unknown" : kind;
}

/** What `ready` reports for an agent that is not on credits: never `relay`, which only a start with a relay key is. */
export async function ownLoginKind(io: CodexLoginIo, opts: CodexLoginOptions): Promise<LoginKind> {
  const kind = await ownLogin(io, opts, configState(opts.codexHome).config);
  return kind === "relay" || kind === "none" ? "unknown" : kind;
}

/**
 * On every start without a relay key: log Burrow's relay login out, let the
 * conversations start new threads, and take Burrow's lines out of config.toml.
 * Null when Codex may go on to its own login; otherwise why the agent must not
 * start (its own login would be sent to the relay, or the dead one used).
 *
 * The config is written last, so a base URL of Burrow's that is still there
 * means "not finished" and the next start goes on. A login that is not
 * Burrow's is never logged out.
 */
export async function leaveRelay(agentId: string, io: CodexLoginIo, opts: CodexLoginOptions, files: LeaveFiles = liveLeaveFiles): Promise<LeaveRefusal | null> {
  const home = opts.codexHome;
  const { config, link } = configState(home);
  const login = await ownLogin(io, opts, config);
  const refuse = (reason: LeaveRefusal): LeaveRefusal => {
    io.log(`agent ${agentId}: codex still has settings from Burrow credits that could not be removed (${reason}); not started`);
    return reason;
  };
  if (login === "unknown") io.log(`agent ${agentId}: codex login not recognised as Burrow's; left alone`);
  if (login !== "relay" && config.base !== "ours") {
    try {
      files.removeMarker(home);
    } catch {
      // Only a leftover note; it decides nothing without Burrow's base URL.
    }
    return null;
  }

  // Everything that can refuse is asked before anything is changed.
  if (config.base === "unreadable") return refuse("config_unreadable");
  if (config.base === "ours") {
    if (link) return refuse("config_is_a_link");
    if ("refused" in config) return refuse(config.refused);
  }
  if (login === "relay") {
    await io.exitCode([opts.codexBin, "logout"], opts.env);
    if ((await ownLogin(io, opts, config)) === "relay") return refuse("logout_failed");
    io.log(`agent ${agentId}: logged codex out of Burrow credits`);
  }
  try {
    files.moveThreads(home, io.now());
  } catch {
    io.log(`agent ${agentId}: codex's conversations could not be set aside; they may ask for the credits model`);
  }
  try {
    if (config.base === "ours") {
      files.writeConfig(home, config.text);
      io.log(`agent ${agentId}: removed Burrow credits' settings from codex's config; conversations start new threads`);
    }
    files.removeMarker(home);
  } catch {
    return refuse("config_not_written");
  }
  return null;
}
