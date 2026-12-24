/**
 * An agent that leaves Burrow credits (core task 01a2a006): what the runner
 * takes away before Codex's own sign-in, what it never touches, and which
 * login it reports. The fake Codex keeps its login in a file, as the real one
 * does, and answers `codex login status` with the measured texts.
 */
import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmdirSync, statSync, symlinkSync, unlinkSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import {
  CREDITS_LOGIN_LEFT,
  LEAVE_REFUSALS,
  codexEnv,
  ensureRelayLogin,
  leaveRelay,
  liveLeaveFiles,
  loginKind,
  readRelayConfig,
  setRelayConfig,
  threadsFile,
  type CodexLoginIo,
  type CodexRelay,
  type CodexStatus,
  type LeaveFiles,
} from "../src/codex_login.ts";
import { codexLoginKind, observe, parseShow, withLoginKind } from "../src/agents.ts";
import { Host, type Transport } from "../src/host.ts";
import { SecretRegistry, liveRunner } from "../src/exec.ts";
import { runCodexAgent, type RunnerIo } from "../src/runner.ts";

const A = "01a2a006-5080-7000-be6d-6d7501930bdc";
const FIXTURES = resolve(import.meta.dir, "fixtures");
const TRANSCRIPT = readFileSync(join(FIXTURES, "codex-device-auth-0.162.0.txt"), "utf8");
const STATUS = JSON.parse(readFileSync(join(FIXTURES, "codex-login-status-0.162.0.json"), "utf8"));
const RELAY_URL = "https://core.example/api/agents/llm/openai/v1";
const RELAY: CodexRelay = { key: "brk_FAKE-not-a-key", baseUrl: RELAY_URL, model: "credits-model" };
const OURS = `openai_base_url = "${RELAY_URL}"\nmodel = "credits-model"\n`;
const HAND = '# my notes\r\napproval_policy = "never" # keep\r\n\r\n[profiles.fast]\r\nmodel = "credits-model"\r\nopenai_base_url = "https://core.example/api/agents/llm/openai/v1"';
const THREADS = '{"version":1,"threads":{"space":"thread"}}\n';

type Login = "relay" | "own_key" | "short_key" | "chatgpt" | "odd";

/** One agent's Codex home, with a fake Codex whose login is its auth.json. */
function agent(o: { login?: Login; config?: string; marker?: string; threads?: boolean; logoutFails?: boolean } = {}) {
  const home = join(mkdtempSync(join(tmpdir(), "codex-leave-")), ".codex");
  mkdirSync(home, { recursive: true });
  const auth = join(home, "auth.json");
  const config = join(home, "config.toml");
  const marker = join(home, "burrow-relay.json");
  const threads = threadsFile(home);
  if (o.login) writeFileSync(auth, o.login);
  if (o.config !== undefined) writeFileSync(config, o.config);
  if (o.marker !== undefined) writeFileSync(marker, JSON.stringify({ base_url: RELAY_URL, model: o.marker }));
  if (o.threads !== false) {
    mkdirSync(dirname(threads), { recursive: true });
    writeFileSync(threads, THREADS);
  }
  const argvs: string[] = [];
  const logs: string[] = [];
  const statuses: CodexStatus[] = [];
  let now = 1_000;
  const answer = () => {
    if (!existsSync(auth)) return STATUS.none;
    const login = readFileSync(auth, "utf8");
    return login === "odd" ? { exitCode: 0, stderr: "Logged in some new way\n" } : STATUS[login];
  };
  const io: CodexLoginIo = {
    start(argv, _env, onStdout) {
      argvs.push(argv.join(" "));
      onStdout(TRANSCRIPT);
      writeFileSync(auth, "chatgpt");
      return { exited: Promise.resolve(0), kill: () => {} };
    },
    async exitCode(argv) {
      argvs.push(argv.join(" "));
      if (argv[1] === "logout") {
        if (existsSync(auth) && !o.logoutFails) unlinkSync(auth);
        return 0;
      }
      return answer().exitCode;
    },
    async loginStatus() {
      const a = answer();
      return { exitCode: a.exitCode, stderr: STATUS.path_warning + a.stderr };
    },
    async feed(argv) {
      argvs.push(argv.join(" "));
      writeFileSync(auth, "relay");
      return 0;
    },
    writeStatus: (s) => statuses.push(s),
    now: () => now++,
    sleep: async () => {},
    log: (l) => logs.push(l),
    stopping: () => false,
  };
  const opts = { codexBin: "codex", codexHome: home, env: codexEnv({}, home) };
  const read = (p: string) => (existsSync(p) ? readFileSync(p, "utf8") : null);
  const aside = () => (existsSync(dirname(threads)) ? readdirSync(dirname(threads)).filter((f) => f.startsWith("threads.left-credits-")) : []);
  return {
    home, io, opts, argvs, logs, statuses, auth, config, marker, threads, read, aside,
    /** The files a start leaves, for comparing two of them. */
    files: () => ({ auth: read(auth), config: read(config), marker: read(marker), threads: read(threads), aside: aside().length }),
    leave: (files?: LeaveFiles) => leaveRelay(A, io, opts, files),
    /** One start of the unit; resolves with its exit code. */
    async start(relay: CodexRelay | null = null) {
      const run: RunnerIo = { spawn: async () => ({ exitCode: 0, stdout: "" }), sleep: async () => {}, log: () => {}, stopping: () => false };
      let bridge = false;
      const code = await runCodexAgent(run, io, A, opts, async () => ((bridge = true), 0), undefined, undefined, relay);
      return { code, bridge };
    },
  };
}

