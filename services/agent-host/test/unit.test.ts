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
  toolsStateFile,
} from "../src/ids.ts";
import { loginScreenStatus, observe, observePi, overlayTools, parseShow, parseStart, renderEnvFile, restartUnit, startUnit } from "../src/agents.ts";
import { WAIT_LOG_CHECK_MS, WaitLog, readToolsState, waitForBurrow, writeToolsState, type ToolsState, type ToolsStateFile } from "../src/burrow_ready.ts";
import { LOOK_AFTER_MS, QUIET_MS, descendants, onlyKnown, unreadBytes, type Channel, type LookIo, type Proc } from "../src/second_look.ts";
import { PACKAGED_RUNNER, dropIn, templateUnit } from "../src/units.ts";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { PhoenixChannel, agentHostUrl, backoffMs, type SocketLike } from "../src/phoenix.ts";
import { writeRelayConfig } from "../src/codex_login.ts";
import { CODEX_BRIDGE, alive, runAgent, runHarness, type ClaudeRunnerIo } from "../src/runner.ts";
import { KNOWN_MODELS, KNOWN_MODELS_VERSION, MANAGED_SETTINGS, loggable, modelArgs, readSettingsFiles, type SettingsFile } from "../src/claude_model.ts";
import { READ_SCRIPT, detectDrift, isFileKey, parseFiles, redactForRead, sha256Hex, writeAgentFiles } from "../src/files.ts";
import type { Runner } from "../src/exec.ts";
import { LOGIN_MARKERS, captureArgv, redactPane, scrubLine } from "../src/pane.ts";
import { Host, subscriptionClaude, withAuth, type AuthDeps } from "../src/host.ts";
import { BUILD_TREE_PATH, readBuildTree } from "../src/build.ts";
import { carriesReplyRule, FALLBACK, HEADER, loadBurrowConventions, renderUserMemory, userMemoryPath, writeUserMemory } from "../src/conventions.ts";
import { ensureAgentUser } from "../src/users.ts";
import { homeDir } from "../src/ids.ts";
import { PANE_AUTH_ERRORS, checkApiKey, paneAuthFailure, parseEnvFile, type Fetch } from "../src/auth.ts";
import { writeConventions } from "../src/agents.ts";
import { chmodSync, mkdtempSync, mkdirSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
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
    expect(h.logs).toEqual([`agent ${A}: sign-in check: rejected (Login expired · Please run /login)`]);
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

/* ------------------------------------------------------------------------- */
/* Burrow's tools at a start (core task 01a29e5b)                             */
/* ------------------------------------------------------------------------- */

/** A temp dir with stand-ins for the programs the runner starts; each call is a line in `calls`. */
function fakeBin(tools: Record<string, string>) {
  const dir = mkdtempSync(join(tmpdir(), "burrow-ready-"));
  const calls = join(dir, "calls");
  writeFileSync(calls, "");
  for (const name of ["burrow", "codex", "tmux", "claude"]) {
    writeFileSync(join(dir, name), `#!/bin/sh\necho "${name} $*" >> ${calls}\n${tools[name] ?? "exit 0"}\n`);
    chmodSync(join(dir, name), 0o755);
  }
  return { dir, calls: () => readFileSync(calls, "utf8").split("\n").filter((l) => l !== "") };
}

/** The real runner.ts as a child, as the unit starts it. Its state files land under /home/agent-..., so root only (CI's container). */
function startRunner(harness: string, bin: string) {
  const work = join(bin, "work");
  mkdirSync(work, { recursive: true });
  return Bun.spawn([process.execPath, "run", resolve(import.meta.dir, "../src/runner.ts")], {
    cwd: work,
    env: { PATH: `${bin}:/usr/bin:/bin`, HOME: join(bin, "home"), BURROW_AGENT_ID: A, BURROW_AGENT_HARNESS: harness },
    stdin: "ignore",
    stdout: "ignore",
    stderr: "pipe",
  });
}

async function until(what: () => boolean, ms = 8_000): Promise<void> {
  for (const end = Date.now() + ms; !what(); await Bun.sleep(20)) if (Date.now() > end) throw new Error("timed out");
}

const engineCalls = (calls: string[]) => calls.filter((c) => !c.startsWith("burrow tools-ready") && !c.startsWith("tmux kill-server"));

describe("no engine starts before Burrow answers (core task 01a29e5b)", () => {
  // Each harness's first own step, after the wait: a pi agent with no endpoint writes config_invalid.
  const first: Record<string, (bin: ReturnType<typeof fakeBin>) => boolean> = {
    claude_code: (b) => b.calls().some((c) => c.startsWith("burrow claude ")),
    codex: (b) => b.calls().some((c) => c.startsWith("codex login status")),
    openai_compatible: (b) => existsSync(join(b.dir, "work/.burrow-pi/status.json")),
  };
  for (const harness of Object.keys(first)) {
    test(`no engine starts before Burrow answers: ${harness}`, async () => {
      const b = fakeBin({ burrow: `case "$1" in tools-ready) while [ ! -e "$(dirname "$0")/up" ]; do sleep 0.05; done; echo '{"state":"ready","tools":3}';; esac` });
      const child = startRunner(harness, b.dir);
      try {
        await until(() => b.calls().includes("burrow tools-ready --wait"));
        await Bun.sleep(700);
        expect(engineCalls(b.calls())).toEqual([]);
        expect(first[harness]!(b)).toBe(false);
        expect(readToolsState(toolsStateFile(A))?.state).toBe("waiting");
        writeFileSync(join(b.dir, "up"), "");
        await until(() => first[harness]!(b));
        // `burrow pi` and nothing else writes it from here on.
        expect(readToolsState(toolsStateFile(A))).toBeNull();
        expect(b.calls()[0]).toBe("burrow tools-ready --wait");
      } finally {
        child.kill();
        await child.exited;
        rmSync(b.dir, { recursive: true, force: true });
        rmSync(homeDir(A), { recursive: true, force: true });
      }
    }, 20_000);
  }

  test("stop ends the wait at once", async () => {
    const b = fakeBin({ burrow: "exec sleep 60" });
    const child = startRunner("claude_code", b.dir);
    try {
      await until(() => b.calls().length > 0 && readToolsState(toolsStateFile(A)) !== null);
      const t0 = Date.now();
      child.kill("SIGTERM");
      expect(await child.exited).toBe(0);
      expect(Date.now() - t0).toBeLessThan(2_000);
      expect(readToolsState(toolsStateFile(A))).toBeNull();
      expect(engineCalls(b.calls())).toEqual([]);
    } finally {
      rmSync(b.dir, { recursive: true, force: true });
      rmSync(homeDir(A), { recursive: true, force: true });
    }
  }, 20_000);

  /** Only the exact verb has the wanted answer; anything else that is asked "works". */
  function readyIo(exitCode: number, stdout = "") {
    const states: (ToolsState | null)[] = [];
    const logs: string[] = [];
    const io = {
      spawn: async (argv: string[]) => (argv.join(" ") === "burrow tools-ready --wait" ? { exitCode, stdout } : { exitCode: 0, stdout: "{}" }),
      writeState: (s: ToolsState | null) => void states.push(s),
      log: (l: string) => void logs.push(l),
    };
    const started: string[] = [];
    const engine = (name: string) => async () => (started.push(name), 0);
    return { io, states, logs, started, engines: { pi: engine("pi"), codex: engine("codex"), claude: engine("claude") } };
  }

  test("a refused token ends the start and says why", async () => {
    const r = readyIo(3, '{"state":"refused"}');
    for (const harness of ["claude_code", "codex", "openai_compatible"]) expect(await runHarness(harness, r.io, r.engines)).toBe(1);
    expect(r.started).toEqual([]);
    expect(r.states).toEqual(["waiting", "refused", "waiting", "refused", "waiting", "refused"]);
    expect(r.logs[0]).toBe("Burrow refuses this agent's token; not starting");
    const refused: ToolsStateFile = { state: "refused", since: "2026-01-01T00:00:00Z" };
    for (const active of ["active", "activating", "failed"]) {
      const unit = { active, sub: "" };
      expect(overlayTools(observe(A, unit, { state: "ready" }), unit, refused)).toMatchObject({ state: "crashed", detail: "token_refused" });
    }
  });

  test("an older burrow-cli starts as before", async () => {
    const r = readyIo(2);
    for (const harness of ["claude_code", "codex", "openai_compatible"]) expect(await runHarness(harness, r.io, r.engines)).toBe(0);
    expect(r.started).toEqual(["claude", "codex", "pi"]);
    expect(r.states.at(-1)).toBeNull();
    expect(await waitForBurrow(r.io)).toEqual({ start: true, listedAt: undefined });
  });

  test("the listing before the start is told apart: a value, never, and a core that does not say", async () => {
    expect(await waitForBurrow(readyIo(0, '{"state":"ready","tools":3,"listed_at":"v1"}').io)).toEqual({ start: true, listedAt: "v1" });
    expect(await waitForBurrow(readyIo(0, '{"state":"ready","tools":3,"listed_at":null}').io)).toEqual({ start: true, listedAt: null });
    expect(await waitForBurrow(readyIo(0, '{"state":"ready","tools":3}').io)).toEqual({ start: true, listedAt: undefined });
  });

  test("the state file: 0600, since kept while the state stays, a plain file only", () => {
    const dir = mkdtempSync(join(tmpdir(), "tools-state-"));
    const file = join(dir, "a/b/suite-agent.burrow-tools.json");
    writeToolsState(file, null);
    writeToolsState(file, "waiting", new Date(1000));
    writeToolsState(file, "waiting", new Date(2000));
    expect(readToolsState(file)).toEqual({ state: "waiting", since: new Date(1000).toISOString() });
    expect(statSync(file).mode & 0o777).toBe(0o600);
    writeToolsState(file, "missing", new Date(3000));
    expect(readToolsState(file)).toEqual({ state: "missing", since: new Date(3000).toISOString() });
    symlinkSync(file, join(dir, "link"));
    expect(readToolsState(join(dir, "link"))).toBeNull();
    writeFileSync(file, '{"state":"else","since":"x"}');
    expect(readToolsState(file)).toBeNull();
    rmSync(dir, { recursive: true, force: true });
  });
});

describe("what core sees of it", () => {
  const since = "2026-01-01T00:00:00Z";
  const up = { active: "active", sub: "running" };

  test("an old ready status does not read as running while waiting", () => {
    const waiting: ToolsStateFile = { state: "waiting", since };
    for (const old of [observe(A, up, { state: "ready" }), observe(A, up, { state: "stuck" }), observePi(A, up, { state: "ok" })]) {
      expect(overlayTools(old, up, waiting)).toEqual({ agent_id: A, state: "starting", detail: "waiting_for_burrow", files_applied: null });
    }
    // The file a crash left behind says nothing about a unit that is not up.
    for (const unit of [{ active: "inactive", sub: "dead" }, { active: "failed", sub: "failed" }]) {
      const o = observe(A, unit, { state: "ready" });
      expect(overlayTools(o, unit, waiting)).toEqual(o);
    }
  });

  test("missing tools show on a running agent with nothing else to say, and nowhere else", () => {
    const missing: ToolsStateFile = { state: "missing", since };
    expect(overlayTools(observe(A, up, { state: "ready" }), up, missing)).toMatchObject({ state: "running", detail: "burrow_tools_missing" });
    expect(overlayTools(observePi(A, up, { state: "ok" }), up, missing)).toMatchObject({ state: "running", detail: "burrow_tools_missing" });
    const login = observe(A, up, { state: "needs_login", login: { step: "browser" } });
    expect(overlayTools(login, up, missing)).toEqual(login);
    const unreachable = observePi(A, up, { state: "endpoint_unreachable" });
    expect(overlayTools(unreachable, up, missing)).toEqual(unreachable);
    const stopped = { active: "inactive", sub: "dead" };
    for (const state of ["waiting", "refused", "missing"] as const) {
      expect(overlayTools(observe(A, stopped, { state: "ready" }), stopped, { state, since }).state).toBe("stopped");
    }
  });

  test("two minutes of waiting are logged without a connection to core", async () => {
    const logs: string[] = [];
    let state: ToolsStateFile | null = { state: "waiting", since: new Date(0).toISOString() };
    let active = true;
    const log = new WaitLog({ agents: () => [A, B], state: (id) => (id === A ? state : null), active: async () => active, log: (l) => void logs.push(l) });
    for (let t = 0; t <= 23 * 60_000; t += WAIT_LOG_CHECK_MS) await log.check(t);
    expect(logs).toEqual([2, 12, 22].map((n) => `agent ${A}: waiting for Burrow for ${n} minutes`));
    state = null;
    await log.check(24 * 60_000);
    await log.check(25 * 60_000);
    expect(logs.slice(3)).toEqual([`agent ${A}: no longer waiting for Burrow, after 24 minutes`]);
    // A stopped agent's leftover file is not an agent waiting.
    state = { state: "waiting", since: new Date(0).toISOString() };
    active = false;
    await log.check(60 * 60_000);
    expect(logs).toHaveLength(4);
    // main.ts runs it on its own timer, outside the one that needs the join.
    const main = readFileSync(resolve(import.meta.dir, "../src/main.ts"), "utf8");
    const timers = main.split("setInterval(").slice(1);
    const own = timers.filter((t) => t.includes("waitLog.check("));
    expect(own).toHaveLength(1);
    expect(own[0]).toContain("WAIT_LOG_CHECK_MS");
    expect(own[0]!.slice(0, own[0]!.indexOf("WAIT_LOG_CHECK_MS"))).not.toContain("isJoined");
  });
});

/**
 * One Claude agent in virtual time: the pane, its processes, its channel
 * server and core. `at` changes it as time passes; a sleep is where it does.
 */
function world(change: { at?: (t: number, w: World) => void } = {}) {
  const w = {
    now: 0,
    launches: 0,
    launchedAt: 0,
    ended: 0,
    waits: 0,
    baseline: null as string | null | undefined,
    core: { ready: true, listed: null as string | null | undefined },
    pane: "ready",
    screen: (_t: number) => "idle",
    processes: [{ id: "10:1", shell: false }, { id: "11:1", shell: false }] as Proc[] | null,
    channel: { stopped: false, unread: false as boolean | null, killed: 0, present: true },
    states: [] as (ToolsState | null)[],
    asks: 0,
    logs: [] as string[],
    stop: false,
    /** Every launch: does this Claude list the tools? */
    lists: (_launch: number) => false,
  };
  const pass = async (ms: number) => {
    for (const end = w.now + ms; w.now < end; ) {
      w.now += Math.min(500, end - w.now);
      change.at?.(w.now, w);
    }
  };
  const answer = () => ({ ready: w.core.ready, refused: false, listedAt: w.core.ready ? w.core.listed : undefined });
  const look: LookIo = {
    ask: async () => (w.asks++, answer()),
    paneState: async () => w.pane,
    capture: async () => w.screen(w.now),
    processes: () => w.processes,
    channel: (): Channel | null =>
      w.channel.present
        ? {
            stop: () => (w.channel.stopped = true),
            resume: () => void (w.channel.stopped = false),
            unread: () => w.channel.unread,
            kill: () => void w.channel.killed++,
          }
        : null,
    endSession: async () => void w.ended++,
    writeState: (s) => void w.states.push(s),
    now: () => w.now,
    sleep: pass,
    log: (l) => void w.logs.push(l),
  };
  const io: ClaudeRunnerIo = {
    async spawn(argv) {
      if (argv[1] === "claude") {
        w.launches++;
        w.launchedAt = w.now;
        w.channel.stopped = false;
        if (w.core.ready && w.lists(w.launches)) w.core.listed = `listed-${w.launches}`;
      }
      return { exitCode: 0, stdout: "" };
    },
    sleep: pass,
    log: (l) => void w.logs.push(l),
    stopping: () => w.stop,
    modelInputs: () => ({ env: {}, files: [] }),
  };
  /** Run the agent for `ms` of its time. */
  const run = async (ms: number) => {
    const inner = change.at;
    change.at = (t, x) => {
      inner?.(t, x);
      if (t >= ms) x.stop = true;
    };
    const wait = async () => (w.waits++, { start: true as const, listedAt: w.core.listed });
    return await runAgent(io, "suite-agent", undefined, { listedAt: w.baseline, look, wait });
  };
  return Object.assign(w, { run });
}
type World = Omit<ReturnType<typeof world>, "run">;

const MINUTE = 60_000;

describe("one more look after a Claude start (core task 01a29e5b)", () => {
  test("an engine that listed its tools is never looked at again", async () => {
    const w = world();
    w.lists = () => true;
    await w.run(30 * MINUTE);
    expect([w.asks, w.launches, w.ended, w.states]).toEqual([1, 1, 0, [null]]);
  });

  test("a normal agent stays up when core restarts", async () => {
    const w = world({
      at: (t, x) => {
        x.core.ready = t < 5 * MINUTE || t > 7 * MINUTE;
        // A core that comes back without its memory of the listing.
        if (t > 7 * MINUTE) x.core.listed = null;
      },
    });
    w.lists = () => true;
    await w.run(30 * MINUTE);
    expect([w.launches, w.ended]).toEqual([1, 0]);
    expect(w.states).not.toContain("missing");
  });

  test("core gone at the start: one restart, then tools", async () => {
    const w = world({ at: (t, x) => void (x.core.ready = t > 4 * MINUTE) });
    w.core.ready = false;
    w.lists = (launch) => launch === 2;
    await w.run(30 * MINUTE);
    expect([w.launches, w.ended, w.waits, w.channel.killed]).toEqual([2, 1, 1, 1]);
    expect(w.states).toEqual(["missing", null]);
    // Not before Burrow has answered for LOOK_AFTER_MS, and the screen has stood still for QUIET_MS.
    expect(w.launchedAt).toBeGreaterThanOrEqual(4 * MINUTE + LOOK_AFTER_MS + QUIET_MS);
    expect(w.launchedAt).toBeLessThan(6 * MINUTE);
  });

  test("an older core restarts nobody", async () => {
    // One that never said, and one that stopped saying (core went back to an older version).
    for (const baseline of [undefined, null, "listed-0"]) {
      const w = world();
      w.baseline = baseline;
      w.core.listed = undefined;
      await w.run(30 * MINUTE);
      expect([w.launches, w.ended]).toEqual([1, 0]);
      expect(w.states).not.toContain("missing");
      expect(w.asks).toBeLessThanOrEqual(1);
    }
  });

  test("still missing after one restart: no second one", async () => {
    const w = world();
    await w.run(3 * 60 * MINUTE);
    expect([w.launches, w.ended]).toEqual([2, 1]);
    expect(w.states).toEqual(["missing", "missing"]);
    // About one question a minute from then on, and one line for it.
    expect(w.asks).toBeLessThan(200);
    expect(w.logs.filter((l) => l.includes("not restarting it again"))).toHaveLength(1);
    // The file goes when the tools are listed after all.
    const late = world({ at: (t, x) => void (t > 60 * MINUTE && (x.core.listed = "late")) });
    await late.run(70 * MINUTE);
    expect(late.states).toEqual(["missing", "missing", null]);
    expect(late.launches).toBe(2);
  });

  test("a sign-in screen is not missing tools", async () => {
    const w = world();
    w.pane = "needs_login";
    await w.run(30 * MINUTE);
    expect([w.launches, w.ended, w.states]).toEqual([1, 0, []]);
  });

  test("a working agent is not restarted", async () => {
    // Its clock on screen ticks; it stays `missing` for a person to see, and is restarted once the turn is over.
    const w = world();
    w.screen = (t) => (t < 60 * MINUTE ? `working ${Math.floor(t / 1000)}` : "idle");
    await w.run(59 * MINUTE);
    expect([w.launches, w.ended, w.states]).toEqual([1, 0, ["missing"]]);
    const later = world();
    later.screen = w.screen;
    await later.run(65 * MINUTE);
    expect(later.launches).toBe(2);
  });

  test("waiting for the first token with reduced motion is not restarted", async () => {
    // Measured on 2.1.354: no clock for the first 16 s, one still screen. Here it stands still twice that long, again and again.
    const w = world();
    w.screen = (t) => `Working (${Math.floor(t / 32_000)})`;
    await w.run(60 * MINUTE);
    expect([w.launches, w.ended, w.states]).toEqual([1, 0, ["missing"]]);
  });

  test("a background shell after the turn is not restarted", async () => {
    const shell = { id: "12:9", shell: true };
    // Started later, and one that already ran when Claude's own processes were noted (a resumed conversation).
    for (const from of [2 * MINUTE, 0]) {
      const w = world({ at: (t, x) => void (t >= from && (x.processes = [{ id: "10:1", shell: false }, shell])) });
      if (from > 0) w.core.ready = true;
      w.screen = (t) => (t < 3 * MINUTE ? `working ${t}` : "idle");
      await w.run(60 * MINUTE);
      expect([from, w.launches, w.ended]).toEqual([from, 1, 0]);
      expect(w.states).toEqual(["missing"]);
    }
    // The shell ends: idle again, and restarted.
    const over = world({ at: (t, x) => void (x.processes = t < 10 * MINUTE ? [{ id: "10:1", shell: false }, shell] : [{ id: "10:1", shell: false }]) });
    await over.run(20 * MINUTE);
    expect(over.launches).toBe(2);
  });

  test("processes that cannot be read count as work", async () => {
    // Never, only while the agent's own are noted, only afterwards.
    for (const [from, to] of [[0, 1e12], [0, 1000], [40_000, 1e12]] as const) {
      const w = world({ at: (t, x) => void (x.processes = t >= from && t < to ? null : [{ id: "10:1", shell: false }]) });
      if (from === 0) w.processes = null;
      await w.run(30 * MINUTE);
      expect([from, to, w.launches, w.ended]).toEqual([from, to, 1, 0]);
      expect(w.states).toEqual(["missing"]);
    }
  });

  test("a process Claude restarted by itself blocks the restart", async () => {
    const w = world({ at: (t, x) => void (t > 40_000 && (x.processes = [{ id: "10:1", shell: false }, { id: "99:7", shell: false }])) });
    await w.run(30 * MINUTE);
    expect([w.launches, w.states]).toEqual([1, ["missing"]]);
  });

  test("a message that arrives as the agent is ended is not lost", async () => {
    // Nothing is ended without the channel server having been stopped first.
    const ends: boolean[] = [];
    // (1) Core sends one while the channel server is stopped: it lies unread, and the restart is off.
    const w = world({ at: (_t, x) => void (x.channel.unread = x.channel.stopped) });
    await w.run(10 * MINUTE);
    ends.push(w.ended === 0 && w.channel.killed === 0);
    expect([w.launches, w.channel.stopped, w.states]).toEqual([1, false, ["missing"]]);
    // (2) One was handed to Claude, and acknowledged, just before: the screen changes while the channel is stopped.
    let since = 0;
    const handed = world({ at: (t, x) => void (since = x.channel.stopped ? since || t : 0) });
    handed.screen = (t) => (since > 0 && t >= since + 3_000 ? "a new turn" : "idle");
    await handed.run(10 * MINUTE);
    ends.push(handed.ended === 0 && handed.channel.killed === 0);
    // (3) It cannot be told whether something waits, or there is no channel server to stop.
    for (const unknown of [{ unread: null }, { present: false }]) {
      const u = world();
      Object.assign(u.channel, unknown);
      await u.run(10 * MINUTE);
      ends.push(u.ended === 0 && u.channel.killed === 0 && !u.channel.stopped);
    }
    expect(ends).toEqual([true, true, true, true]);
    // (4) Nothing arrives: stopped, then killed while stopped, and only then the session ends.
    const quiet = world();
    quiet.lists = (launch) => launch === 2;
    await quiet.run(10 * MINUTE);
    expect([quiet.channel.killed, quiet.ended, quiet.launches]).toEqual([1, 1, 2]);
  });

  test("a shell and everything below it is work, whatever its name; a pid is told apart by its start time", () => {
    const stat = (name: string, start: number) => `1 (${name}) S 1${" 0".repeat(17)} ${start} 0\n`;
    const files: Record<string, string> = {
      "/proc/5/task/5/children": "6 7 ",
      "/proc/6/stat": stat("node (x) y", 100),
      "/proc/6/task/6/children": "",
      "/proc/7/stat": stat("bash", 200),
      "/proc/7/task/7/children": "8 ",
      "/proc/8/stat": stat("sleep", 300),
      "/proc/8/task/8/children": "",
    };
    const read = (p: string) => files[p] ?? (() => { throw new Error("ENOENT"); })();
    const list = (p: string) => [p.split("/")[2]!];
    expect(descendants(5, read, list)).toEqual([
      { pid: 6, id: "6:100", shell: false },
      { pid: 7, id: "7:200", shell: true },
      { pid: 8, id: "8:300", shell: true },
    ]);
    delete files["/proc/8/stat"];
    expect(() => descendants(5, read, list)).toThrow();
    expect(onlyKnown(null, new Set())).toBe(false);
    expect(onlyKnown([{ id: "6:101", shell: false }], new Set(["6:100"]))).toBe(false);
  });

  test("unread bytes are read for the channel server's own sockets only", () => {
    const row = (inode: number, rx: string) => `   0: 0100007F:0FA0 0100007F:C350 01 00000000:${rx} 00:00000000 00000000  1000        0 ${inode} 1 0 20 4 30 10 -1`;
    const table = ["  sl  local_address rem_address   st tx_queue rx_queue ...", row(41, "00000000"), row(42, "0000001F"), row(43, "00000100"), ""].join("\n");
    expect(unreadBytes(table, new Set(["41", "42"]))).toEqual({ sockets: 2, bytes: 31 });
    expect(unreadBytes(table, new Set(["41"]))).toEqual({ sockets: 1, bytes: 0 });
    expect(unreadBytes(table, new Set())).toEqual({ sockets: 0, bytes: 0 });
  });
});

describe("systemd's start limit and who asked for a start (core task 01a29e5b)", () => {
  test("by_person, and only that, reaches the start; without it a start and a restart leave the limit alone", async () => {
    const asked: (boolean | undefined)[] = [];
    const runner: Runner = { run: async () => ({ exitCode: 0, stdout: "", stderr: "" }) };
    const deps = { runner, secrets: new SecretRegistry(), runnerCommand: ["x"], log: () => {} };
    const startAgent = async (_: unknown, _cmd: unknown, byPerson?: boolean) => void asked.push(byPerson);
    const host = new Host(deps, { push: async () => "ok" }, "full_machine", undefined, false, null, { startAgent });
    const payload = { agent_id: A, runtime_id: "burrow-native-1a2b", runtime_token: "t".repeat(43), harness: "claude_code", core_url: "http://core:4000", env: {} };
    for (const extra of [{ by_person: true }, {}, { by_person: false }, { by_person: "true" }]) {
      await host.handleStart({ ...payload, ...extra });
      await host.handleRestart({ ...payload, ...extra });
    }
    expect(asked).toEqual([true, true, false, false, false, false, false, false]);
  });

  test("a person's start clears the unit's failed state first; any other start does not", async () => {
    const calls: string[][] = [];
    const runner: Runner = { run: async (argv) => (calls.push(argv), { exitCode: 0, stdout: "", stderr: "" }) };
    await startUnit(runner, A);
    expect(calls.splice(0)).toEqual([["systemctl", "restart", unitName(A)]]);
    await restartUnit(runner, A);
    expect(calls).toEqual([["systemctl", "reset-failed", unitName(A)], ["systemctl", "restart", unitName(A)]]);
  });
});
