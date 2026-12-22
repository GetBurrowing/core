/**
 * Pure parts of the agent host: names, units, command parsing, the observed
 * state table, the argv secret check, and the Phoenix client. No root, no
 * systemd. The isolation half is test/isolation.test.ts.
 */
import { describe, expect, test } from "bun:test";
import { SecretInArgv, SecretRegistry, assertNoSecretsInArgv } from "../src/exec.ts";
import {
  AGENTS_GROUP,
  ENV_DIR,
  RUN_DIR,
  UNIT_TEMPLATE,
  connectionKey,
  dropInDir,
  isAgentEnvName,
  shortId,
  unitName,
  userName,
  envFile,
  runDir,
  statusFile,
} from "../src/ids.ts";
import { loginScreenStatus, observe, parseShow, parseStart, renderEnvFile } from "../src/agents.ts";
import { PACKAGED_RUNNER, dropIn, templateUnit } from "../src/units.ts";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { PhoenixChannel, agentHostUrl, backoffMs, type SocketLike } from "../src/phoenix.ts";
import { writeRelayConfig } from "../src/codex_login.ts";
import { CODEX_BRIDGE, alive, runAgent, type ClaudeRunnerIo } from "../src/runner.ts";
import { KNOWN_MODELS, KNOWN_MODELS_VERSION, MANAGED_SETTINGS, loggable, modelArgs, readSettingsFiles, type SettingsFile } from "../src/claude_model.ts";
import { READ_SCRIPT, detectDrift, isFileKey, parseFiles, redactForRead, sha256Hex, writeAgentFiles } from "../src/files.ts";
import type { Runner } from "../src/exec.ts";
import { LOGIN_MARKERS, captureArgv, redactPane, scrubLine } from "../src/pane.ts";
import { CHECK_AUTH_WAIT_MS, Host, subscriptionClaude, withAuth, type AuthDeps, type WatchDeps } from "../src/host.ts";
import { BUILD_TREE_PATH, readBuildTree } from "../src/build.ts";
import { carriesReplyRule, FALLBACK, HEADER, loadBurrowConventions, renderUserMemory, userMemoryPath, writeUserMemory } from "../src/conventions.ts";
import { ensureAgentUser } from "../src/users.ts";
import { homeDir } from "../src/ids.ts";
import { PANE_AUTH_ERRORS, checkApiKey, paneAuthFailure, paneSignInEvidence, parseEnvFile, type Fetch } from "../src/auth.ts";
import { BLOCKER, ClaudeLogin, asAgent, asAgentOffline } from "../src/claude_login.ts";
import { MACHINES, NONET_FAILED, filterFor } from "../src/nonet.ts";
import { writeConventions } from "../src/agents.ts";
import { chmodSync, mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";

const A = "01a10322-e24f-7001-8356-98259d347cbe";
// Created within the same millisecond-clock prefix as A: the head is shared.
const B = "01a10322-e24f-7001-9000-0123456789ab";

describe("names", () => {
  test("the user name comes from the random TAIL of a UUIDv7, not its clock head", () => {
    expect(userName(A)).toBe("agent-98259d347cbe");
    expect(userName(B)).toBe("agent-0123456789ab");
    expect(userName(A)).not.toBe(userName(B));
    expect(userName(A).length).toBeLessThanOrEqual(32);
  });

  test("refuses a non-id", () => {
    expect(() => shortId("../etc")).toThrow();
  });

  test("paths are per agent", () => {
    expect(envFile(A)).toBe(`/etc/burrow-agents/${A}.env`);
    expect(runDir(A)).toBe(`/run/burrow-agents/${A}`);
    expect(statusFile(A)).toBe("/home/agent-98259d347cbe/.local/state/burrow/sessions/suite-agent.status.json");
  });

  test("the connection key is suite-cli's agentKey for the same folder", () => {
    // Vector computed by suite-cli 0.7.2's src/agent_connections.ts agentKey()
    // for this path (which does not exist, so its canonical form is itself).
    expect(connectionKey("/home/agent-98259d347cbe/work")).toBe(BURROW_CLI_KEY_VECTOR);
  });

  test("reserved env names are refused", () => {
    expect(isAgentEnvName("ANTHROPIC_API_KEY")).toBe(true);
    for (const n of ["HOME", "PATH", "LD_PRELOAD", "TMUX_TMPDIR", "lower", "A-B"]) expect(isAgentEnvName(n)).toBe(false);
  });

  test("the unit's host-set names are reserved", () => {
    // systemd lets EnvironmentFile= override Environment=, so an owner env
    // entry BURROW_AGENT_ID would beat the unit's id.
    for (const n of ["BURROW_AGENT_ID", "BURROW_AGENT_SESSION", "BURROW_UNATTENDED"]) {
      expect(isAgentEnvName(n)).toBe(false);
    }
  });

  test("every reserved name is refused, and a near neighbour of each is not (A1's RESERVED_ENV, kept across the rename)", () => {
    const reserved = [
      "HOME",
      "USER",
      "PATH",
      "SHELL",
      "TMUX",
      "TMUX_TMPDIR",
      "BURROW_AGENT_ID",
      "BURROW_AGENT_SESSION",
      "BURROW_UNATTENDED",
      "LD_PRELOAD",
      "LD_LIBRARY_PATH",
    ];
    for (const n of reserved) expect([n, isAgentEnvName(n)]).toEqual([n, false]);
    // Positive control: the same names with a suffix are well-formed and allowed.
    for (const n of reserved) expect([`${n}_X`, isAgentEnvName(`${n}_X`)]).toEqual([`${n}_X`, true]);
  });

  test("units and paths carry the burrow names", () => {
    expect(unitName(A)).toBe(`burrow-agent@${A}.service`);
    expect(dropInDir(A)).toBe(`/etc/systemd/system/burrow-agent@${A}.service.d`);
    expect([AGENTS_GROUP, ENV_DIR, RUN_DIR, UNIT_TEMPLATE]).toEqual([
      "burrow-agents",
      "/etc/burrow-agents",
      "/run/burrow-agents",
      "burrow-agent@.service",
    ]);
    expect(PACKAGED_RUNNER).toEqual(["/usr/local/bin/bun", "run", "/opt/burrow/agent-host/src/runner.ts"]);
  });
});

// From suite-cli 0.7.2 agentKey("/home/agent-98259d347cbe/work"), run on test-host 2026-10-09.
const BURROW_CLI_KEY_VECTOR = "work-4e19478c8cac30c4";

describe("units", () => {
  test("the template runs as the drop-in's user, restarts on failure, reads the per-agent env file", () => {
    const unit = templateUnit(["/usr/local/bin/bun", "run", "/opt/burrow/agent-host/src/runner.ts"]);
    expect(unit).toContain("EnvironmentFile=/etc/burrow-agents/%i.env");
    expect(unit).toContain("Restart=on-failure");
    expect(unit).toContain("ExecStart=/usr/local/bin/bun run /opt/burrow/agent-host/src/runner.ts");
    expect(unit).not.toContain("User=");
  });

  test("the packaged template (image and full_machine user-data) is exactly what the host writes", () => {
    // Stage 3 ships packaging/burrow-agent@.service in both profiles; the host
    // rewrites the template on every start, so a drift would flap the unit.
    const packaged = readFileSync(resolve(import.meta.dir, "..", "packaging", "burrow-agent@.service"), "utf8");
    expect(packaged).toBe(templateUnit(PACKAGED_RUNNER));
  });

  test("every agent launch is marked unattended, so suite-cli seeds Claude's onboarding", () => {
    expect(templateUnit(PACKAGED_RUNNER)).toContain("Environment=BURROW_UNATTENDED=1\n");
  });

  test("the unit writes every host-set name once, in its BURROW_ spelling only", () => {
    const unit = templateUnit(PACKAGED_RUNNER);
    expect(unit).toContain(
      "Environment=BURROW_AGENT_ID=%i\nEnvironment=BURROW_AGENT_SESSION=suite-agent\nEnvironment=BURROW_UNATTENDED=1\n",
    );
    expect(unit).not.toMatch(/SUITE_/);
  });

  test("agents never auto-update the pinned CLIs and trust the system CA bundle", () => {
    const unit = templateUnit(PACKAGED_RUNNER);
    expect(unit).toContain("Environment=DISABLE_AUTOUPDATER=1");
    expect(unit).toContain("Environment=NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt");
  });

  test("the drop-in names the agent's own user and its private tmux dir", () => {
    const d = dropIn(A);
    expect(d).toContain("User=agent-98259d347cbe");
    expect(d).toContain("Group=burrow-agents");
    expect(d).toContain("WorkingDirectory=/home/agent-98259d347cbe/work");
    expect(d).toContain(`Environment=TMUX_TMPDIR=/run/burrow-agents/${A}`);
  });
});

describe("agent.start payloads", () => {
  const good = {
    agent_id: A,
    runtime_id: "ada-native-1a2b3c4d",
    runtime_token: "t".repeat(43),
    harness: "claude_code",
    core_url: "http://core-platform:4000",
    env: { ANTHROPIC_API_KEY: "sk-test" },
  };

  test("a valid one parses", () => {
    expect(parseStart(good)).toMatchObject({ agent_id: A, env: { ANTHROPIC_API_KEY: "sk-test" } });
  });

  test("bad ids, URLs and env are refused", () => {
    expect(parseStart({ ...good, agent_id: "../../etc" })).toBeString();
    expect(parseStart({ ...good, runtime_id: "a b" })).toBeString();
    expect(parseStart({ ...good, core_url: "file:///etc/passwd" })).toBeString();
    expect(parseStart({ ...good, env: { PATH: "/tmp" } })).toBeString();
    for (const n of ["BURROW_AGENT_ID", "BURROW_AGENT_SESSION", "BURROW_UNATTENDED"]) {
      expect(parseStart({ ...good, env: { [n]: "attacker" } })).toBe(`env name ${n} is not allowed`);
    }
    expect(parseStart({ ...good, env: { BURROW_AGENT_ID: "attacker-id" } })).toBe("env name BURROW_AGENT_ID is not allowed");
    expect(parseStart({ ...good, env: { X: "a\nB=c" } })).toBeString();
    expect(parseStart({ ...good, runtime_token: "" })).toBeString();
  });

  test("the env file carries only this agent's values, quoted", () => {
    expect(renderEnvFile(A, { ANTHROPIC_API_KEY: "sk-'x" })).toBe(
      `# Managed by Suite's agent host. This agent's values only.\nBURROW_AGENT_ID=${A}\nANTHROPIC_API_KEY='sk-\\'x'\n`,
    );
  });
});

describe("observed state", () => {
  const show = (active: string, sub = "") => parseShow(`ActiveState=${active}\nSubState=${sub}\n`);
  test("table", () => {
    expect(observe(A, show("failed"), null).state).toBe("crashed");
    expect(observe(A, show("inactive"), null).state).toBe("stopped");
    expect(observe(A, show("activating", "auto-restart"), null).state).toBe("starting");
    expect(observe(A, show("active"), { state: "ready" }).state).toBe("running");
    expect(observe(A, show("active"), { state: "dialog" }).state).toBe("starting");
    expect(observe(A, show("active"), null).state).toBe("starting");
  });

  // Stage 7: the behavioural gate's agent sat at "Starting" for ten minutes
  // on a screen nobody would answer. suite-cli's launch record turns that
  // into `stuck` once its launch window closes; here it reads as crashed.
  test("stuck reads as crashed, with what is on screen", () => {
    const o = observe(A, show("active"), { state: "stuck", reason: "an unrecognised screen: Welcome" });
    expect(o).toMatchObject({ state: "crashed", detail: "stuck: an unrecognised screen: Welcome" });
    expect(observe(A, show("active"), { state: "stuck" }).detail).toBe("stuck: Claude's input box did not appear");
  });

  test("POSITIVE CONTROL: the same screen before the launch window closes is still starting", () => {
    expect(observe(A, show("active"), { state: "unknown_dialog", title: "Welcome" }).state).toBe("starting");
    expect(observe(A, show("active"), { state: "starting" }).state).toBe("starting");
  });

  test("a failed turn (auth_error) is needs_login, and its pane is not withheld as a login screen", () => {
    const status = { state: "needs_login", login: { step: "auth_error" } };
    expect(observe(A, show("active"), status)).toMatchObject({ state: "needs_login", detail: "auth_error" });
    expect(loginScreenStatus(status)).toBe(false);
    expect(loginScreenStatus({ state: "needs_login", login: { step: "login_url" } })).toBe(true);
    expect(loginScreenStatus({ state: "ready" })).toBe(false);
  });

  // Core task 01a17b10: Burrow never relays a login. observeAgent returns
  // observe() of the status file, so this is what core would receive.
  test("needs_login carries the step only: a url suite-cli reported is never copied", () => {
    const url = "https://claude.com/cai/oauth/authorize?x=1";
    const status = { state: "needs_login", login: { step: "login_url", url } } as Parameters<typeof observe>[2];
    const o = observe(A, show("active"), status);
    expect(o).toMatchObject({ state: "needs_login", detail: "login_url", login: { step: "login_url" } });
    expect(Object.keys(o.login ?? {})).toEqual(["step"]);
    expect("url" in (o.login ?? {})).toBe(false);
    expect(JSON.stringify(o)).not.toContain(url);
    expect(JSON.stringify(o)).not.toContain("oauth");
  });
});

describe("no secret in argv (mirrors suite-cli's assertNoSecretsInArgv)", () => {
  test("an argv carrying a held secret is refused (positive control)", () => {
    const s = new SecretRegistry();
    s.add("tok-SECRET-01a10322");
    expect(() => assertNoSecretsInArgv(["runuser", "x", "--token=tok-SECRET-01a10322"], s)).toThrow(SecretInArgv);
  });
  test("an argv without one passes", () => {
    const s = new SecretRegistry();
    s.add("tok-SECRET-01a10322");
    expect(() => assertNoSecretsInArgv(["systemctl", "restart", `burrow-agent@${A}.service`], s)).not.toThrow();
  });
});

describe("phoenix", () => {
  test("url and backoff", () => {
    expect(agentHostUrl("http://core-platform:4000")).toBe("ws://core-platform:4000/agent-host/websocket?vsn=2.0.0");
    expect(agentHostUrl("https://suite.example.invalid/")).toBe("wss://suite.example.invalid/agent-host/websocket?vsn=2.0.0");
    expect([0, 1, 2, 10].map(backoffMs)).toEqual([1000, 2000, 4000, 30000]);
  });

  test("joins with the header, never the URL, and routes pushes and replies", async () => {
    const sent: unknown[] = [];
    let opened: { url: string; headers: Record<string, string> } | null = null;
    const ws: SocketLike = {
      readyState: 1,
      send: (d) => void sent.push(JSON.parse(d)),
      close: () => {},
      onopen: null,
      onclose: null,
      onerror: null,
      onmessage: null,
    };
    let joined = 0;
    const got: unknown[] = [];
    const ch = new PhoenixChannel({
      url: "ws://core/agent-host/websocket?vsn=2.0.0",
      headers: { "x-agent-host-token": "tok" },
      topic: "agent_host:control",
      joinPayload: () => ({ profile: "contained" }),
      socket: (url, headers) => {
        opened = { url, headers };
        return ws;
      },
      log: () => {},
      onJoined: () => void joined++,
      setTimer: () => null,
      clearTimer: () => {},
    });
    ch.on("agent.stop", (p) => void got.push(p));
    ch.connect();
    expect(opened!.url).not.toContain("tok");
    expect(opened!.headers).toEqual({ "x-agent-host-token": "tok" });
    ws.onopen!(null);
    expect(sent[0]).toEqual(["1", "1", "agent_host:control", "phx_join", { profile: "contained" }]);
    ws.onmessage!({ data: JSON.stringify(["1", "1", "agent_host:control", "phx_reply", { status: "ok", response: {} }]) });
    expect(joined).toBe(1);
    const p = ch.push("agent.state", { a: 1 });
    ws.onmessage!({ data: JSON.stringify(["1", "2", "agent_host:control", "phx_reply", { status: "ok", response: {} }]) });
    expect(await p).toBe("ok");
    ws.onmessage!({ data: JSON.stringify([null, null, "agent_host:control", "agent.stop", { agent_id: A }]) });
    expect(got).toEqual([{ agent_id: A }]);
  });
});

describe("the runner", () => {
  const io = (results: Record<string, number[]>, stop = { v: false }): ClaudeRunnerIo & { calls: string[][]; logs: string[] } => {
    const calls: string[][] = [];
    const logs: string[] = [];
    return {
      calls,
      logs,
      async spawn(argv) {
        calls.push(argv);
        const k = argv.slice(0, 2).join(" ");
        const q = results[k] ?? [0];
        return { exitCode: q.length > 1 ? q.shift()! : q[0]!, stdout: "" };
      },
      sleep: async () => {},
      log: (l) => logs.push(l),
      stopping: () => stop.v,
      modelInputs: () => ({ env: {}, files: [] }),
    };
  };

  test("launches burrow claude, then exits 1 when pane-status says the session is gone", async () => {
    const r = io({ "burrow pane-status": [0, 0, 1] });
    expect(await runAgent(r)).toBe(1);
    expect(r.calls[0]).toEqual(["burrow", "claude", "--session", "suite-agent", "--remote-terminal", "--model", "default"]);
    expect(r.calls.filter((c) => c[1] === "pane-status")).toHaveLength(3);
    // Nothing the runner runs types into a pane.
    expect(r.calls.some((c) => c.includes("send-keys"))).toBe(false);
  });

  test("an older burrow-cli without pane-status falls back to tmux has-session", async () => {
    const r = io({ "burrow pane-status": [2], "tmux has-session": [1] });
    expect(await alive(r, "suite-agent")).toBe(false);
  });

  test("a stop exits 0", async () => {
    const stop = { v: true };
    expect(await runAgent(io({}, stop))).toBe(0);
  });

  test("a saved model is read at every start: the launch carries it, and the log names the file and the model", async () => {
    const r = io({ "burrow pane-status": [1] });
    let text = '{"model":"claude-opus-5-5"}';
    r.modelInputs = () => ({ env: {}, files: [{ name: "~/.claude/settings.json", text }] });
    expect(await runAgent(r)).toBe(1);
    expect(r.calls[0]).toEqual(["burrow", "claude", "--session", "suite-agent", "--remote-terminal", "--model", "claude-opus-5-5"]);
    expect(r.logs[0]).toBe("model: set in ~/.claude/settings.json and passed at launch, left alone (claude-opus-5-5)");
    // `/model default` removed the key; the next start follows the default.
    text = "{}";
    r.calls.length = 0;
    expect(await runAgent(r)).toBe(1);
    expect(r.calls[0]!.slice(-2)).toEqual(["--model", "default"]);
  });
});

describe("which model a Claude agent starts on (claude_model.ts, task 01a29a85)", () => {
  const USER = "~/.claude/settings.json";
  const PROJECT = "<work dir>/.claude/settings.json";
  const LOCAL = "<work dir>/.claude/settings.local.json";
  const FOLLOW = ["--model", "default"];
  /** The four files in precedence order; one not named does not exist. */
  const files = (texts: Record<string, string>): SettingsFile[] =>
    [MANAGED_SETTINGS, LOCAL, PROJECT, USER].map((name) => ({ name, text: texts[name] ?? null }));

  /** A settings file whose env block sets ANTHROPIC_MODEL, beside a value that must never be logged. */
  const ENV = (value: unknown, more: object = {}) => JSON.stringify({ env: { OTHER_KEY: "SECRET", ANTHROPIC_MODEL: value }, ...more });
  const idLog = (file: string, value: string) => `model: set in ${file} and passed at launch, left alone (${value})`;
  const notPassed = (file: string, value: string) => `model: set in ${file}, not one this host passes, left alone (${value})`;
  const envLog = (file: string, value: string) => `model: set in the env block of ${file}, left alone (${value})`;

  const TABLE: [name: string, env: Record<string, string>, texts: Record<string, string>, args: string[], log: string][] = [
    ["no files: follows the default", {}, {}, FOLLOW, "model: following the default"],
    ["seeded {} files: follows the default", {}, { [PROJECT]: "{}", [USER]: "{}" }, FOLLOW, "model: following the default"],
    ["other settings only: follows the default", {}, { [USER]: '{"theme":"dark"}' }, FOLLOW, "model: following the default"],
    ["ANTHROPIC_MODEL empty: follows the default", { ANTHROPIC_MODEL: "" }, {}, FOLLOW, "model: following the default"],
    ["saved claude-opus-5-5 is passed", {}, { [USER]: '{"model":"claude-opus-5-5"}' }, ["--model", "claude-opus-5-5"], idLog(USER, "claude-opus-5-5")],
    ["saved claude-sonnet-5-5 is passed", {}, { [USER]: '{"model":"claude-sonnet-5-5"}' }, ["--model", "claude-sonnet-5-5"], idLog(USER, "claude-sonnet-5-5")],
    ["saved opus is passed as itself", {}, { [USER]: '{"model":"opus"}' }, ["--model", "opus"], `model: alias set in ${USER}, passed at launch (opus)`],
    ["saved sonnet[1m] is passed as itself", {}, { [USER]: '{"model":"sonnet[1m]"}' }, ["--model", "sonnet[1m]"], `model: alias set in ${USER}, passed at launch (sonnet[1m])`],
    ["saved 'default' follows the default", {}, { [USER]: '{"model":"default"}' }, FOLLOW, "model: following the default"],
    ["a project-level model is passed", {}, { [PROJECT]: '{"model":"claude-opus-5-5"}', [USER]: "{}" }, ["--model", "claude-opus-5-5"], idLog(PROJECT, "claude-opus-5-5")],
    ["the project's model wins over the user's", {}, { [PROJECT]: '{"model":"claude-sonnet-5-5"}', [USER]: '{"model":"opus"}' }, ["--model", "claude-sonnet-5-5"], idLog(PROJECT, "claude-sonnet-5-5")],
    ["settings.local.json wins over the project's", {}, { [LOCAL]: '{"model":"opus"}', [PROJECT]: '{"model":"claude-sonnet-5-5"}' }, ["--model", "opus"], `model: alias set in ${LOCAL}, passed at launch (opus)`],
    ["managed settings win over all", {}, { [MANAGED_SETTINGS]: '{"model":"claude-opus-5-5"}', [LOCAL]: '{"model":"opus"}' }, ["--model", "claude-opus-5-5"], idLog(MANAGED_SETTINGS, "claude-opus-5-5")],
    ["broken JSON is treated as a choice", {}, { [USER]: '{"model":' }, [], `model: ${USER} cannot be parsed, left alone`],
    ["broken JSON above a saved alias", {}, { [PROJECT]: "{", [USER]: '{"model":"opus"}' }, [], `model: ${PROJECT} cannot be parsed, left alone`],
    ["JSON that is not an object", {}, { [USER]: "[]" }, [], `model: ${USER} cannot be parsed, left alone`],
    ["a model that is not a string", {}, { [USER]: '{"model":{"id":"opus"}}' }, [], notPassed(USER, "unrecognised value")],
    // Rule b, as measured on 2.1.354: the env block beats a saved model in any file, and --model beats the env block.
    ["env block in the user's file is left alone", {}, { [USER]: ENV("claude-sonnet-5-5") }, [], envLog(USER, "claude-sonnet-5-5")],
    ["env block in the project's file is left alone", {}, { [PROJECT]: ENV("claude-opus-5-5"), [USER]: "{}" }, [], envLog(PROJECT, "claude-opus-5-5")],
    ["env block in settings.local.json is left alone", {}, { [LOCAL]: ENV("claude-opus-5-5") }, [], envLog(LOCAL, "claude-opus-5-5")],
    ["env block in managed settings is left alone", {}, { [MANAGED_SETTINGS]: ENV("claude-opus-5-5") }, [], envLog(MANAGED_SETTINGS, "claude-opus-5-5")],
    ["env block holding an alias is left alone", {}, { [USER]: ENV("opus") }, [], envLog(USER, "opus")],
    ["env block beats an alias saved in the same file", {}, { [USER]: ENV("claude-sonnet-5-5", { model: "opus" }) }, [], envLog(USER, "claude-sonnet-5-5")],
    ["env block beats a model id saved in the same file", {}, { [USER]: ENV("claude-sonnet-5-5", { model: "claude-opus-5-5" }) }, [], envLog(USER, "claude-sonnet-5-5")],
    ["env block beats an alias saved in a higher file", {}, { [PROJECT]: '{"model":"opus"}', [USER]: ENV("claude-sonnet-5-5") }, [], envLog(USER, "claude-sonnet-5-5")],
    ["env block beats a saved 'default' in a higher file", {}, { [LOCAL]: '{"model":"default"}', [USER]: ENV("claude-sonnet-5-5") }, [], envLog(USER, "claude-sonnet-5-5")],
    ["env block beats an alias saved in a lower file", {}, { [PROJECT]: ENV("claude-sonnet-5-5"), [USER]: '{"model":"opus"}' }, [], envLog(PROJECT, "claude-sonnet-5-5")],
    ["two env blocks: the higher file's is named", {}, { [PROJECT]: ENV("claude-haiku-4-5"), [USER]: ENV("claude-sonnet-5-5") }, [], envLog(PROJECT, "claude-haiku-4-5")],
    ["an empty env block value is no choice: follows the default", {}, { [USER]: ENV("") }, FOLLOW, "model: following the default"],
    ["an empty env block value beside an alias: the alias", {}, { [USER]: ENV("", { model: "opus" }) }, ["--model", "opus"], `model: alias set in ${USER}, passed at launch (opus)`],
    ["an env block without the key is no choice", {}, { [USER]: '{"env":{"OTHER":"x"}}' }, FOLLOW, "model: following the default"],
    ["an env block value that is not a string is a choice", {}, { [USER]: ENV(7, { model: "opus" }) }, [], envLog(USER, "unrecognised value")],
    ["a null env block value is a choice", {}, { [USER]: ENV(null) }, [], envLog(USER, "unrecognised value")],
    ["an env that is a string is a choice", {}, { [USER]: '{"env":"x","model":"opus"}' }, [], envLog(USER, "unrecognised value")],
    ["an env that is a list is a choice", {}, { [USER]: '{"env":[]}' }, [], envLog(USER, "unrecognised value")],
    ["an env that is null is a choice", {}, { [USER]: '{"env":null}' }, [], envLog(USER, "unrecognised value")],
    ["broken JSON below a saved alias could hide an env choice", {}, { [PROJECT]: '{"model":"opus"}', [USER]: "{" }, [], `model: ${USER} cannot be parsed, left alone`],
    ["broken JSON beside a saved model id could hide an env choice", {}, { [PROJECT]: "{", [USER]: '{"model":"claude-opus-5-5"}' }, [], `model: ${PROJECT} cannot be parsed, left alone`],
    ["a [1m] model id is passed with its suffix", {}, { [USER]: '{"model":"claude-opus-5-5[1m]"}' }, ["--model", "claude-opus-5-5[1m]"], idLog(USER, "claude-opus-5-5[1m]")],
    ["a model id this Claude Code does not know is not passed", {}, { [USER]: '{"model":"claude-opus-9-9"}' }, [], notPassed(USER, "claude-opus-9-9")],
    ["a retired model id is not passed", {}, { [USER]: '{"model":"claude-3-opus-20240229"}' }, [], notPassed(USER, "claude-3-opus-20240229")],
    ["a saved value that starts another argument is not passed", {}, { [USER]: '{"model":"--dangerously-skip-permissions"}' }, [], notPassed(USER, "unrecognised value")],
    ["a saved value with an argument after a known id is not passed", {}, { [USER]: '{"model":"claude-opus-5-5 --resume"}' }, [], notPassed(USER, "unrecognised value")],
    ["an unknown id in the deciding file hides a lower alias", {}, { [PROJECT]: '{"model":"custom-SECRET"}', [USER]: '{"model":"opus"}' }, [], notPassed(PROJECT, "unrecognised value")],
    ["ANTHROPIC_MODEL set: no argument, whatever is saved", { ANTHROPIC_MODEL: "claude-opus-5-5" }, { [USER]: '{"model":"opus"}' }, [], "model: set by ANTHROPIC_MODEL, left alone"],
    ["ANTHROPIC_MODEL set and nothing saved: no argument", { ANTHROPIC_MODEL: "claude-opus-5-5" }, {}, [], "model: set by ANTHROPIC_MODEL, left alone"],
  ];
  for (const [name, env, texts, args, log] of TABLE) {
    test(`modelArgs: ${name}`, () => {
      expect(modelArgs({ env, files: files(texts) })).toEqual({ args, log });
    });
  }

  test("KNOWN_MODELS was read from the pinned Claude Code, and every one is passed as itself and loggable", () => {
    const env = readFileSync(resolve(import.meta.dir, "..", "versions.env"), "utf8");
    // A bump fails here until the list is read again from the new CLI (README, "Which model a Claude agent runs on").
    expect(/^CLAUDE_CODE_VERSION=(\S+)$/m.exec(env)?.[1]).toBe(KNOWN_MODELS_VERSION);
    for (const id of KNOWN_MODELS) {
      expect(loggable(id)).toBe(id);
      expect(modelArgs({ env: {}, files: files({ [USER]: JSON.stringify({ model: id }) }) }).args).toEqual(["--model", id]);
    }
  });

  test("the operator's search for agents kept on Opus 5.5 finds every way of choosing it", () => {
    const search = /left alone \(claude-opus-5-5/;
    for (const text of ['{"model":"claude-opus-5-5"}', '{"model":"claude-opus-5-5[1m]"}', ENV("claude-opus-5-5")]) {
      expect(modelArgs({ env: {}, files: files({ [USER]: text }) }).log).toMatch(search);
    }
    expect(modelArgs({ env: {}, files: files({ [USER]: '{"model":"opus"}' }) }).log).not.toMatch(search);
  });

  test("a file that is there but cannot be read is treated as a choice", () => {
    expect(modelArgs({ env: {}, files: [{ name: USER, text: null, unreadable: true }] })).toEqual({ args: [], log: `model: ${USER} cannot be read, left alone` });
  });

  test("only a plain model name is ever logged; any other value, and the rest of the file, is not", () => {
    for (const ok of ["claude-opus-5-5", "claude-opus-5-5[1m]", "claude-haiku-4-5-20251001", "claude-3-5-sonnet-20241022", "opusplan"]) expect(loggable(ok)).toBe(ok);
    for (const bad of ["sk-ant-api03-SECRET", "claude-opus-5-5\nSECRET", "claude-SECRET", "claude-opus-5-5-SECRET", "arn:aws:bedrock:SECRET", "", "OPUS", 7, null]) {
      expect(loggable(bad)).toBe("unrecognised value");
      const { args, log } = modelArgs({ env: {}, files: files({ [USER]: JSON.stringify({ model: bad, env: { TOKEN: "SECRET" } }) }) });
      expect(args).toEqual([]);
      expect(log).toBe(notPassed(USER, "unrecognised value"));
    }
    for (const bad of ["sk-ant-api03-SECRET", "claude-opus-5-5-SECRET", { a: "SECRET" }]) {
      expect(modelArgs({ env: {}, files: files({ [USER]: ENV(bad) }) }).log).toBe(envLog(USER, "unrecognised value"));
    }
    expect(modelArgs({ env: {}, files: files({ [USER]: '{"env":"SECRET"}' }) }).log).toBe(envLog(USER, "unrecognised value"));
    expect(modelArgs({ env: { ANTHROPIC_MODEL: "SECRET" }, files: [] }).log).not.toContain("SECRET");
    expect(modelArgs({ env: {}, files: files({ [USER]: '{"SECRET' }) }).log).not.toContain("SECRET");
  });

  test("readSettingsFiles reads the four files in Claude Code's precedence order; missing is not unreadable", () => {
    const seen: string[] = [];
    const got = readSettingsFiles("/home/a", "/home/a/work", (p) => {
      seen.push(p);
      if (p === "/home/a/.claude/settings.json") return "{}";
      throw Object.assign(new Error("x"), { code: p.endsWith("settings.local.json") ? "EACCES" : "ENOENT" });
    });
    expect(seen).toEqual([
      "/etc/claude-code/managed-settings.json",
      "/home/a/work/.claude/settings.local.json",
      "/home/a/work/.claude/settings.json",
      "/home/a/.claude/settings.json",
    ]);
    expect(got).toEqual([
      { name: MANAGED_SETTINGS, text: null },
      { name: LOCAL, text: null, unreadable: true },
      { name: PROJECT, text: null },
      { name: USER, text: "{}" },
    ]);
  });
});

// Stage 5: the agent's own files. The real writes (as the agent's uid, on a
// real filesystem with planted symlinks) are in test/isolation.test.ts.
describe("agent file keys (same rule as core's NativeAgents.valid_file_key?/1)", () => {
  test("accepts relative keys up to three deep", () => {
    for (const k of ["CLAUDE.md", "AGENTS.md", ".claude/settings.json", "a/b/c.md", ".mcp.json", ".claude/skills/x/SKILL.md"]) {
      expect(isFileKey(k)).toBe(true);
    }
  });

  test("refuses traversal, absolute, home-relative, too deep and odd characters", () => {
    for (const k of [
      "../x", "a/../../x", "a/..", "./x", "/etc/x", "~/x", "~agent/x", "a/b/c/d/e", "", "a//b", "a/",
      "a\nb", "a b", "-rf", "a/\0", "..", ".", "...", "x\\y", 42, null,
    ]) {
      expect(isFileKey(k)).toBe(false);
    }
  });

  test("parseStart carries files; absent is null, a malformed list is refused", () => {
    const good = {
      agent_id: A, runtime_id: "ada-native-1234abcd", runtime_token: "t".repeat(32), harness: "claude_code",
      core_url: "http://core:4000", env: {},
    };
    expect(parseStart(good)).toMatchObject({ files: null });
    const files = [{ key: "CLAUDE.md", content: "# Ada\n", version: 2 }];
    expect(parseStart({ ...good, files })).toMatchObject({ files });
    expect(parseStart({ ...good, files: "CLAUDE.md" })).toBeString();
    expect(parseStart({ ...good, files: [{ key: "CLAUDE.md", content: 1, version: 1 }] })).toBeString();
    expect(parseFiles([{ key: "x", content: "", version: 1.5 }])).toBeString();
  });

  test("the writer never runs a command for an invalid key, and runs as the agent for a valid one", async () => {
    const calls: string[][] = [];
    const stdins: (string | undefined)[] = [];
    const runner: Runner = {
      run: async (argv, opts) => {
        calls.push(argv);
        stdins.push(opts?.stdin);
        return { exitCode: 0, stdout: "", stderr: "" };
      },
    };
    const user = { name: "agent-98259d347cbe", uid: 1001, gid: 1001, home: "/home/agent-98259d347cbe", work: "/home/agent-98259d347cbe/work", runDir: "/run/x" };
    const res = await writeAgentFiles(runner, user, [
      { key: "../escape", content: "x", version: 1 },
      { key: ".claude/settings.json", content: "{}", version: 3 },
    ]);
    expect(res.rejected.map((r) => r.key)).toEqual(["../escape"]);
    expect(res.applied).toEqual({ ".claude/settings.json": 3 });
    expect(calls).toHaveLength(1);
    expect(calls[0]!.slice(0, 4)).toEqual(["runuser", "-u", "agent-98259d347cbe", "--"]);
    expect(calls[0]!.slice(-4)).toEqual([user.work, ".claude", "settings.json", "0644"]);
    // Content travels on stdin, never in argv.
    expect(stdins[0]).toBe("{}");
  });

  test("observe reports files_applied as given", () => {
    const show = (active: string) => parseShow(`ActiveState=${active}\nSubState=running`);
    expect(observe(A, show("active"), { state: "ready" }, { "CLAUDE.md": 4 }).files_applied).toEqual({ "CLAUDE.md": 4 });
    expect(observe(A, show("active"), { state: "ready" }).files_applied).toBeNull();
  });
});

/*
 * Stage 6: "Recent output" is READ ONLY, and a login screen never leaves the
 * machine. The login screens below are the first lines suite-cli's fixtures
 * (claude-code-2.1.295-login) show; the URL's values are placeholders.
 */

describe("recent output (pane.ts)", () => {
  const loginUrl = [
    " Browser didn't open? Use the url below to sign in (c to copy)",
    "",
    "https://claude.com/cai/oauth/authorize?code=true&client_id=x&response_type=code&redir",
    "ect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&state=FFFF",
    "",
    " Paste code here if prompted >",
  ].join("\n");
  const loginMethod = " Select login method:\n\n ❯ 1. Claude account with subscription · Pro, Max, Team, or Enterprise";
  const apiKey = "  Detected a custom API key in your environment\n\n  ANTHROPIC_API_KEY: sk-ant-...AAAAAAAAAAAAAAAAAAAA";

  for (const [name, text] of [["login-url", loginUrl], ["login-method", loginMethod], ["api-key-confirm", apiKey]] as const) {
    test(`a ${name} screen is withheld whole`, () => {
      expect(redactPane(text, false)).toEqual({ lines: [], hidden: "login" });
    });
  }

  // Claude Code 2.1.354, captured by burrow-cli (its test/fixtures/claude-code-2.1.354-login/), URL query redacted.
  for (const name of ["login-method.120", "login-method-session.120", "login-url.120", "login-url-session.120"]) {
    test(`2.1.354's ${name} screen is withheld whole`, () => {
      const pane = readFileSync(resolve(import.meta.dir, `fixtures/pane-login/2.1.354-${name}.txt`), "utf8");
      expect(redactPane(pane, false)).toEqual({ lines: [], hidden: "login" });
    });
  }

  test("the status file alone is enough to withhold the pane", () => {
    expect(redactPane("ordinary output", true)).toEqual({ lines: [], hidden: "login" });
  });

  test("ordinary output passes (positive control), scrubbed", () => {
    const out = redactPane("hello\nkey sk-ant-api03-abcDEF_123 here\nANTHROPIC_API_KEY=whatever\nAuthorization: Bearer abc.def\n", false);
    expect(out.hidden).toBeNull();
    expect(out.lines).toEqual([
      "hello",
      "key sk-ant-[redacted] here",
      "ANTHROPIC_API_KEY=[redacted]",
      "Authorization: Bearer [redacted]",
    ]);
  });

  test("scrubbing is idempotent (core scrubs the host's output again)", () => {
    const once = scrubLine("key sk-ant-api03-abc ANTHROPIC_API_KEY=x Bearer y https://e.com/?code=z");
    expect(scrubLine(once)).toBe(once);
    expect(once).toBe("key sk-ant-[redacted] ANTHROPIC_API_KEY=[redacted] Bearer [redacted] https://e.com/?code=[redacted]");
  });

  test("an OAuth code in a URL is scrubbed", () => {
    expect(scrubLine("https://example.com/cb?code=abc123&state=zz&x=1")).toBe(
      "https://example.com/cb?code=[redacted]&state=[redacted]&x=1",
    );
  });

  // Needs the whole repo; skipped where only services/agent-host is mounted
  // (test/isolation/run.sh, the image-build job). Core's own RedactTest
  // asserts the same screens are withheld.
  const redactEx = resolve(import.meta.dir, "../../../apps/platform/lib/platform/agent_host/redact.ex");
  test.skipIf(!existsSync(redactEx))("core's Redact module uses the same login markers", () => {
    const ex = readFileSync(redactEx, "utf8");
    for (const m of LOGIN_MARKERS) expect(ex).toContain(JSON.stringify(m));
  });

  test("the capture runs as the agent, on its own tmux socket, and only reads", () => {
    const argv = captureArgv(A, 80);
    expect(argv.slice(0, 4)).toEqual(["runuser", "-u", userName(A), "--"]);
    expect(argv).toContain(`TMUX_TMPDIR=${runDir(A)}`);
    expect(argv).toContain("capture-pane");
    expect(argv).not.toContain("send-keys");
    expect(argv).toContain("=suite-agent:");
  });

  test("a pane request pushes the redacted text back, and runs nothing but the capture", async () => {
    const seen: string[][] = [];
    const runner: Runner = {
      async run(argv) {
        seen.push(argv);
        return { exitCode: 0, stdout: "working\nsk-ant-api03-SECRET\n", stderr: "" };
      },
    };
    const pushed: [string, Record<string, unknown>][] = [];
    const host = new Host(
      { runner, secrets: new SecretRegistry(), runnerCommand: ["x"], log: () => {} },
      { push: async (e, p) => (pushed.push([e, p]), "ok") },
      "contained",
    );
    await host.handlePane({ agent_id: A, lines: 50, ref: "r1" }, { statusSaysLogin: () => false });
    expect(seen).toHaveLength(1);
    expect(seen[0]).toContain("capture-pane");
    expect(pushed).toEqual([["agent.pane", { ref: "r1", agent_id: A, lines: ["working", "sk-ant-[redacted]"], hidden: null }]]);

    pushed.length = 0;
    seen.length = 0;
    await host.handlePane({ agent_id: A, lines: 50, ref: "r2" }, { statusSaysLogin: () => true });
    expect(seen).toHaveLength(0);
    expect(pushed).toEqual([["agent.pane", { ref: "r2", agent_id: A, lines: [], hidden: "login" }]]);
  });
});

describe("a Codex agent's mode (core task 01a29beb)", () => {
  test("is named on the bridge's command line, not left to burrow-cli's default", () => {
    expect(CODEX_BRIDGE).toEqual(["burrow", "codex", "--no-session", "--sandbox", "danger-full-access", "--approvals", "accept"]);
  });
});

describe("a Codex relay agent's config (core task 01a29beb)", () => {
  // Codex 0.162.0 refuses to load a config with a [model_providers.openai]
  // entry, retry keys included: every relay agent would go offline.
  test("the config.toml written for a fresh agent is openai_base_url and model, two lines and nothing else", () => {
    const home = join(mkdtempSync(join(tmpdir(), "agent-host-codex-")), ".codex");
    writeRelayConfig(home, { key: "TESTONLY-relay-key", baseUrl: "https://core.example/api/agents/llm/openai/v1", model: "fake-gpt" });
    expect(readFileSync(join(home, "config.toml"), "utf8")).toBe(
      'openai_base_url = "https://core.example/api/agents/llm/openai/v1"\nmodel = "fake-gpt"\n',
    );
  });
});

describe("no path from Burrow into an agent's pane", () => {
  const src = resolve(import.meta.dir, "../src");
  const files = readdirSync(src).filter((f) => f.endsWith(".ts"));

  test("nothing in the agent host sends keys to a pane", () => {
    // Positive control: the scan reads real source (pane.ts names capture-pane).
    expect(files.some((f) => readFileSync(resolve(src, f), "utf8").includes("capture-pane"))).toBe(true);
    for (const f of files) {
      const text = readFileSync(resolve(src, f), "utf8");
      expect({ f, sendKeys: /["'`]send-keys["'`]/.test(text) }).toEqual({ f, sendKeys: false });
      expect({ f, pasteBuffer: /paste-buffer|load-buffer/.test(text) }).toEqual({ f, pasteBuffer: false });
    }
  });

  // Task 01a1b365 added the three Claude login commands. None reaches a pane:
  // claude_login.ts writes the code to its own `claude auth login` child's
  // stdin (test/claude_login.test.ts pins that it names no tmux at all).
  test("the commands core can send are exactly start, restart, stop, logs, pane, file_read, check_auth, the three claude login commands, env_names and admin", () => {
    const main = readFileSync(resolve(src, "main.ts"), "utf8");
    const events = [...main.matchAll(/channel\.on\("([^"]+)"/g)].map((m) => m[1]).sort();
    expect(events).toEqual([
      "agent.check_auth",
      "agent.claude_login_code",
      "agent.claude_login_start",
      "agent.claude_logout",
      "agent.file_read",
      "agent.logs",
      "agent.pane",
      "agent.restart",
      "agent.start",
      "agent.stop",
      "host.admin",
      "host.env_names",
    ]);
  });

  test("the two host.* commands never reach a pane or a login: no pane, tmux or login code in docker.ts", () => {
    const docker = readFileSync(resolve(src, "docker.ts"), "utf8");
    expect(docker).not.toMatch(/tmux|capture-pane|statusSaysLogin|agentPane/);
    // Counter-pin: the scan reads real source (docker.ts names the runtime socket).
    expect(docker).toContain("AGENT_HOST_RUNTIME_SOCKET");
  });
});

describe("the API key reaches only its own agent's env file", () => {
  test("agent.start accepts ANTHROPIC_API_KEY and the env file carries it", () => {
    const cmd = parseStart({
      agent_id: A,
      runtime_id: "ada-native-0011aabb",
      runtime_token: "t".repeat(32),
      harness: "claude_code",
      core_url: "http://core:4000",
      env: { ANTHROPIC_API_KEY: "sk-ant-api03-ownkey" },
      files: [],
    });
    expect(typeof cmd).toBe("object");
    const file = renderEnvFile(A, (cmd as { env: Record<string, string> }).env);
    expect(file).toContain("ANTHROPIC_API_KEY='sk-ant-api03-ownkey'");
    expect(file).toContain(`BURROW_AGENT_ID=${A}\n`);
    expect(file).not.toContain("SUITE_");
    // Positive control for the other agent: its file has no key.
    expect(renderEnvFile(B, {})).not.toContain("ANTHROPIC_API_KEY");
  });

  test("the unit template does not carry the key; only the per-agent EnvironmentFile does", () => {
    const unit = templateUnit(PACKAGED_RUNNER);
    expect(unit).not.toContain("ANTHROPIC_API_KEY");
    expect(unit).toContain("EnvironmentFile=/etc/burrow-agents/%i.env");
    expect(dropIn(A)).not.toContain("ANTHROPIC_API_KEY");
  });
});

describe("Burrow's conventions load whatever the owner's CLAUDE.md says (stage 7 round 2, case 7008)", () => {
  const user = { name: userName(A), uid: 1000, gid: 1000, home: `/home/${userName(A)}`, work: `/home/${userName(A)}/work`, runDir: runDir(A) };

  test("the user memory file is ~/.claude/CLAUDE.md: outside the work dir the owner's files are written into", () => {
    expect(userMemoryPath(user)).toBe(`/home/${userName(A)}/.claude/CLAUDE.md`);
    expect(userMemoryPath(user).startsWith(`${user.work}/`)).toBe(false);
    // The owner's editor cannot name it: keys are relative to the work dir.
    expect(isFileKey("~/.claude/CLAUDE.md")).toBe(false);
    expect(isFileKey("../.claude/CLAUDE.md")).toBe(false);
  });

  test("it carries suite-cli's text after a header; without it, the reply rule", () => {
    const text = "## Always respond in channel\n\nuse suite_reply\n";
    const full = renderUserMemory(text);
    expect(full.startsWith(HEADER)).toBe(true);
    expect(full).toContain(text);
    expect(renderUserMemory(null)).toContain(FALLBACK);
    expect(FALLBACK).toContain("burrow_reply");
    // The fallback also names the pre-0.5.0 plugin's name, so an agent on an
    // old plugin is not left without a reply tool.
    expect(FALLBACK).toContain("suite_reply");
  });

  test("--check's reply rule accepts burrow_reply or its deprecated alias suite_reply, and nothing else", () => {
    expect(carriesReplyRule("reply via `burrow_reply`")).toBe(true);
    expect(carriesReplyRule("reply via `suite_reply`")).toBe(true);
    // Control: the check can fail.
    expect(carriesReplyRule("## Always respond in channel\n\nreply in channel")).toBe(false);
    expect(carriesReplyRule("")).toBe(false);
  });

  test("burrow-cli's BURROW_CONVENTIONS is read from its installed sources; a missing lib is null", async () => {
    const lib = mkdtempSync(`${tmpdir()}/suite-cli-lib-`);
    try {
      mkdirSync(`${lib}/src`);
      writeFileSync(`${lib}/src/claude_md.ts`, 'export const BURROW_CONVENTIONS = "## Always respond in channel\\n\\nsuite_reply STUB";\n');
      expect(await loadBurrowConventions(lib)).toBe("## Always respond in channel\n\nsuite_reply STUB");
      expect(await loadBurrowConventions(`${lib}/nope`)).toBeNull();
    } finally {
      rmSync(lib, { recursive: true, force: true });
    }
  });

  test("written as the agent, content on stdin, every start", async () => {
    const calls: { argv: string[]; stdin?: string }[] = [];
    const runner: Runner = {
      async run(argv, options) {
        calls.push({ argv, stdin: options?.stdin });
        return { exitCode: 0, stdout: "", stderr: "" };
      },
    };
    const logs: string[] = [];
    const deps = { runner, secrets: new SecretRegistry(), runnerCommand: ["x"], log: (l: string) => logs.push(l), conventions: async () => "CONV suite_reply" };
    await writeConventions(deps, user, A);
    expect(calls).toHaveLength(1);
    expect(calls[0]!.argv.slice(0, 4)).toEqual(["runuser", "-u", userName(A), "--"]);
    expect(calls[0]!.argv).toContain(userMemoryPath(user));
    expect(calls[0]!.stdin).toBe(renderUserMemory("CONV suite_reply"));
    expect(logs).toEqual([]);

    // Positive control for the log: no text loaded is said out loud.
    await writeConventions({ ...deps, conventions: async () => null }, user, A);
    expect(calls[1]!.stdin).toBe(renderUserMemory(null));
    expect(logs).toHaveLength(1);
  });

  test("a failed write is an error, not a silent skip", async () => {
    const runner: Runner = { run: async () => ({ exitCode: 1, stdout: "", stderr: "denied" }) };
    await expect(writeUserMemory(runner, user, "x")).rejects.toThrow("denied");
  });
});

describe("the API key check (stage 7 round 2, case 7009)", () => {
  const recording = (status: number | Error) => {
    const seen: { url: string; headers: Record<string, string> }[] = [];
    const f: Fetch = async (url, init) => {
      seen.push({ url, headers: init.headers });
      if (status instanceof Error) throw status;
      return { status };
    };
    return { f, seen };
  };

  test("the env file parses back to what renderEnvFile wrote, quotes and backslashes included", () => {
    const env = { ANTHROPIC_API_KEY: "sk-ant-api03-a'b\\c", ANTHROPIC_BASE_URL: "http://x.invalid" };
    const parsed = parseEnvFile(renderEnvFile(A, env));
    expect(parsed.ANTHROPIC_API_KEY).toBe(env.ANTHROPIC_API_KEY);
    expect(parsed.ANTHROPIC_BASE_URL).toBe(env.ANTHROPIC_BASE_URL);
    expect(parsed.BURROW_AGENT_ID).toBe(A);
    expect(Object.keys(parsed).filter((k) => k.startsWith("SUITE_"))).toEqual([]);
  });

  test("401 is rejected, 2xx ok, anything else unknown; one request, key in a header only", async () => {
    const env = { ANTHROPIC_API_KEY: "sk-ant-api03-KEYVALUE" };
    for (const [status, want] of [[401, "rejected"], [200, "ok"], [403, "unknown"], [500, "unknown"]] as const) {
      const { f, seen } = recording(status);
      expect(await checkApiKey(env, f)).toBe(want);
      expect(seen).toHaveLength(1);
      expect(seen[0]!.url).toBe("https://api.anthropic.com/v1/models?limit=1");
      expect(seen[0]!.url).not.toContain("KEYVALUE");
      expect(seen[0]!.headers["x-api-key"]).toBe("sk-ant-api03-KEYVALUE");
    }
    const failing = recording(new Error("network down"));
    expect(await checkApiKey(env, failing.f)).toBe("unknown");
  });

  test("no key (a subscription login) is never checked: unknown, no request", async () => {
    const { f, seen } = recording(200);
    expect(await checkApiKey({ BURROW_AGENT_ID: A }, f)).toBe("unknown");
    expect(await checkApiKey(null, f)).toBe("unknown");
    expect(seen).toHaveLength(0);
  });

  test("a metered agent's ANTHROPIC_AUTH_TOKEN is checked as a Bearer against the relay's /v1/models", async () => {
    for (const [status, want] of [[401, "rejected"], [200, "ok"], [503, "unknown"]] as const) {
      const { f, seen } = recording(status);
      const env = { ANTHROPIC_AUTH_TOKEN: "brk_RELAYKEY", ANTHROPIC_BASE_URL: "http://core.invalid/api/agents/llm" };
      expect(await checkApiKey(env, f)).toBe(want);
      expect(seen).toHaveLength(1);
      expect(seen[0]!.url).toBe("http://core.invalid/api/agents/llm/v1/models?limit=1");
      expect(seen[0]!.url).not.toContain("RELAYKEY");
      expect(seen[0]!.headers.authorization).toBe("Bearer brk_RELAYKEY");
      expect(seen[0]!.headers["x-api-key"]).toBeUndefined();
    }
  });

  test("an ANTHROPIC_API_KEY wins over ANTHROPIC_AUTH_TOKEN, as in Claude Code", async () => {
    const { f, seen } = recording(200);
    expect(await checkApiKey({ ANTHROPIC_API_KEY: "sk-ant-api03-K", ANTHROPIC_AUTH_TOKEN: "brk_T" }, f)).toBe("ok");
    expect(seen[0]!.headers["x-api-key"]).toBe("sk-ant-api03-K");
    expect(seen[0]!.headers.authorization).toBeUndefined();
  });

  test("ANTHROPIC_BASE_URL is honoured, as Claude Code honours it", async () => {
    const { f, seen } = recording(401);
    expect(await checkApiKey({ ANTHROPIC_API_KEY: "k", ANTHROPIC_BASE_URL: "http://proxy.invalid/" }, f)).toBe("rejected");
    expect(seen[0]!.url).toBe("http://proxy.invalid/v1/models?limit=1");
  });

  test("a rejected key reads needs_login over a live observation, never over stopped or crashed", () => {
    const live = observe(A, { active: "active", sub: "running" }, { state: "ready" });
    expect(live.state).toBe("running");
    expect(withAuth(live, true)).toMatchObject({ state: "needs_login", detail: "auth_error", login: { step: "auth_error" } });
    expect(withAuth(live, false)).toEqual(live);
    const stopped = observe(A, { active: "inactive", sub: "dead" }, null);
    expect(withAuth(stopped, true)).toEqual(stopped);
  });

  test("check_auth answers first, then reports the agent needs_login; ok changes nothing", async () => {
    const runner: Runner = { run: async () => ({ exitCode: 0, stdout: "ActiveState=active\nSubState=running\n", stderr: "" }) };
    const pushed: [string, Record<string, unknown>][] = [];
    const auth = (status: number): AuthDeps => ({ readEnv: () => ({ ANTHROPIC_API_KEY: "sk-ant-api03-x" }), fetch: async () => ({ status }) });
    const mk = (status: number) =>
      new Host(
        { runner, secrets: new SecretRegistry(), runnerCommand: ["x"], log: () => {} },
        { push: async (e, p) => (pushed.push([e, p]), "ok") },
        "contained",
        auth(status),
      );

    await mk(401).handleCheckAuth({ agent_id: A, ref: "r1" });
    expect(pushed.map(([e]) => e)).toEqual(["agent.auth", "agent.state"]);
    expect(pushed[0]![1]).toEqual({ ref: "r1", agent_id: A, result: "rejected" });
    expect(pushed[1]![1]).toMatchObject({ agent_id: A, state: "needs_login", detail: "auth_error" });

    pushed.length = 0;
    await mk(200).handleCheckAuth({ agent_id: A, ref: "r2" });
    expect(pushed).toEqual([["agent.auth", { ref: "r2", agent_id: A, result: "ok" }]]);

    pushed.length = 0;
    await mk(401).handleCheckAuth({ agent_id: "not-an-id", ref: "r3" });
    expect(pushed).toEqual([]);
  });
});

describe("core's URL comes from BURROW_CORE_URL only (task 01a18dab)", () => {
  const main = resolve(import.meta.dir, "..", "src", "main.ts");
  const start = (env: Record<string, string>) =>
    Bun.spawnSync([process.execPath, "run", main], {
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", AGENT_HOST_TOKEN: "t", AGENT_HOST_PROFILE: "contained", ...env },
      stdout: "pipe",
      stderr: "pipe",
    });

  test("the legacy name alone is not read: exit 2, stderr names BURROW_CORE_URL", () => {
    const legacy = ["SUITE", "CORE_URL"].join("_");
    const r = start({ [legacy]: "http://127.0.0.1:9" });
    expect(r.exitCode).toBe(2);
    const err = r.stderr.toString();
    expect(err).toContain("agent-host: BURROW_CORE_URL is not set");
    expect(err).not.toContain("deprecated");
  });

  test("blank counts as unset", () => {
    const r = start({ BURROW_CORE_URL: "   " });
    expect(r.exitCode).toBe(2);
    expect(r.stderr.toString()).toContain("agent-host: BURROW_CORE_URL is not set");
  });

  test("main.ts reads it with required(), and the fallback module is gone", () => {
    const src = readFileSync(main, "utf8");
    expect(src).toContain('required("BURROW_CORE_URL")');
    expect(src).not.toContain("readEnv");
    expect(existsSync(resolve(import.meta.dir, "..", "src", "env.ts"))).toBe(false);
  });
});

// Task 01a17b1c stage 2: drift detection, force_keys and the redacted file read.
describe("native file drift", () => {
  const user = { name: "agent-98259d347cbe", uid: 1001, gid: 1001, home: "/h", work: "/h/work", runDir: "/run/x" };

  /** A runner whose "disk" is a map; READ_SCRIPT serves it, WRITE_SCRIPT updates it. */
  function diskRunner(disk: Map<string, string>) {
    const writes: string[] = [];
    const runner: Runner = {
      run: async (argv, opts) => {
        const script = argv[argv.indexOf("-c") + 1];
        const join = (dir: string, base: string) => (dir === "" ? base : `${dir}/${base}`);
        if (script === READ_SCRIPT) {
          const body = disk.get(join(argv[argv.length - 2]!, argv[argv.length - 1]!));
          return body === undefined ? { exitCode: 4, stdout: "", stderr: "" } : { exitCode: 0, stdout: body, stderr: "" };
        }
        const key = join(argv[argv.length - 3]!, argv[argv.length - 2]!);
        writes.push(key);
        disk.set(key, opts?.stdin ?? "");
        return { exitCode: 0, stdout: "", stderr: "" };
      },
    };
    return { runner, writes };
  }

  test("a file the agent edited since the host wrote it is left alone, and reported", async () => {
    const disk = new Map([["CLAUDE.md", "# v1\n"], ["notes.md", "n1\n"]]);
    const { runner, writes } = diskRunner(disk);
    const priorShas = { "CLAUDE.md": sha256Hex("# v1\n"), "notes.md": sha256Hex("n1\n") };
    disk.set("CLAUDE.md", "# v1\nthe agent added a line\n");

    const res = await writeAgentFiles(
      runner,
      user,
      [{ key: "CLAUDE.md", content: "# v2\n", version: 2 }, { key: "notes.md", content: "n2\n", version: 2 }],
      { priorShas },
    );

    expect(res.drifted).toEqual(["CLAUDE.md"]);
    expect(res.applied).toEqual({ "notes.md": 2 });
    expect(disk.get("CLAUDE.md")).toBe("# v1\nthe agent added a line\n");
    expect(writes).toEqual(["notes.md"]);
    expect(res.shas).toEqual({ "notes.md": sha256Hex("n2\n") });
  });

  test("a drifted key is overwritten only when core names it in force_keys", async () => {
    const disk = new Map([["CLAUDE.md", "edited by the agent\n"]]);
    const { runner } = diskRunner(disk);
    const priorShas = { "CLAUDE.md": sha256Hex("# v1\n") };
    const file = { key: "CLAUDE.md", content: "# owner resolved\n", version: 3 };

    expect((await writeAgentFiles(runner, user, [file], { priorShas })).drifted).toEqual(["CLAUDE.md"]);
    const forced = await writeAgentFiles(runner, user, [file], { priorShas, force: new Set(["CLAUDE.md"]) });
    expect(forced.drifted).toEqual([]);
    expect(forced.applied).toEqual({ "CLAUDE.md": 3 });
    expect(disk.get("CLAUDE.md")).toBe("# owner resolved\n");
  });

  test("a deleted file counts as drift; a key with no record is written", async () => {
    const disk = new Map<string, string>();
    const { runner } = diskRunner(disk);
    expect(await detectDrift(runner, user, { "gone.md": sha256Hex("x") })).toEqual(["gone.md"]);
    const res = await writeAgentFiles(runner, user, [{ key: "new.md", content: "n\n", version: 1 }], { priorShas: {} });
    expect(res.applied).toEqual({ "new.md": 1 });
  });

  test("detectDrift is quiet while the disk matches", async () => {
    const disk = new Map([["a.md", "same\n"]]);
    const { runner } = diskRunner(disk);
    expect(await detectDrift(runner, user, { "a.md": sha256Hex("same\n") })).toEqual([]);
  });

  test("parseStart carries force_keys; a malformed list is refused", () => {
    const good = {
      agent_id: A, runtime_id: "ada-native-1234abcd", runtime_token: "t".repeat(32), harness: "claude_code",
      core_url: "http://core:4000", env: {},
    };
    expect(parseStart(good)).toMatchObject({ force_keys: [] });
    expect(parseStart({ ...good, force_keys: ["CLAUDE.md"] })).toMatchObject({ force_keys: ["CLAUDE.md"] });
    expect(parseStart({ ...good, force_keys: ["../x"] })).toBeString();
    expect(parseStart({ ...good, force_keys: "CLAUDE.md" })).toBeString();
  });

  test("a read never shows a secret value: names only, env/headers replaced", () => {
    const probe = `probe-${crypto.randomUUID()}`;
    const env = redactForRead(".env", `API_KEY=${probe}\nexport OTHER=${probe}\n`);
    expect(env).toBe("API_KEY\nOTHER\n");
    const creds = redactForRead(".claude/.credentials.json", JSON.stringify({ oauth: { token: probe } }));
    expect(creds).toBe("oauth.token\n");
    const mcp = redactForRead(
      ".mcp.json",
      JSON.stringify({ mcpServers: { s: { command: "x", env: { FAKE_TOKEN: probe, OK: "${OK}" }, headers: { "X-Key": probe } } } }),
    );
    expect(mcp).not.toContain(probe);
    expect(mcp).toContain("FAKE_TOKEN");
    expect(mcp).toContain("${OK}");
    expect(redactForRead(".mcp.json", `{"broken": ${probe}`)).not.toContain(probe);
    expect(redactForRead("CLAUDE.md", "# hello\n")).toBe("# hello\n");
  });

  test("the file read is read only: no write or tmux command in its script", () => {
    expect(READ_SCRIPT).not.toMatch(/mktemp|mv |chmod|send-keys|capture-pane|> "/);
  });
});

describe("full root (task 01a17b10 stage 3)", () => {
  const deps = { runner: { async run() { return { exitCode: 0, stdout: "", stderr: "" }; } } as Runner, secrets: new SecretRegistry(), runnerCommand: ["x"], log: () => {} };
  const auth = (env: Record<string, string> | null): AuthDeps => ({ readEnv: () => env, fetch: async () => ({ status: 200 }) });

  function fakeDocker() {
    const calls: string[] = [];
    const docker = async (path: string, init: { method: string; body?: string }) => {
      calls.push(`${init.method} ${path.split("?")[0]}`);
      const body: unknown = path.startsWith("/containers/json")
        ? [{ Id: "abc" }]
        : path === "/containers/abc/json"
          ? { Id: "abc", Name: "/core", Config: { Image: "registry.invalid/core:old" }, HostConfig: {}, NetworkSettings: { Networks: { default: {} } } }
          : path.startsWith("/containers/create")
            ? { Id: "new1" }
            : {};
      return { status: 200, json: async () => body, text: async () => "" };
    };
    return { docker, calls };
  }

  test("the hello advertises full_root, false by default, the claude_login feature and an unknown build", () => {
    expect(new Host(deps, { push: async () => "ok" }, "contained").hello()).toEqual({ profile: "contained", full_root: false, features: ["claude_login"], build: "unknown" });
    expect(new Host(deps, { push: async () => "ok" }, "contained", undefined, true, null).hello()).toEqual({ profile: "contained", full_root: true, features: ["claude_login"], build: "unknown" });
  });

  describe("hello.build, read from BUILD_TREE beside src/", () => {
    const TREE = "0123456789abcdef0123456789abcdef01234567";
    const helloFrom = (path: string) =>
      new Host(deps, { push: async () => "ok" }, "full_machine", undefined, false, null, undefined, undefined, readBuildTree(path)).hello();

    function buildFile(content: string | null): string {
      const dir = mkdtempSync(resolve(tmpdir(), "agent-host-build-"));
      const path = resolve(dir, "BUILD_TREE");
      if (content !== null) writeFileSync(path, content);
      return path;
    }

    test("present: the hello carries the tree id in the file", () => {
      const path = buildFile(`${TREE}\n`);
      expect(readBuildTree(path)).toBe(TREE);
      expect(helloFrom(path).build).toBe(TREE);
      // A second tree is reported as itself, so the value is read, not constant.
      const other = buildFile("fedcba9876543210fedcba9876543210fedcba98");
      expect(helloFrom(other).build).toBe("fedcba9876543210fedcba9876543210fedcba98");
    });

    test("absent: the hello says unknown", () => {
      const path = buildFile(null);
      expect(existsSync(path)).toBe(false);
      expect(readBuildTree(path)).toBe("unknown");
      expect(helloFrom(path).build).toBe("unknown");
    });

    test("malformed: anything but one 40-hex id is unknown", () => {
      for (const bad of ["", "unknown\n", TREE.slice(0, 39), `${TREE}0`, TREE.toUpperCase(), `${TREE}\n${TREE}\n`, `tree ${TREE}`]) {
        expect(readBuildTree(buildFile(bad))).toBe("unknown");
        expect(helloFrom(buildFile(bad)).build).toBe("unknown");
      }
      // A directory where the file should be is unreadable, not a crash.
      const dir = mkdtempSync(resolve(tmpdir(), "agent-host-build-"));
      expect(readBuildTree(dir)).toBe("unknown");
    });

    test("the default path is BUILD_TREE in the agent-host root, beside src/, whatever the cwd", () => {
      expect(BUILD_TREE_PATH).toBe(resolve(import.meta.dir, "..", "BUILD_TREE"));
      expect(existsSync(resolve(BUILD_TREE_PATH, "..", "src", "build.ts"))).toBe(true);
    });
  });

  test("with full root off, restart/deploy/rollback answer requires_full_root and touch no socket", async () => {
    const { docker, calls } = fakeDocker();
    const pushed: [string, Record<string, unknown>][] = [];
    const host = new Host(deps, { push: async (e, p) => (pushed.push([e, p]), "ok") }, "contained", undefined, false, docker);
    for (const op of ["restart", "deploy", "rollback"]) await host.handleAdmin({ op, service: "core", tag: "t", ref: op });
    expect(calls).toEqual([]);
    expect(pushed).toHaveLength(3);
    for (const [event, p] of pushed) {
      expect(event).toBe("host.reply");
      expect((p.result as Record<string, unknown>).error).toBe("requires_full_root");
      expect((p.result as Record<string, unknown>).manifest_key).toBe("agents.full_root");
    }
  });

  test("with full root on, restart and deploy drive the runtime socket", async () => {
    const { docker, calls } = fakeDocker();
    const pushed: [string, Record<string, unknown>][] = [];
    const host = new Host(deps, { push: async (e, p) => (pushed.push([e, p]), "ok") }, "contained", undefined, true, docker);
    await host.handleAdmin({ op: "restart", service: "core", ref: "r1" });
    expect(calls).toContain("POST /containers/abc/restart");
    await host.handleAdmin({ op: "deploy", service: "core", tag: "new", ref: "r2" });
    expect(calls).toContain("POST /images/create");
    expect(calls).toContain("POST /containers/new1/start");
    expect((pushed[1]?.[1].result as Record<string, unknown>).image).toBe("registry.invalid/core:new");
    await host.handleAdmin({ op: "rollback", service: "core", ref: "r3" });
    expect((pushed[2]?.[1].result as Record<string, unknown>).image).toBe("registry.invalid/core:old");
  });

  test("env names reply carries names only, never values", async () => {
    const pushed: [string, Record<string, unknown>][] = [];
    const host = new Host(deps, { push: async (e, p) => (pushed.push([e, p]), "ok") }, "contained", auth({ ZED: "secret-value-1", ALPHA: "secret-value-2" }));
    await host.handleEnvNames({ agent_id: A, ref: "r" });
    expect(pushed).toEqual([["host.reply", { ref: "r", result: { names: ["ALPHA", "ZED"] } }]]);
    expect(JSON.stringify(pushed)).not.toContain("secret-value");
  });
});

describe("ensureAgentUser with a missing home", () => {
  const id = "01a17b51-76e1-7000-8eab-0288b6aa15b0";

  /** A runner over a tiny fake fs: the user exists; `homes` maps path to its mode, owner and whether skel was copied in. */
  function fakeHost(homeExists: boolean) {
    const homes = new Map<string, { mode: string; owner: string; skel: boolean }>();
    const calls: string[][] = [];
    const runner: Runner = {
      run: async (argv) => {
        calls.push(argv);
        const [cmd, ...a] = argv;
        const last = a[a.length - 1]!;
        const ok = (stdout = "") => ({ exitCode: 0, stdout, stderr: "" });
        if (cmd === "stat") {
          const h = homes.get(last);
          return h === undefined ? { exitCode: 1, stdout: "", stderr: "No such file or directory" } : ok("directory 1001");
        }
        if (cmd === "id") return ok("1001");
        if (cmd === "install" && a.includes("-d")) {
          homes.set(last, { mode: a[a.indexOf("-m") + 1]!, owner: a[a.indexOf("-o") + 1]!, skel: false });
          return ok();
        }
        if (cmd === "cp") {
          const h = homes.get(last.replace(/\/$/, ""));
          if (h === undefined) return { exitCode: 1, stdout: "", stderr: "no such dir" };
          h.skel = a[a.length - 2] === "/etc/skel/.";
          return ok();
        }
        if (cmd === "chown") {
          const h = homes.get(last);
          if (h !== undefined) h.owner = a[a.length - 2]!.split(":")[0]!;
          return ok();
        }
        if (cmd === "chmod") {
          const h = homes.get(last);
          if (h === undefined) return { exitCode: 1, stdout: "", stderr: `chmod: cannot access '${last}': No such file or directory` };
          h.mode = a[0]!;
          return ok();
        }
        return ok(); // getent (user and group exist), loginctl, the other installs
      },
    };
    if (homeExists) homes.set(homeDir(id), { mode: "0755", owner: "agent-x", skel: false });
    return { runner, homes, calls };
  }

  test("user exists, home missing: home is created 0700, owned by the agent, seeded from skel, then chmod succeeds", async () => {
    const { runner, homes } = fakeHost(false);
    const user = await ensureAgentUser(runner, id);
    const h = homes.get(user.home);
    expect(h).toBeDefined();
    expect(h!.mode).toBe("0700");
    expect(h!.owner).toBe(user.name);
    expect(h!.skel).toBe(true);
  });

  test("an existing home is not recreated or re-seeded", async () => {
    const { runner, calls } = fakeHost(true);
    await ensureAgentUser(runner, id);
    expect(calls.some((c) => c[0] === "cp")).toBe(false);
  });
});

/**
 * A subscription login's expiry, read from the pane (task 01a27560 stage 1).
 * Fixtures under test/fixtures/pane-auth/:
 *   invalid-key-turn.120.txt  MEASURED: burrow-cli
 *     test/fixtures/claude-code-2.1.295-onboarding/invalid-key-turn.120.txt at
 *     burrow-cli commit 9e444ad, copied verbatim.
 *   invalid-key-turn-2.1.354.120.txt  MEASURED: the same turn on 2.1.354, from
 *     burrow-cli's test/fixtures/claude-code-2.1.354-onboarding/, verbatim: no
 *     `✻` line, and a placeholder in the input box.
 *   login-expired-turn.120.txt  DERIVED: the same, with the error line
 *     replaced by the field report's string. Not captured.
 *   later-reply-{channel,prompt} / login-after-error /
 *   busy-after-error-{channel,prompt}  DERIVED: an old auth error followed by
 *     a newer reply, by `/login` and its output, and by a newer busy turn;
 *     `-channel` turns arrive as `←` lines (no `❯` prompt, so only the `●`
 *     stop can end the scan), `-prompt` turns as typed prompts. Not captured.
 *   field-login-expired-channel.120.txt  DERIVED FROM AN OPERATOR'S
 *     DESCRIPTION OF A FIELD PANE, NOT CAPTURED: channel turns (`←` inbound,
 *     `●` error, `✻` done), the error line itself starting with `●`, and
 *     unsent text left in the input box. Invented neutral text throughout.
 */
describe("a subscription login's expiry, read from the pane (task 01a27560)", () => {
  const fixture = (name: string): string => readFileSync(resolve(import.meta.dir, "fixtures/pane-auth", name), "utf8");
  const LIVE = "ActiveState=active\nSubState=running\n";

  test("the copied auth errors are burrow-cli's at the cited commit, word for word", () => {
    const pinned = readFileSync(resolve(import.meta.dir, "fixtures/burrow-cli-auth-errors-9e444ad.txt"), "utf8")
      .split("\n")
      .filter((l) => l !== "" && !l.startsWith("#"));
    expect([...PANE_AUTH_ERRORS] as string[]).toEqual(pinned);
  });

  test("burrow-cli's measured invalid-key turn reads its error", () => {
    expect(paneAuthFailure(fixture("invalid-key-turn.120.txt"))).toBe("Invalid API key · Fix external API key");
  });

  test("2.1.354's invalid-key turn (no done line, a placeholder in the input box) reads its error", () => {
    const pane = fixture("invalid-key-turn-2.1.354.120.txt");
    expect(pane).toMatch(/^❯\sOnce fixed, send a message$/m); // Claude Code draws a no-break space here.
    expect(pane).not.toContain("✻");
    expect(paneAuthFailure(pane)).toBe("Invalid API key · Fix external API key");
    // DERIVED from it: every other auth error in the same place.
    for (const e of PANE_AUTH_ERRORS) expect(paneAuthFailure(pane.replace("Invalid API key · Fix external API key", e))).toBe(e);
  });

  test("the field string under a turn reads Login expired", () => {
    expect(paneAuthFailure(fixture("login-expired-turn.120.txt"))).toBe("Login expired · Please run /login");
  });

  test("the field pane shape: a ● error line, channel turns and unsent input-box text read Login expired", () => {
    expect(paneAuthFailure(fixture("field-login-expired-channel.120.txt"))).toBe("Login expired · Please run /login");
  });

  test("a later reply after an old auth error is history: null", () => {
    expect(paneAuthFailure(fixture("later-reply-channel.120.txt"))).toBeNull();
    expect(paneAuthFailure(fixture("later-reply-prompt.120.txt"))).toBeNull();
  });

  test("/login and its output after the error: null", () => {
    expect(paneAuthFailure(fixture("login-after-error.120.txt"))).toBeNull();
  });

  test("a newer busy turn (tool lines, a spinner) after an old error: null", () => {
    expect(paneAuthFailure(fixture("busy-after-error-channel.120.txt"))).toBeNull();
    expect(paneAuthFailure(fixture("busy-after-error-prompt.120.txt"))).toBeNull();
  });

  test("every copied string is recognised under ⎿ and as a ● line; nothing else is", () => {
    const R = "─".repeat(40);
    const box = `\n${R}\n❯ \n${R}\n  ⏵⏵ footer`;
    for (const e of PANE_AUTH_ERRORS) {
      expect(paneAuthFailure(`❯ hi\n  ⎿  ${e}\n\n✻ Crunched for 0s${box}`)).toBe(e);
      expect(paneAuthFailure(`← burrow-channel: hi\n● ${e}\n✻ Brewed for 0s${box}`)).toBe(e);
    }
    expect(paneAuthFailure(`❯ hi\n  ⎿  Some other error${box}`)).toBeNull();
    expect(paneAuthFailure("")).toBeNull();
    // An error only in the footer or the input box is not a turn's.
    expect(paneAuthFailure(`✻ Crunched for 0s${box.replace("❯ ", "❯ Login expired · Please run /login")}`)).toBeNull();
  });

  test("only the last 60 lines are read", () => {
    const old = `❯ hi\n  ⎿  Login expired · Please run /login\n`;
    expect(paneAuthFailure(old + "noise\n".repeat(30))).toBe("Login expired · Please run /login");
    expect(paneAuthFailure(old + "noise\n".repeat(60))).toBeNull();
  });

  test("subscriptionClaude: Claude Code with no key or token only", () => {
    expect(subscriptionClaude({ BURROW_AGENT_ID: A, BURROW_AGENT_HARNESS: "claude_code" })).toBe(true);
    expect(subscriptionClaude({ BURROW_AGENT_ID: A })).toBe(true);
    expect(subscriptionClaude({ BURROW_AGENT_HARNESS: "codex" })).toBe(false);
    expect(subscriptionClaude({ BURROW_AGENT_HARNESS: "openai_compatible" })).toBe(false);
    expect(subscriptionClaude({ ANTHROPIC_API_KEY: "sk-ant-api03-x" })).toBe(false);
    expect(subscriptionClaude({ ANTHROPIC_AUTH_TOKEN: "brk_x" })).toBe(false);
    expect(subscriptionClaude(null)).toBe(false);
  });

  const harness = (env: Record<string, string>, pane: { text: string | null }, status = 200) => {
    const panes: string[] = [];
    const logs: string[] = [];
    const pushed: [string, Record<string, unknown>][] = [];
    const fetched: string[] = [];
    const runner: Runner = { run: async () => ({ exitCode: 0, stdout: LIVE, stderr: "" }) };
    const auth: AuthDeps = {
      readEnv: () => env,
      fetch: async (url) => (fetched.push(url), { status }),
      readPane: async (id) => (panes.push(id), pane.text),
    };
    const host = new Host(
      { runner, secrets: new SecretRegistry(), runnerCommand: ["x"], log: (l) => logs.push(l) },
      { push: async (e, p) => (pushed.push([e, p]), "ok") },
      "contained",
      auth,
    );
    return { host, panes, logs, pushed, fetched };
  };
  const SUB = { BURROW_AGENT_ID: A, BURROW_AGENT_HARNESS: "claude_code" };
  // The unit reads active/running and there is no status file here, so the
  // host's own observation is `starting`: the live state `withAuth` overrides
  // (on a real host, with the status file saying ready, it is `running`).
  const LIVE_STATE = "starting";

  test("check_auth answers rejected for a subscription agent whose pane shows the error, then reports needs_login", async () => {
    const h = harness(SUB, { text: fixture("field-login-expired-channel.120.txt") });
    await h.host.handleCheckAuth({ agent_id: A, ref: "r1" });
    expect(h.fetched).toEqual([]);
    expect(h.pushed.map(([e]) => e)).toEqual(["agent.auth", "agent.state"]);
    expect(h.pushed[0]![1]).toEqual({ ref: "r1", agent_id: A, result: "rejected" });
    expect(h.pushed[1]![1]).toMatchObject({ agent_id: A, state: "needs_login", detail: "auth_error" });
    // The log names the constant, never a pane line.
    expect(h.logs).toEqual([
      `agent ${A}: sign-in check: no answer (core asked)`,
      `agent ${A}: sign-in check: rejected (Login expired · Please run /login)`,
    ]);
    expect(h.logs.join("\n")).not.toContain("burrow-channel");
  });

  test("check_auth answers unknown for a subscription agent whose pane does not match", async () => {
    const h = harness(SUB, { text: fixture("later-reply-channel.120.txt") });
    await h.host.handleCheckAuth({ agent_id: A, ref: "r2" });
    expect(h.panes).toEqual([A]);
    expect(h.pushed).toEqual([["agent.auth", { ref: "r2", agent_id: A, result: "unknown" }]]);
    expect((await h.host.observe(A)).state).toBe(LIVE_STATE);
  });

  test("an API-key agent's pane is never read: 200 is ok", async () => {
    const h = harness({ BURROW_AGENT_HARNESS: "claude_code", ANTHROPIC_API_KEY: "sk-ant-api03-x" }, { text: fixture("login-expired-turn.120.txt") });
    await h.host.handleCheckAuth({ agent_id: A, ref: "r3" });
    expect(h.pushed).toEqual([["agent.auth", { ref: "r3", agent_id: A, result: "ok" }]]);
    expect(h.panes).toEqual([]);
    const metered = harness({ ANTHROPIC_AUTH_TOKEN: "brk_x", ANTHROPIC_BASE_URL: "http://core.invalid/llm" }, { text: fixture("login-expired-turn.120.txt") }, 503);
    await metered.host.handleCheckAuth({ agent_id: A, ref: "r4" });
    expect(metered.pushed).toEqual([["agent.auth", { ref: "r4", agent_id: A, result: "unknown" }]]);
    expect(metered.panes).toEqual([]);
    const codex = harness({ BURROW_AGENT_HARNESS: "codex" }, { text: fixture("login-expired-turn.120.txt") });
    await codex.host.handleCheckAuth({ agent_id: A, ref: "r5" });
    expect(codex.pushed).toEqual([["agent.auth", { ref: "r5", agent_id: A, result: "unknown" }]]);
    expect(codex.panes).toEqual([]);
  });

  test("a pane rejection is not sticky: observe returns to the live state once the pane no longer shows the error", async () => {
    const pane = { text: fixture("login-expired-turn.120.txt") as string | null };
    const h = harness(SUB, pane);
    await h.host.handleCheckAuth({ agent_id: A, ref: "r6" });
    expect(await h.host.observe(A)).toMatchObject({ state: "needs_login", detail: "auth_error" });
    expect(await h.host.observe(A)).toMatchObject({ state: "needs_login", detail: "auth_error" });
    pane.text = fixture("login-after-error.120.txt");
    expect((await h.host.observe(A)).state).toBe(LIVE_STATE);
    // Once dropped, the pane is not read again until the next check.
    const reads = h.panes.length;
    pane.text = fixture("login-expired-turn.120.txt");
    expect((await h.host.observe(A)).state).toBe(LIVE_STATE);
    expect(h.panes.length).toBe(reads);
  });

  test("the default pane read is the read-only capture through the host's runner", async () => {
    const seen: string[][] = [];
    const runner: Runner = {
      async run(argv) {
        seen.push(argv);
        return argv.includes("capture-pane")
          ? { exitCode: 0, stdout: fixture("login-expired-turn.120.txt"), stderr: "" }
          : { exitCode: 0, stdout: LIVE, stderr: "" };
      },
    };
    const pushed: [string, Record<string, unknown>][] = [];
    const host = new Host(
      { runner, secrets: new SecretRegistry(), runnerCommand: ["x"], log: () => {} },
      { push: async (e, p) => (pushed.push([e, p]), "ok") },
      "contained",
      { readEnv: () => SUB, fetch: async () => ({ status: 200 }) },
    );
    await host.handleCheckAuth({ agent_id: A, ref: "r7" });
    expect(pushed[0]![1]).toEqual({ ref: "r7", agent_id: A, result: "rejected" });
    const captures = seen.filter((a) => a.includes("capture-pane"));
    expect(captures.length).toBeGreaterThan(0);
    expect(captures[0]).toEqual(captureArgv(A, 60));
    expect(seen.flat().some((a) => a === "send-keys")).toBe(false);
  });
});

describe("whether a Claude agent is signed in: Claude Code is asked (task 01a29d2c)", () => {
  const fixture = (name: string): string => readFileSync(resolve(import.meta.dir, "fixtures/pane-auth", name), "utf8");
  const TICKET = fixture("mark-above-box-after-failed-turn-2.1.354.80.txt");
  const MARK_ONLY = fixture("mark-above-box-only-2.1.354.80.txt");
  const QUOTE = fixture("reply-quotes-the-words-2.1.354.80.txt");
  const UNSENT = fixture("unsent-words-2.1.354.80.txt");
  const REDRAWN = fixture("old-error-redrawn-after-restart-2.1.354.80.txt");
  const PENDING = fixture("pending-message-after-old-error-2.1.354.80.txt");
  const API_401 = fixture("api-401-turn-2.1.354.80.txt");
  const GOOD_TURN = fixture("good-turn-after-old-error-2.1.354.80.txt");
  const EXPIRED = "Login expired · Please run /login";
  const SUB = { BURROW_AGENT_ID: A, BURROW_AGENT_HARNESS: "claude_code" };
  type Answer = boolean | null;

  /** A host whose clock, agent, pane and Claude Code's answers are the test's. */
  const rig = (o: { env?: Record<string, string>; pane?: string | null; says?: Answer } = {}) => {
    const w = {
      pane: (o.pane === undefined ? GOOD_TURN : o.pane) as string | null,
      says: (o.says === undefined ? true : o.says) as Answer,
      /** Answers for the next asks, before `says`. */
      next: [] as (Answer | Promise<Answer>)[],
      state: "running" as "running" | "starting" | "stopped" | "needs_login",
      launch: "launch-1",
      now: 1_000_000,
      /** Runs once, inside the next wait between two asks. */
      pause: null as (() => Promise<void>) | null,
      asks: [] as number[],
      reads: 0,
      statusArgvs: [] as string[][],
      pushed: [] as [string, Record<string, unknown>][],
      logs: [] as string[],
    };
    const json = (a: Answer) =>
      a === null ? { exitCode: 124, stdout: "", stderr: "" } : { exitCode: a ? 0 : 1, stdout: JSON.stringify({ loggedIn: a, authMethod: "claude.ai", email: "a@b.invalid", subscriptionType: "max" }), stderr: "" };
    const runner: Runner = {
      async run(argv) {
        if (argv.slice(-3).join(" ") !== "auth status --json") return { exitCode: 0, stdout: "", stderr: "" };
        w.asks.push(w.now);
        w.statusArgvs.push(argv);
        return json(await (w.next.length > 0 ? w.next.shift()! : w.says));
      },
    };
    const secrets = new SecretRegistry();
    const log = (l: string) => void w.logs.push(l);
    const watch: WatchDeps = {
      agents: () => [A],
      observe: async (_deps, id, launch) => {
        launch?.(w.launch);
        return { agent_id: id, detail: null, files_applied: null, state: w.state, ...(w.state === "needs_login" ? { detail: "method", login: { step: "method" } } : {}) };
      },
      now: () => w.now,
      sleep: async (ms) => {
        w.now += ms;
        const during = w.pause;
        w.pause = null;
        await during?.();
      },
    };
    const auth: AuthDeps = {
      readEnv: () => o.env ?? SUB,
      fetch: async () => ({ status: 401 }),
      readPane: async () => (w.reads++, w.pane),
    };
    const make = () =>
      new Host(
        { runner, secrets, runnerCommand: ["x"], log },
        { push: async (e, p) => (w.pushed.push([e, p]), "ok") },
        "contained",
        auth,
        false,
        null,
        { startAgent: async () => {} },
        undefined,
        undefined,
        watch,
      );
    const h = { w, host: make(), daemonRestart: () => void (h.host = make()), settle, tick, state, run };
    /** Background asks finish: everything in the rig resolves without a timer. */
    async function settle() {
      for (let i = 0; i < 60; i++) await Promise.resolve();
    }
    /** One watch pass, `ms` later. */
    async function tick(ms = 5_000) {
      w.now += ms;
      await h.host.watch();
      await settle();
    }
    async function run(ms: number) {
      for (let t = 0; t < ms; t += 5_000) await tick();
    }
    async function state() {
      const x = await h.host.observe(A);
      return x.detail === null ? x.state : `${x.state} ${x.detail}`;
    }
    return h;
  };
  const start = { agent_id: A, runtime_id: "ada-native-1a2b3c4d", runtime_token: "t".repeat(43), harness: "claude_code", core_url: "http://core.invalid", env: {} };

  // --- the evidence

  test("the ticket's screen is evidence, by its failed turn", () => {
    expect(TICKET).toMatch(/\/login\n {52}Not logged in · run \/login\n─+\n❯ \n─+\n/);
    expect(paneSignInEvidence(TICKET)).toBe(EXPIRED);
  });

  test("the mark directly above the box is evidence", () => {
    expect(paneAuthFailure(MARK_ONLY)).toBeNull();
    expect(paneSignInEvidence(MARK_ONLY)).toBe("signed-out mark");
    expect(paneSignInEvidence(MARK_ONLY.replace("run /login", "Run /login"))).toBe("signed-out mark");
    // Not alone on its line: somebody's text.
    expect(paneSignInEvidence(MARK_ONLY.replace(/ {52}Not/, "  it says Not"))).toBeNull();
  });

  test("the mark below the box and on the footer line is evidence", () => {
    expect(paneSignInEvidence(fixture("mark-below-box-2.1.354.80.txt"))).toBe("signed-out mark");
    expect(paneSignInEvidence(fixture("mark-on-footer-line-2.1.354.80.txt"))).toBe("signed-out mark");
  });

  test("a reply ending in the mark is not evidence", () => {
    // A blank line keeps every reply apart from the box, also with no done line drawn.
    const reply = MARK_ONLY.replace(/( {52}Not logged in · run \/login)\n/, "● x\n\n$1\n\n");
    expect(paneSignInEvidence(reply)).toBeNull();
  });

  test("the words unsent in the input box, and an old error above a good turn, are not evidence", () => {
    expect(UNSENT).toContain(`❯ ${EXPIRED}`);
    expect(paneSignInEvidence(UNSENT)).toBeNull();
    expect(paneSignInEvidence(GOOD_TURN)).toBeNull();
  });

  test("a pending message under an old error is not a failure", () => {
    expect(PENDING).toContain(EXPIRED);
    expect(paneAuthFailure(PENDING)).toBeNull();
    expect(paneSignInEvidence(PENDING)).toBeNull();
  });

  test("an API 401 line is not evidence", async () => {
    expect(API_401).toContain("Please run /login · API Error: 401");
    expect(paneAuthFailure(API_401)).toBeNull();
    expect(paneSignInEvidence(API_401)).toBeNull();
    const h = rig({ pane: API_401 });
    await h.run(300_000);
    expect(h.w.asks.length).toBe(2); // the two start checks only
  });

  // --- the verdict

  test("a login that expires in a session: needs_login auth_error within 20 s, and it stays", async () => {
    const h = rig();
    await h.run(300_000);
    expect(await h.state()).toBe("running");
    h.w.pane = TICKET;
    h.w.says = false;
    const failedAt = h.w.now;
    await h.tick();
    expect(await h.state()).toBe("needs_login auth_error");
    expect(h.w.now - failedAt).toBeLessThan(20_000);
    expect(h.w.pushed.at(-1)).toEqual(["agent.state", expect.objectContaining({ state: "needs_login", detail: "auth_error", login: { step: "auth_error" } })]);
    await h.run(300_000);
    expect(await h.state()).toBe("needs_login auth_error");
  });

  test("an expired login with unknown wording is found after a start", async () => {
    const h = rig({ pane: GOOD_TURN.replaceAll(EXPIRED, "Your session ended"), says: false });
    await h.run(45_000);
    expect(await h.state()).toBe("needs_login not_logged_in");
  });

  test("an expired login Claude Code has not found yet at 30 s is found at 120 s", async () => {
    const h = rig();
    h.w.next = [true];
    h.w.says = false;
    await h.run(100_000);
    expect(await h.state()).toBe("running");
    await h.run(40_000);
    expect(await h.state()).toBe("needs_login not_logged_in");
  });

  test("an agent already running when the host starts is asked", async () => {
    const h = rig();
    await h.run(300_000);
    expect(h.w.asks.length).toBe(2);
    h.daemonRestart();
    h.w.says = false;
    const from = h.w.now;
    await h.run(50_000);
    expect(h.w.asks.length).toBeGreaterThan(2);
    expect(await h.state()).toBe("needs_login not_logged_in");
    expect(h.w.now - from).toBeLessThan(60_000);
  });

  test("a restart of the unit alone schedules the start checks again, also when burrow-cli's file kept saying ready", async () => {
    const h = rig();
    await h.run(300_000);
    h.w.launch = "launch-2";
    await h.run(300_000);
    expect(h.w.asks.length).toBe(4);
  });

  test("a header that says the login expired reads auth_error; an old error further up the conversation does not", async () => {
    const header = MARK_ONLY.replace("Claude Max", "Login expired");
    const h = rig({ pane: header, says: false });
    await h.tick();
    expect(await h.state()).toBe("needs_login auth_error");
    const old = rig({ pane: GOOD_TURN, says: false });
    await old.run(45_000);
    expect(await old.state()).toBe("needs_login not_logged_in");
  });

  test("an agent never signed in reads not_logged_in", async () => {
    const h = rig({ pane: MARK_ONLY, says: false });
    await h.tick();
    expect(await h.state()).toBe("needs_login not_logged_in");
    expect(h.w.pushed.at(-1)![1]).toMatchObject({ detail: "not_logged_in", login: { step: "not_logged_in" } });
  });

  test("an agent quoting the words stays running", async () => {
    const h = rig({ pane: QUOTE });
    await h.run(600_000);
    expect(await h.state()).toBe("running");
    h.w.pane = UNSENT;
    await h.run(600_000);
    expect(await h.state()).toBe("running");
    expect(h.w.pushed.filter(([, p]) => p.state !== "running")).toEqual([]);
  });

  test("an old error redrawn after a good sign-in stays running, and is asked about at most 3 times", async () => {
    const h = rig({ pane: REDRAWN });
    expect(paneSignInEvidence(REDRAWN)).toBe(EXPIRED); // the trap: the pane alone says expired
    await h.run(1_200_000);
    expect(await h.state()).toBe("running");
    expect(h.w.pushed.filter(([, p]) => p.state !== "running")).toEqual([]);
    expect(h.w.asks.length).toBe(5); // two start checks, three for the screen
    for (let i = 1; i < h.w.asks.length; i++) expect(h.w.asks[i]! - h.w.asks[i - 1]!).toBeGreaterThanOrEqual(5_000);
  });

  test("a single false is not a verdict", async () => {
    const h = rig({ pane: TICKET });
    h.w.next = [false];
    await h.run(20_000);
    expect(h.w.asks.length).toBe(2);
    expect(h.w.asks[1]! - h.w.asks[0]!).toBe(5_000);
    expect(await h.state()).toBe("running");
    // Nor with no answer after it.
    const n = rig({ pane: TICKET, says: null });
    n.w.next = [false, null];
    await n.run(20_000);
    expect(await n.state()).toBe("running");
  });

  test("a check that times out changes nothing", async () => {
    const h = rig({ pane: TICKET, says: null });
    await h.run(300_000);
    expect(await h.state()).toBe("running");
    expect(h.w.logs.filter((l) => l.includes("no answer"))).toEqual([`agent ${A}: sign-in check: no answer (its screen shows a sign-in error)`]);
    h.w.launch = "launch-2"; // once per start, not once per host
    await h.run(300_000);
    expect(h.w.logs.filter((l) => l.includes("no answer")).length).toBe(2);
    // Held stays held.
    const held = rig({ pane: TICKET, says: false });
    await held.tick();
    held.w.says = null;
    await held.run(300_000);
    expect(await held.state()).toBe("needs_login auth_error");
  });

  test("a failed capture keeps the state", async () => {
    const h = rig({ pane: TICKET, says: false });
    await h.tick();
    h.w.pane = null;
    await h.run(120_000);
    expect(await h.state()).toBe("needs_login auth_error");
    // And a rejection that came from the pane alone.
    const p = rig({ pane: TICKET.replaceAll("Login expired", "OAuth token revoked") });
    await p.host.handleCheckAuth({ agent_id: A, ref: "r" });
    expect(await p.state()).toBe("needs_login auth_error");
    p.w.pane = null;
    await p.run(20_000);
    expect(await p.state()).toBe("needs_login auth_error");
    p.w.pane = GOOD_TURN;
    await p.tick();
    expect(await p.state()).toBe("running");
  });

  test("a renewed login clears by itself", async () => {
    const h = rig({ pane: TICKET, says: false });
    await h.tick();
    expect(await h.state()).toBe("needs_login auth_error");
    h.w.says = true; // the old screen is still there
    const from = h.w.now;
    await h.run(40_000);
    expect(await h.state()).toBe("running");
    expect(h.w.now - from).toBeLessThan(60_000);
    expect(h.w.pushed.at(-1)).toEqual(["agent.state", expect.objectContaining({ state: "running" })]);
    await h.run(300_000);
    expect(await h.state()).toBe("running");
  });

  test("a key or credits agent's pane and login are never read", async () => {
    for (const env of [
      { ANTHROPIC_API_KEY: "sk-ant-api03-x" },
      { ANTHROPIC_API_KEY: "brk_x", ANTHROPIC_BASE_URL: "http://core.invalid/llm" },
      { ANTHROPIC_AUTH_TOKEN: "brk_x", ANTHROPIC_BASE_URL: "http://core.invalid/llm" },
      { BURROW_AGENT_HARNESS: "codex" },
      { BURROW_AGENT_HARNESS: "openai_compatible" },
    ] as Record<string, string>[]) {
      const h = rig({ env: { ...SUB, ...env }, pane: `${API_401}\n${TICKET}`, says: false });
      await h.run(300_000);
      expect(await h.state()).toBe("running");
      await h.host.handleCheckAuth({ agent_id: A, ref: "r" });
      await h.run(300_000);
      expect(h.w.reads).toBe(0);
      expect(h.w.asks).toEqual([]);
      expect(h.w.logs.join("\n")).not.toContain("sign-in check");
    }
  });

  test("an agent burrow-cli already reports as needs_login keeps that report, and is not asked", async () => {
    const h = rig({ pane: MARK_ONLY, says: false });
    h.w.state = "needs_login";
    await h.run(300_000);
    expect(await h.state()).toBe("needs_login method");
    expect(h.w.asks).toEqual([]);
  });

  test("a hanging check delays no start, runs once, and its late answer is dropped", async () => {
    const h = rig({ pane: TICKET });
    let answer: (a: Answer) => void = () => {};
    h.w.next = [new Promise<Answer>((r) => (answer = r))];
    await h.run(60_000);
    expect(h.w.asks.length).toBe(1);
    await h.host.handleStart({ ...start });
    expect(h.w.pushed.some(([, p]) => p.state === "starting")).toBe(true);
    h.w.says = true;
    answer(false);
    await h.settle();
    expect(await h.state()).toBe("running");
    expect(h.w.asks.length).toBe(1);
    // Whatever it says: nothing is concluded from it, and nothing logged.
    const late = rig({ pane: TICKET });
    late.w.next = [new Promise<Answer>((r) => (answer = r))];
    await late.run(60_000);
    await late.host.handleStart({ ...start });
    answer(true);
    await late.settle();
    expect(late.w.asks.length).toBe(1);
    expect(late.w.logs.filter((l) => l.includes("sign-in check"))).toEqual([]);
  });

  test("a late second ask is not made once the agent was started again", async () => {
    const h = rig({ pane: TICKET, says: false });
    // The start arrives during the 5 s between the two asks.
    h.w.pause = () => h.host.handleStart({ ...start });
    await h.tick();
    expect(h.w.asks.length).toBe(1);
    expect(await h.state()).toBe("running");
  });

  // --- check_auth

  test("check_auth: signed out is rejected, whatever the pane says, and then reported", async () => {
    const h = rig({ says: false });
    await h.host.handleCheckAuth({ agent_id: A, ref: "r1" });
    await h.settle();
    expect(h.w.pushed.find(([e]) => e === "agent.auth")![1]).toEqual({ ref: "r1", agent_id: A, result: "rejected" });
    expect(await h.state()).toBe("needs_login not_logged_in");
  });

  test("check_auth: signed in settles an expired-login error, not a revoked token, unless it is the one drawn again at this launch", async () => {
    const result = async (h: ReturnType<typeof rig>) => {
      await h.host.handleCheckAuth({ agent_id: A, ref: "r" });
      return h.w.pushed.filter(([e]) => e === "agent.auth").at(-1)![1].result;
    };
    expect(await result(rig({ pane: TICKET }))).toBe("unknown");
    const revoked = REDRAWN.replaceAll("Login expired", "OAuth token revoked");
    expect(await result(rig({ pane: revoked }))).toBe("rejected");
    const again = rig({ pane: revoked });
    await again.run(60_000);
    expect(await result(again)).toBe("unknown");
    // The same error under a newer message is a new failure.
    again.w.pane = TICKET.replaceAll("Login expired", "OAuth token revoked");
    expect(await result(again)).toBe("rejected");
  });

  test("check_auth answers before core's 10 s are over", () => {
    expect(CHECK_AUTH_WAIT_MS).toBeLessThan(10_000);
  });

  test("the log says the answer and why it asked, never a pane line, an account or JSON", async () => {
    const h = rig({ pane: TICKET, says: false });
    await h.tick();
    h.w.says = true;
    await h.run(40_000);
    expect(h.w.logs).toEqual([
      `agent ${A}: sign-in check: signed out (its screen shows a sign-in error)`,
      `agent ${A}: sign-in check: signed in (after a start)`,
      `agent ${A}: sign-in check: signed in (its screen shows a sign-in error)`,
    ]);
  });

  // --- the command

  test("the status command is time limited, has no network and a clean environment", async () => {
    const h = rig({ pane: TICKET });
    await h.tick();
    const argv = h.w.statusArgvs[0]!;
    expect(argv.slice(0, 3)).toEqual(["timeout", "--kill-after=2", "10"]);
    expect(argv).toEqual(asAgentOffline(A, homeDir(A), ["claude", "auth", "status", "--json"]));
    const at = argv.indexOf(BLOCKER[2]!);
    expect(argv.slice(at - 2, at + 1)).toEqual(BLOCKER);
    // The blocker starts with nothing of the daemon's or the agent's, then the command with the agent's.
    expect(argv.slice(3, at - 2)).toEqual(["runuser", "-u", userName(A), "--", "env", "-i", "PATH=/usr/local/bin:/usr/bin:/bin"]);
    expect(argv.slice(at + 1, at + 4)).toEqual(["/usr/bin/env", "-i", `HOME=${homeDir(A)}`]);
  });

  test("a logout keeps its network; the status after it has none; the status after a sign-in is as it was", async () => {
    const argvs: string[][] = [];
    const runner: Runner = { run: async (argv) => (argvs.push(argv), { exitCode: 1, stdout: '{"loggedIn":false}', stderr: "" }) };
    const login = new ClaudeLogin({ spawn: () => { throw new Error("unused"); }, runner, secrets: new SecretRegistry(), log: () => {} });
    expect(await login.logout(A)).toEqual({ result: "ok" });
    expect(argvs).toEqual([asAgent(A, homeDir(A), ["claude", "auth", "logout"]), asAgentOffline(A, homeDir(A), ["claude", "auth", "status", "--json"])]);
    argvs.length = 0;
    await login.status(A);
    expect(argvs).toEqual([asAgent(A, homeDir(A), ["claude", "auth", "status", "--json"])]);
  });

  test("no answer when the block could not be set up, even with JSON on stdout, or when a program is missing", async () => {
    const said = (exitCode: number) => new ClaudeLogin({ spawn: () => { throw new Error("unused"); }, runner: { run: async () => ({ exitCode, stdout: '{"loggedIn":false}', stderr: "" }) }, secrets: new SecretRegistry(), log: () => {} });
    expect((await said(1).statusOffline(A))?.loggedIn).toBe(false);
    for (const code of [NONET_FAILED, 124, 127, 137]) expect(await said(code).statusOffline(A)).toBeNull();
    const gone = new ClaudeLogin({ spawn: () => { throw new Error("unused"); }, runner: { run: async () => { throw new Error("ENOENT"); } }, secrets: new SecretRegistry(), log: () => {} });
    expect(await gone.statusOffline(A)).toBeNull();
  });

  test("nonet.ts is beside main.ts, in the one folder the image copies whole", () => {
    expect(BLOCKER).toEqual([process.execPath, "run", resolve(import.meta.dir, "../src/nonet.ts")]);
    expect(existsSync(BLOCKER[2]!)).toBe(true);
    expect(readFileSync(resolve(import.meta.dir, "../Dockerfile"), "utf8")).toMatch(/^COPY src \.\/src$/m);
  });
});

describe("the network block itself (nonet.ts, task 01a29d2c)", () => {
  const NONET = resolve(import.meta.dir, "../src/nonet.ts");
  const at = (name: string) => resolve(import.meta.dir, "fixtures", name);
  const spawn = async (argv: string[], opts: { timeout?: number } = {}) => {
    const p = Bun.spawn(argv, { stdout: "pipe", stderr: "pipe", stdin: "ignore", ...opts });
    const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()]);
    return { out: out.trim(), err: err.trim(), code: await p.exited, signal: p.signalCode };
  };
  const EACCES = 13;

  /** The filter as the kernel runs it: does this call pass? */
  const allows = (filter: Buffer, arch: number, nr: number): boolean => {
    let acc = 0;
    for (let i = 0; ; i++) {
      const code = filter.readUInt16LE(i * 8);
      const k = filter.readUInt32LE(i * 8 + 4);
      const jump = (yes: boolean) => (i += filter.readUInt8(i * 8 + (yes ? 2 : 3)));
      if (code === 0x20) acc = k === 4 ? arch : nr;
      else if (code === 0x15) jump(acc === k);
      else if (code === 0x35) jump(acc >= k);
      else if (code === 0x06) return k === 0x7fff0000;
      else throw new Error(`unexpected instruction ${code}`);
    }
  };

  test("x86-64 and arm64: every way to a connection is refused, by that machine's own numbers", () => {
    // From the kernel's syscall tables (arch/x86/entry/syscalls/syscall_64.tbl, include/uapi/asm-generic/unistd.h).
    const numbers = { x64: { arch: 0xc000003e, refused: [41, 42, 53, 425, 426, 427], used: [0, 1, 9, 59, 231, 257] }, arm64: { arch: 0xc00000b7, refused: [198, 199, 203, 425, 426, 427], used: [41, 42, 53, 63, 64, 221] } };
    expect(Object.keys(MACHINES).sort()).toEqual(Object.keys(numbers).sort());
    for (const [machine, { arch, refused, used }] of Object.entries(numbers)) {
      const f = filterFor(machine)!;
      for (const nr of refused) expect([machine, nr, allows(f, arch, nr)]).toEqual([machine, nr, false]);
      for (const nr of used) expect([machine, nr, allows(f, arch, nr)]).toEqual([machine, nr, true]);
      for (const nr of [...used, ...refused]) {
        expect(allows(f, 0x40000003, nr)).toBe(false); // i386
        expect(allows(f, 0x40000028, nr)).toBe(false); // 32-bit arm
        expect(allows(f, arch, 0x40000000 | nr)).toBe(false); // x32
      }
    }
  });

  test("a machine it does not know gets no filter", () => {
    for (const arch of ["ia32", "arm", "riscv64", "toString", ""]) expect(filterFor(arch)).toBeNull();
  });

  // The kernel's own answer. CI and the images run Linux; a Mac cannot.
  const linux = test.skipIf(process.platform !== "linux");
  const nr = MACHINES[process.arch] ?? MACHINES.x64!;
  const calls = [`socket,${nr.socket},2,1,0`, `unix,${nr.socket},1,1,0`, `socketpair,${nr.socketpair},1,1,0`, `connect,${nr.connect},-1,0,0`, "io_uring_setup,425,0,0", "io_uring_enter,426,-1,0", "io_uring_register,427,-1,0"];
  const probe = [process.execPath, "run", at("nonet-probe.ts")];

  linux("the kernel refuses every one of those calls with the filter, and none without it", async () => {
    const plain = JSON.parse((await spawn([...probe, ...calls])).out) as Record<string, number>;
    expect(plain.socket).toBe(0);
    expect(plain.unix).toBe(0);
    expect(Object.values(plain)).not.toContain(EACCES);
    const shut = JSON.parse((await spawn([process.execPath, "run", NONET, ...probe, ...calls])).out) as Record<string, number>;
    expect(shut).toEqual(Object.fromEntries(Object.keys(plain).map((k) => [k, EACCES])));
  });

  linux("a program it starts cannot get out either: the same connection is made without the filter", async () => {
    const server = Bun.listen({ hostname: "127.0.0.1", port: 0, socket: { data() {} } });
    try {
      const js = `const s=require("node:net").connect(${server.port},"127.0.0.1");s.on("connect",()=>{console.log("connected");process.exit(0)});s.on("error",e=>{console.log(e.code);process.exit(0)})`;
      const child = ["/bin/sh", "-c", 'exec "$@"', "sh", process.execPath, "-e", js];
      expect((await spawn(child)).out).toBe("connected");
      expect((await spawn([process.execPath, "run", NONET, ...child])).out).toBe("EACCES");
    } finally {
      server.stop(true);
    }
  });

  linux.skipIf(process.arch !== "x64")("on x86-64 the 32-bit ways in are refused: x32 numbers, and an i386 program", async () => {
    const x32 = [`x32,${0x40000000 + 41},2,1,0`];
    expect(JSON.parse((await spawn([...probe, ...x32])).out).x32).not.toBe(EACCES);
    expect(JSON.parse((await spawn([process.execPath, "run", NONET, ...probe, ...x32])).out).x32).toBe(EACCES);

    // A 32-bit program: socket(AF_INET, SOCK_STREAM) by i386's own number 359, then exit 42 if it got one, 7 if not.
    const code = Buffer.from("b867010000bb02000000b90100000031d2cd8085c0780cb801000000bb2a000000cd80b801000000bb07000000cd80f4", "hex");
    const elf = Buffer.alloc(84 + code.length);
    Buffer.from("7f454c4601010100", "hex").copy(elf);
    const u32 = (offset: number, ...v: number[]) => v.forEach((x, i) => elf.writeUInt32LE(x, offset + i * 4));
    elf.writeUInt16LE(2, 16); // ET_EXEC
    elf.writeUInt16LE(3, 18); // EM_386
    u32(20, 1, 0x08048054, 52, 0, 0); // version, entry, program headers
    elf.writeUInt16LE(52, 40);
    elf.writeUInt16LE(32, 42);
    elf.writeUInt16LE(1, 44);
    u32(52, 1, 0, 0x08048000, 0x08048000, elf.length, elf.length, 5, 0x1000); // PT_LOAD, r-x
    code.copy(elf, 84);
    const dir = mkdtempSync(join(tmpdir(), "nonet-i386-"));
    try {
      const file = join(dir, "i386");
      writeFileSync(file, elf);
      chmodSync(file, 0o755);
      expect((await spawn([file])).code).toBe(42);
      const shut = await spawn([process.execPath, "run", NONET, file]);
      expect(shut.code).not.toBe(42);
      expect(shut.signal).toBe("SIGSEGV"); // even its exit was refused
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  linux("no open connection is passed in: only stdin, stdout and stderr are open", async () => {
    // bun closes what it inherits by itself, so the file is opened inside the process: a copy a program would get.
    expect((await spawn([process.execPath, "run", at("nonet-open-file.ts"), "plain"])).out).toBe("open");
    expect((await spawn([process.execPath, "run", at("nonet-open-file.ts")])).out.split("\n")).toEqual(["0", "1", "2", "3"]);
    // And through the command line: fd 9 stands for a connection the caller left open; ls opens one more.
    const fds = async (...via: string[]) => (await spawn(["/bin/bash", "-c", 'exec 9</dev/null; exec "$@"', "bash", ...via, "/bin/ls", "/proc/self/fd"])).out.split("\n");
    expect(await fds()).toContain("9");
    expect(await fds(process.execPath, "run", NONET)).toEqual(["0", "1", "2", "3"]);
  });

  linux("it becomes the program: arguments, environment, output and exit code pass through", async () => {
    const r = await spawn([process.execPath, "run", NONET, "/usr/bin/env", "-i", "A=b c", "/bin/sh", "-c", 'echo "$A" "$1"; exit 7', "sh", "ü 1"]);
    expect(r).toMatchObject({ out: "b c ü 1", code: 7 });
  });

  linux("it fails closed: a refused filter, a missing program or a relative one starts nothing", async () => {
    const dir = mkdtempSync(join(tmpdir(), "nonet-closed-"));
    try {
      const marker = join(dir, "started");
      const bad = await spawn([process.execPath, "run", at("nonet-bad-filter.ts"), "/usr/bin/touch", marker]);
      expect(bad).toMatchObject({ out: "the filter was refused", code: NONET_FAILED });
      expect(existsSync(marker)).toBe(false);
      for (const argv of [["/nope/claude"], ["touch", marker], []]) {
        const r = await spawn([process.execPath, "run", NONET, ...argv]);
        expect(r.code).toBe(NONET_FAILED);
        expect(r.err).toStartWith("nonet: not started: ");
      }
      expect(existsSync(marker)).toBe(false);
      // POSITIVE CONTROL: with its own filter the same program runs.
      expect((await spawn([process.execPath, "run", NONET, "/usr/bin/touch", marker])).code).toBe(0);
      expect(existsSync(marker)).toBe(true);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