const sha = (path: string) => (existsSync(path) ? createHash("sha256").update(readFileSync(path)).digest("hex") : "absent");
const codeShown = (statuses: CodexStatus[]) => statuses.some((s) => s.state === "needs_login" && s.login.step === "device_code");
const ready = (statuses: CodexStatus[]) => statuses.filter((s) => s.state === "ready");

describe("the measured `codex login status` texts", () => {
  test("H13 each one is the login it names, with and without the PATH warning before it", () => {
    for (const [name, kind] of [["relay", "relay"], ["own_key", "api_key"], ["short_key", "api_key"], ["chatgpt", "chatgpt"], ["none", "none"], ["broken_config", "none"]] as const) {
      expect({ name, kind: loginKind(STATUS[name]) }).toEqual({ name, kind });
      expect(loginKind({ ...STATUS[name], stderr: STATUS.path_warning + STATUS[name].stderr })).toBe(kind);
    }
    expect(loginKind({ exitCode: 0, stderr: "Logged in some new way\n" })).toBe("unknown");
    expect(loginKind({ exitCode: 0, stderr: "" })).toBe("unknown");
  });

  test("H13 the texts are those of the pinned Codex: measure again when CODEX_VERSION moves", () => {
    const versions = readFileSync(resolve(import.meta.dir, "../versions.env"), "utf8");
    expect(/^CODEX_VERSION=(.+)$/m.exec(versions)![1]).toBe(STATUS.codex_version);
  });
});

describe("an agent that leaves credits", () => {
  test("H1 leaving credits logs the relay out, removes the two lines and shows a sign-in code", async () => {
    const a = agent({ config: '# notes\nsandbox_mode = "workspace-write"\n' });
    await a.start(RELAY);
    expect(a.read(a.config)).toBe(`${OURS}# notes\nsandbox_mode = "workspace-write"\n`);
    expect(a.read(a.marker)).toBe(`${JSON.stringify({ base_url: RELAY_URL, model: "credits-model" })}\n`);
    expect(statSync(a.marker).mode & 0o777).toBe(0o600);

    a.statuses.length = 0;
    expect((await a.start()).bridge).toBe(true);
    expect(a.argvs).toContain("codex logout");
    expect(a.read(a.config)).toBe('# notes\nsandbox_mode = "workspace-write"\n');
    expect(a.read(a.marker)).toBeNull();
    expect(codeShown(a.statuses)).toBe(true);
    expect(ready(a.statuses)).toEqual([{ state: "ready", login_kind: "chatgpt" }]);
  });

  test("H2 an agent that is already stuck gets out at its next start", async () => {
    const a = agent({ login: "relay", config: `${OURS}[mcp_servers.x]\nmodel = "credits-model"\n` });
    await a.start();
    expect(codeShown(a.statuses)).toBe(true);
    expect(a.read(a.config)).toBe('[mcp_servers.x]\nmodel = "credits-model"\n');
  });

  test("H3 own logins and configs stay byte for byte", async () => {
    const foreign = 'openai_base_url = "https://models.example/v1"\nmodel = "own-model"\n';
    const cases: Array<{ name: string; login: Login; config?: string; kind: string }> = [
      { name: "ChatGPT", login: "chatgpt", kind: "chatgpt" },
      { name: "own key", login: "own_key", config: 'model = "own-model"\n', kind: "api_key" },
      { name: "own key, base URL and model", login: "own_key", config: foreign, kind: "api_key" },
      { name: "edited by hand", login: "chatgpt", config: HAND, kind: "chatgpt" },
      { name: "unclear: a brk_ key beside an own base URL", login: "relay", config: foreign, kind: "unknown" },
      { name: "a status text nobody measured", login: "odd", config: foreign, kind: "unknown" },
    ];
    for (const c of cases) {
      const a = agent({ login: c.login, config: c.config });
      const before = [a.auth, a.config, a.threads].map(sha);
      expect(await a.start()).toEqual({ code: 1, bridge: true });
      expect({ name: c.name, files: [a.auth, a.config, a.threads].map(sha) }).toEqual({ name: c.name, files: before });
      expect(a.argvs.filter((v) => v !== "codex login status")).toEqual([]);
      expect({ name: c.name, ready: ready(a.statuses) }).toEqual({ name: c.name, ready: [{ state: "ready", login_kind: c.kind }] as never });
      expect(a.logs.filter((l) => l.includes("left alone")).length).toBe(c.kind === "unknown" ? 1 : 0);
    }
  });

  test("H3 a config that is a link, or not readable, stops nobody who has an own login", async () => {
    const linked = agent({ login: "chatgpt" });
    const target = join(dirname(linked.home), "elsewhere.toml");
    writeFileSync(target, 'model = "own-model"\n');
    symlinkSync(target, linked.config);
    expect((await linked.start()).bridge).toBe(true);
    const folder = agent({ login: "own_key" });
    mkdirSync(folder.config);
    expect((await folder.start()).bridge).toBe(true);
  });

  test("H4 a person's own model stays", async () => {
    // Changed by hand since the last start on credits: the marker names another one.
    const edited = agent({ login: "relay", marker: "credits-model", config: `openai_base_url = "${RELAY_URL}"\nmodel = "own-model"\n` });
    await edited.start();
    expect(edited.read(edited.config)).toBe('model = "own-model"\n');
    // No marker, and not the line directly below Burrow's.
    const lower = agent({ login: "relay", config: `openai_base_url = "${RELAY_URL}"\n# mine\nmodel = "own-model"\n` });
    await lower.start();
    expect(lower.read(lower.config)).toBe('# mine\nmodel = "own-model"\n');
  });

  test("H5 a ChatGPT login with our leftover base URL line: the line goes, the login stays", async () => {
    const a = agent({ login: "chatgpt", config: OURS });
    const before = sha(a.auth);
    await a.start();
    expect(a.read(a.config)).toBe("");
    expect(sha(a.auth)).toBe(before);
    expect(a.argvs).not.toContain("codex logout");
    expect(a.aside()).toHaveLength(1);
  });

  test("H6 the host dies between any two steps", async () => {
    const make = () => agent({ login: "relay", marker: "credits-model", config: `${OURS}# notes\n` });
    const calm = make();
    expect(await calm.leave()).toBeNull();
    const want = calm.files();
    expect(want).toEqual({ auth: null, config: "# notes\n", marker: null, threads: null, aside: 1 });

    for (const dead of ["moveThreads", "writeConfig", "removeMarker"] as const) {
      const a = make();
      // From this step on, nothing is written any more: the process is gone.
      let gone = false;
      const files = Object.fromEntries(
        Object.entries(liveLeaveFiles).map(([name, write]) => [name, (...args: never[]) => {
          if (name === dead) gone = true;
          if (!gone) (write as (...x: never[]) => void)(...args);
        }]),
      ) as unknown as LeaveFiles;
      await a.leave(files);
      expect({ dead, stopped: gone, files: a.files() }).not.toEqual({ dead, stopped: true, files: want });
      expect(await a.leave()).toBeNull();
      expect({ dead, files: a.files() }).toEqual({ dead, files: want });
    }
  });

  test("H7 an agent on credits is not touched", async () => {
    const a = agent({ login: "relay", marker: "credits-model", config: OURS });
    const before = a.files();
    expect((await a.start(RELAY)).bridge).toBe(true);
    expect({ ...a.files(), marker: before.marker }).toEqual(before);
    expect(JSON.parse(a.read(a.marker)!)).toEqual({ base_url: RELAY_URL, model: "credits-model" });
    expect(a.argvs).toEqual(["codex login --with-api-key", "codex login status"]);
    expect(ready(a.statuses)).toEqual([{ state: "ready", login_kind: "relay" }]);
  });

  test("H8 credits, ChatGPT, credits, ChatGPT", async () => {
    const a = agent({ config: "# notes\n" });
    for (let round = 0; round < 2; round++) {
      a.statuses.length = 0;
      await a.start(RELAY);
      expect(ready(a.statuses)).toEqual([{ state: "ready", login_kind: "relay" }]);
      expect(a.read(a.config)).toBe(`${OURS}# notes\n`);
      expect(a.read(a.marker)).not.toBeNull();
      a.statuses.length = 0;
      await a.start();
      expect(codeShown(a.statuses)).toBe(true);
      expect(ready(a.statuses)).toEqual([{ state: "ready", login_kind: "chatgpt" }]);
      expect(a.read(a.config)).toBe("# notes\n");
      expect(a.read(a.marker)).toBeNull();
    }
  });

  test("H9 a logout that does not work, or a config that cannot be cleaned, never becomes ready", async () => {
    const linked = agent({ login: "relay" });
    writeFileSync(join(dirname(linked.home), "elsewhere.toml"), OURS);
    symlinkSync(join(dirname(linked.home), "elsewhere.toml"), linked.config);
    const folder = agent({ login: "relay" });
    mkdirSync(folder.config);
    const cases = {
      logout_failed: agent({ login: "relay", config: OURS, logoutFails: true }),
      config_multiline_text: agent({ login: "relay", config: `notes = """\n${OURS}"""\n` }),
      config_is_a_link: linked,
      config_unreadable: folder,
    };
    for (const [reason, a] of Object.entries(cases)) {
      const before = sha(a.auth);
      expect({ reason, ...(await a.start()) }).toEqual({ reason, code: 1, bridge: false });
      expect(a.statuses).toEqual([{ state: "starting" }, { state: CREDITS_LOGIN_LEFT, reason: reason as never }]);
      // Refused before anything was changed.
      expect(sha(a.auth)).toBe(before);
      expect(a.read(a.threads)).toBe(THREADS);
    }

    const full = agent({ login: "relay", config: OURS });
    const refused = await full.leave({ ...liveLeaveFiles, writeConfig: () => { throw new Error("ENOSPC"); } });
    expect(refused).toBe("config_not_written");
    expect(await full.leave()).toBeNull();
    expect(full.read(full.config)).toBe("");
    expect([...Object.keys(cases), refused].sort()).toEqual([...LEAVE_REFUSALS].sort());
  });

  test("H9 a write that really fails after the logout is never followed by ready or a sign-in", async () => {
    const a = agent({ login: "relay", config: OURS });
    // Something in the way of the new file: the write fails in the file system, after the logout.
    const inTheWay = `${a.config}.tmp.${process.pid}`;
    mkdirSync(inTheWay);
    expect(await a.start()).toEqual({ code: 1, bridge: false });
    expect(a.argvs).toContain("codex logout");
    expect(a.read(a.config)).toBe(OURS);
    expect(a.statuses).toEqual([{ state: "starting" }, { state: CREDITS_LOGIN_LEFT, reason: "config_not_written" }]);
    // Again with the login already gone: still no sign-in, which would be sent to the relay.
    a.statuses.length = 0;
    expect((await a.start()).bridge).toBe(false);
    expect(codeShown(a.statuses)).toBe(false);
    expect(ready(a.statuses)).toEqual([]);
    rmdirSync(inTheWay);
    await a.start();
    expect(a.read(a.config)).toBe("");
    expect(ready(a.statuses)).toEqual([{ state: "ready", login_kind: "chatgpt" }]);
  });

  test("H10 conversations start new threads after leaving credits, and only then", async () => {
    const own = agent({ login: "chatgpt" });
    await own.start();
    await own.start();
    expect(own.read(own.threads)).toBe(THREADS);

    const left = agent({ login: "relay", config: OURS });
    await left.start();
    expect(left.read(left.threads)).toBeNull();
    expect(left.aside().map((f) => readFileSync(join(dirname(left.threads), f), "utf8"))).toEqual([THREADS]);
    // The new map of the own login is not moved again.
    writeFileSync(left.threads, THREADS);
    await left.start();
    expect(left.read(left.threads)).toBe(THREADS);
  });

  test("H11 the status text never leaves the function", async () => {
    for (const a of [
      agent({ login: "relay", config: OURS }),
      agent({ login: "relay", config: OURS, logoutFails: true }),
      agent({ login: "relay", config: 'openai_base_url = "https://models.example/v1"\n' }),
      agent({ login: "own_key" }),
      agent({ login: "odd" }),
    ]) {
      await a.start();
      const said = JSON.stringify([a.logs, a.statuses]);
      for (const part of ["***", "Logged in", "brk_", "sk-FAKE", "example", "credits-model"]) expect({ part, said: said.includes(part) }).toEqual({ part, said: false });
    }
  });
});

describe("which lines of config.toml are Burrow's", () => {
  const cleaned = (text: string, model: string | null = null) => {
    const c = readRelayConfig(text, model === null ? null : { model });
    return "text" in c ? c.text : c.base;
  };

  test("the path decides, not the host; an own base URL is never ours", () => {
    expect(cleaned(OURS.replace("https://core.example", "http://old-name.example:4000"))).toBe("");
    for (const url of ["https://api.openai.com/v1", "https://core.example/v1", "https://core.example/api/agents/llm/openai/v2", "ftp://x.example/api/agents/llm/openai/v1", "not a url"]) {
      expect({ url, base: readRelayConfig(`openai_base_url = "${url}"\n`, null).base }).toEqual({ url, base: "foreign" });
    }
    expect(readRelayConfig(HAND, null).base).toBe("none");
  });

  test("what is left keeps its bytes: line ends, comments, the missing last newline, tables", () => {
    expect(cleaned(OURS.replaceAll("\n", "\r\n") + HAND)).toBe(HAND);
    expect(cleaned(`openai_base_url = "${RELAY_URL}" # why\n${HAND}`)).toBe(`# why\n${HAND}`);
    expect(cleaned(`${HAND.split("\r\n")[0]}\nopenai_base_url = '${RELAY_URL}'`)).toBe("# my notes\n");
  });

  test("it undoes setRelayConfig, for every config that had neither key", () => {
    for (const own of ["", "# notes\n", '[a]\nmodel = "x"\n', "a = 1\n\n\n"]) {
      expect(cleaned(setRelayConfig(own, RELAY))).toBe(own);
      expect(cleaned(setRelayConfig(own, RELAY), RELAY.model)).toBe(own);
    }
  });

  test("multi-line text below Burrow's lines is no obstacle", () => {
    const own = 'notes = """\nmodel = "credits-model"\n"""\n';
    expect(cleaned(OURS + own)).toBe(own);
  });

  test("the file keeps its mode", async () => {
    const a = agent({ login: "relay", config: `${OURS}x = 1\n` });
    chmodSync(a.config, 0o640);
    await a.leave();
    expect(statSync(a.config).mode & 0o777).toBe(0o640);
  });
});

describe("what the host reports", () => {
  const unit = (active: string, sub = "") => parseShow(`ActiveState=${active}\nSubState=${sub}\n`);

  test("H12 login_kind reaches the observation, only the four words, only when running", () => {
    for (const kind of ["relay", "chatgpt", "api_key", "unknown"]) {
      expect(observe(A, unit("active"), { state: "ready", login_kind: kind })).toMatchObject({ state: "running", login_kind: kind as never });
      expect(observe(A, unit("failed"), { state: "ready", login_kind: kind })).not.toHaveProperty("login_kind");
      expect(observe(A, unit("active"), { state: "starting", login_kind: kind })).not.toHaveProperty("login_kind");
    }
    for (const other of [undefined, "", "brk_FAKE", 1, ["chatgpt"]]) {
      expect(observe(A, unit("active"), { state: "ready", login_kind: other })).not.toHaveProperty("login_kind");
    }
  });

  test("H12 a change of the kind alone is reported", async () => {
    const pushed: unknown[] = [];
    const transport: Transport = { push: async (_event, payload) => (pushed.push(payload), "ok") };
    const runner = { run: async () => ({ exitCode: 0, stdout: "", stderr: "" }) };
    const host = new Host({ runner, runnerCommand: [], secrets: new SecretRegistry(), log: () => {} }, transport, "contained");
    const running = (login_kind: "relay" | "chatgpt") => ({ agent_id: A, state: "running" as const, detail: null, files_applied: null, login_kind });
    await host.report(running("relay"));
    await host.report(running("relay"));
    await host.report(running("chatgpt"));
    expect(pushed).toEqual([running("relay"), running("chatgpt")]);
  });

  test("H14 a refusal is crashed with its fixed reason, not an endless start", () => {
    for (const reason of LEAVE_REFUSALS) {
      for (const u of [unit("activating", "auto-restart"), unit("failed", "failed")]) {
        expect(observe(A, u, { state: CREDITS_LOGIN_LEFT, reason })).toMatchObject({ state: "crashed", detail: `credits_login_left: ${reason}` });
      }
    }
    // A reason nobody fixed is never passed on; a unit already up again is starting.
    expect(observe(A, unit("failed"), { state: CREDITS_LOGIN_LEFT, reason: "brk_FAKE" })).toMatchObject({ detail: "the agent kept exiting" });
    expect(observe(A, unit("active"), { state: CREDITS_LOGIN_LEFT, reason: LEAVE_REFUSALS[0] })).toMatchObject({ state: "starting" });
  });
});

describe("a running agent whose status file is of a runner before login_kind", () => {
  const unit = parseShow("ActiveState=active\nSubState=running\n");
  const FOREIGN = 'openai_base_url = "https://models.example/v1"\n';

  /**
   * The daemon's question for real: the command it runs, without `runuser`
   * (root only) and `timeout`, against a `codex` that prints a measured text.
   */
  async function asked(o: { text: { exitCode: number; stderr: string }; config?: string; exit?: number }) {
    const root = mkdtempSync(join(tmpdir(), "codex-kind-"));
    const work = join(root, "work");
    mkdirSync(join(work, ".codex"), { recursive: true });
    mkdirSync(join(root, "bin"));
    if (o.config !== undefined) writeFileSync(join(work, ".codex", "config.toml"), o.config);
    writeFileSync(join(root, "text"), STATUS.path_warning + o.text.stderr);
    writeFileSync(join(root, "bin", "codex"), `#!/bin/sh\n[ "$*" = "login status" ] || exit 9\ncat "${root}/text" >&2\nexit ${o.text.exitCode}\n`, { mode: 0o755 });
    const status = join(root, "status.json");
    writeFileSync(status, '{"state":"ready"}');
    const calls: Array<{ argv: string[]; env: Record<string, string> }> = [];
    const answers: string[] = [];
    const logs: string[] = [];
    const live = liveRunner(new SecretRegistry());
    const deps = {
      runnerCommand: [process.execPath, "run", "runner.ts"],
      log: (l: string) => logs.push(l),
      runner: {
        async run(argv: string[], options: { env?: Record<string, string>; cwd?: string } = {}) {
          calls.push({ argv, env: options.env ?? {} });
          if (o.exit !== undefined) return { exitCode: o.exit, stdout: "", stderr: "" };
          const real = [...argv.slice(argv.indexOf("timeout") + 2, -1), work];
          const r = await live.run(real, { cwd: options.cwd, env: { ...options.env, HOME: root, PATH: `${root}/bin:/usr/bin:/bin` } });
          answers.push(r.stdout + r.stderr);
          return r;
        },
      },
    };
    const id = `01a2a006-0000-7000-8000-${String(++asks).padStart(12, "0")}`;
    const ask = () => codexLoginKind(deps, id, status);
    const report = () => withLoginKind(observe(id, unit, JSON.parse(readFileSync(status, "utf8"))), "codex", ask);
    return { ask, report, calls, answers, logs, status, id };
  }
  let asks = 0;

  test("H15 the daemon works the kind out: a stuck agent is reported with the relay's login", async () => {
    const cases = [
      { name: "stuck: dead login and Burrow's two lines", text: STATUS.relay, config: OURS, kind: "relay" },
      { name: "on credits, healthy", text: STATUS.relay, config: `${OURS}# notes\n`, kind: "relay" },
      { name: "signed in by hand, still sent to the relay", text: STATUS.chatgpt, config: OURS, kind: "relay" },
      { name: "logged out by hand, still sent to the relay", text: STATUS.none, config: OURS, kind: "relay" },
      { name: "ChatGPT", text: STATUS.chatgpt, config: 'model = "own-model"\n', kind: "chatgpt" },
      { name: "own key", text: STATUS.own_key, config: FOREIGN, kind: "api_key" },
      { name: "unclear", text: STATUS.relay, config: FOREIGN, kind: "unknown" },
      { name: "no login", text: STATUS.none, kind: "unknown" },
    ];
    for (const c of cases) {
      const a = await asked(c);
      expect({ name: c.name, ...(await a.report()) }).toMatchObject({ name: c.name, state: "running", login_kind: c.kind as never });
      // Only the word came back.
      expect(a.answers).toEqual([`${c.kind}\n`]);
      expect(a.logs).toEqual([]);
    }
  });

  test("H15 asked as the agent, with none of the daemon's environment, once per status file", async () => {
    process.env.AGENT_HOST_TOKEN = "made-up-daemon-token";
    try {
      const a = await asked({ text: STATUS.relay, config: OURS });
      await a.report();
      await a.report();
      expect(a.calls).toHaveLength(1);
      expect(a.calls[0]!.argv.slice(0, 4)).toEqual(["runuser", "-u", `agent-${a.id.slice(-12)}`, "--"]);
      expect(Object.keys(a.calls[0]!.env).sort()).toEqual(["HOME", "PATH", "USER"]);
      // The daemon spawns runuser with this PATH too; Debian keeps it in /usr/sbin.
      expect(a.calls[0]!.env.PATH!.split(":")).toContain("/usr/sbin");
      utimesSync(a.status, new Date(1), new Date(1));
      await a.report();
      expect(a.calls).toHaveLength(2);
    } finally {
      delete process.env.AGENT_HOST_TOKEN;
    }
  });

  test("H15 no answer changes nothing, is logged without a value, and is asked again", async () => {
    const a = await asked({ text: STATUS.relay, config: OURS, exit: 124 });
    expect(await a.report()).toEqual(observe(a.id, unit, { state: "ready" }));
    await a.report();
    expect(a.calls).toHaveLength(2);
    expect(a.logs[0]).toBe(`agent ${a.id}: which login codex has could not be read (exit 124)`);

    const gone = await asked({ text: STATUS.relay, config: OURS });
    unlinkSync(gone.status);
    expect(await gone.ask()).toBeUndefined();
    expect(gone.logs).toEqual([`agent ${gone.id}: which login codex has could not be asked (ENOENT)`]);
  });

  test("H15 nobody else is asked: another engine, another state, a kind that is known", async () => {
    const never = async () => {
      throw new Error("asked");
    };
    const running = observe(A, unit, { state: "ready" });
    for (const harness of ["claude_code", "openai_compatible", undefined]) expect(await withLoginKind(running, harness, never)).toBe(running);
    const known = observe(A, unit, { state: "ready", login_kind: "chatgpt" });
    expect(await withLoginKind(known, "codex", never)).toBe(known);
    // No status file, a broken one, or one that says another state: not running, so never connected.
    for (const status of [null, {}, { state: "starting" }, { state: "needs_login", login: { step: "device_code" } }]) {
      const o = observe(A, unit, status);
      expect(o.state).not.toBe("running");
      expect(await withLoginKind(o, "codex", never)).toBe(o);
    }
  });
});
