/**
 * Metered Codex agents (core task 01a22e45 stage 3, item 6): the runner logs
 * Codex in to core's relay with the agent's own key ON STDIN, writes
 * `openai_base_url` and `model` into $CODEX_HOME/config.toml, and skips the
 * device login. The measured codex 0.162.0 behaviour the path relies on is in
 * fixtures/codex-relay-0.162.0.txt.
 *
 * Remaining hole, not closed here: hosted agents have `%burrow-agents
 * NOPASSWD:ALL` (research 01a22e44); a root agent can read another agent's
 * key or imitate the relay; the per-install monthly limit bounds spend.
 */
import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  RELAY_ENV,
  codexEnv,
  ensureRelayLogin,
  relayFromEnv,
  setRelayConfig,
  writeRelayConfig,
  type CodexLoginIo,
  type CodexRelay,
  type CodexStatus,
} from "../src/codex_login.ts";
import { isAgentEnvName } from "../src/ids.ts";
import { CODEX_BRIDGE, runCodexAgent, type RunnerIo } from "../src/runner.ts";

const A = "01a22e45-5e73-7000-9774-97cd7a50bcf8";
const KEY = `brk_${"k".repeat(20)}TESTONLY${"z".repeat(12)}`;
const sha = (s: string) => createHash("sha256").update(s).digest("hex").slice(0, 12);
const RELAY: CodexRelay = { key: KEY, baseUrl: "https://core.example/api/agents/llm/openai/v1", model: "fake-gpt" };
const FIXTURE = readFileSync(resolve(import.meta.dir, "fixtures/codex-relay-0.162.0.txt"), "utf8");

const tmpHome = () => join(mkdtempSync(join(tmpdir(), "codex-relay-")), ".codex");

/** A fake codex: records every argv, env and stdin it is given. */
function fakeCodex(o: { acceptKey?: boolean; stop?: () => boolean } = {}) {
  let loggedIn = false;
  const calls: Array<{ argv: string[]; env: Record<string, string>; stdin: string | null }> = [];
  const statuses: CodexStatus[] = [];
  const logs: string[] = [];
  const io: CodexLoginIo = {
    start(argv, env) {
      calls.push({ argv, env, stdin: null });
      throw new Error("a metered agent never starts a device login");
    },
    async exitCode(argv, env) {
      calls.push({ argv, env, stdin: null });
      return loggedIn ? 0 : 1;
    },
    async loginStatus() {
      return { exitCode: loggedIn ? 0 : 1, stderr: "" };
    },
    async feed(argv, env, stdin) {
      calls.push({ argv, env, stdin });
      if (o.acceptKey === false) return 1;
      loggedIn = true;
      return 0;
    },
    writeStatus: (s) => statuses.push(s),
    now: () => 0,
    sleep: async () => {},
    log: (l) => logs.push(l),
    stopping: o.stop ?? (() => false),
  };
  return { io, calls, statuses, logs };
}

const opts = (codexHome: string) => ({ codexBin: "codex", codexHome, env: codexEnv({ PATH: "/usr/bin", HOME: "/home/a", [RELAY_ENV.key]: KEY }, codexHome) });

describe("the measured codex 0.162.0 behaviour (fixture)", () => {
  test("--with-api-key exists, status goes 1 -> 0, and the key is redacted", () => {
    expect(FIXTURE).toContain("--with-api-key");
    expect(FIXTURE).toContain("Read the API key from stdin");
    expect(FIXTURE).toMatch(/Not logged in\nrc=1/);
    expect(FIXTURE).toMatch(/Successfully logged in\nrc=0/);
    expect(FIXTURE).toContain("Logged in using an API key - brk_<redacted>\nrc=0");
    expect(FIXTURE.match(/brk_[A-Za-z0-9_]{8,}/g) ?? []).toEqual([]);
  });

  test("codex honoured openai_base_url, sent store false and never previous_response_id or max_output_tokens", () => {
    const posts = FIXTURE.split("\n")
      .filter((l) => l.startsWith("STUB ") && l.includes('"POST"'))
      .map((l) => JSON.parse(l.slice(5)));
    expect(posts.length).toBe(2);
    for (const p of posts) {
      expect(p.path).toBe("/v1/responses");
      expect(p.store).toBe(false);
      expect(p.stream).toBe(true);
      expect(p.previous_response_id_present).toBe(false);
      expect(p.body_keys).not.toContain("max_output_tokens");
      expect(p.model).toBe("fake-gpt");
      expect(p.auth_sha256_12).toBe("b0ab7c00e451");
    }
  });
});

describe("relayFromEnv", () => {
  const env = { [RELAY_ENV.key]: KEY, [RELAY_ENV.baseUrl]: `${RELAY.baseUrl}/`, [RELAY_ENV.model]: "fake-gpt" };

  test("all three names give the relay (trailing slash dropped)", () => {
    expect(relayFromEnv(env)).toEqual(RELAY);
  });

  test("no key is an own-login agent: null, the device login is unchanged", () => {
    expect(relayFromEnv({})).toBeNull();
    expect(relayFromEnv({ ...env, [RELAY_ENV.key]: "" })).toBeNull();
  });

  test("a key with an unusable URL or model is refused, and the reason never carries a value", () => {
    for (const bad of [
      { ...env, [RELAY_ENV.baseUrl]: undefined },
      { ...env, [RELAY_ENV.baseUrl]: "ftp://core.example/x" },
      { ...env, [RELAY_ENV.baseUrl]: "https://u:p@core.example/x" },
      { ...env, [RELAY_ENV.model]: "" },
      { ...env, [RELAY_ENV.model]: "a model\nwith a newline" },
      { ...env, [RELAY_ENV.key]: `${KEY}\nsecond line` },
    ]) {
      const r = relayFromEnv(bad);
      expect(typeof r).toBe("string");
      expect(r as string).not.toContain(KEY);
    }
  });

  test("core may set the three names in an agent's env file", () => {
    for (const name of Object.values(RELAY_ENV)) expect(isAgentEnvName(name)).toBe(true);
  });
});

describe("setRelayConfig", () => {
  test("a fresh config is exactly the two keys", () => {
    expect(setRelayConfig("", RELAY)).toBe(`openai_base_url = "${RELAY.baseUrl}"\nmodel = "fake-gpt"\n`);
  });

  test("replaces only the top-level openai_base_url and model; every other line, and a model in a table, is kept", () => {
    const owner = [
      '# owner notes',
      'model = "gpt-owner"',
      'approval_policy = "never"',
      ' openai_base_url="https://elsewhere.example/v1"',
      'model_provider = "openai"',
      '',
      '[profiles.fast]',
      'model = "profile-model"',
    ].join("\n");
    const out = setRelayConfig(owner, RELAY);
    expect(out).toBe(
      [
        `openai_base_url = "${RELAY.baseUrl}"`,
        'model = "fake-gpt"',
        '# owner notes',
        'approval_policy = "never"',
        'model_provider = "openai"',
        '',
        '[profiles.fast]',
        'model = "profile-model"',
        '',
      ].join("\n"),
    );
    // Idempotent: a second start rewrites to the same bytes.
    expect(setRelayConfig(out, RELAY)).toBe(out);
  });

  test("a value is a TOML basic string, quotes and backslashes escaped", () => {
    expect(setRelayConfig("", { baseUrl: "https://x.example/v1", model: 'a"b\\c' })).toContain('model = "a\\"b\\\\c"');
  });

  test("writeRelayConfig rewrites the file on every start, 0600", () => {
    const home = tmpHome();
    writeRelayConfig(home, RELAY);
    const path = join(home, "config.toml");
    writeFileSync(path, 'model = "owner-edit"\nopenai_base_url = "https://stranded.example/v1"\nsandbox_mode = "workspace-write"\n');
    writeRelayConfig(home, RELAY);
    const text = readFileSync(path, "utf8");
    expect(text).toBe(`openai_base_url = "${RELAY.baseUrl}"\nmodel = "fake-gpt"\nsandbox_mode = "workspace-write"\n`);
    expect(statSync(path).mode & 0o777).toBe(0o600);
  });
});

describe("ensureRelayLogin", () => {
  test("the relay key reaches codex on stdin only", async () => {
    const home = tmpHome();
    const c = fakeCodex();
    expect(await ensureRelayLogin(A, c.io, opts(home), RELAY)).toBe("ready");
    expect(c.calls.map((x) => x.argv)).toEqual([
      ["codex", "login", "--with-api-key"],
      ["codex", "login", "status"],
    ]);
    // stdin carries it, as the measured run did (key then newline)...
    expect(c.calls[0]!.stdin).toBe(`${KEY}\n`);
    // ...and nothing else does: no argv element, no env value of any codex
    // child, no log line or status, compared by value and by sha256.
    const keySha = sha(KEY);
    for (const call of c.calls) {
      for (const a of call.argv) {
        expect(a.includes(KEY)).toBe(false);
        expect(sha(a)).not.toBe(keySha);
      }
      for (const [name, v] of Object.entries(call.env)) {
        expect({ name, has: v.includes(KEY) }).toEqual({ name, has: false });
      }
    }
    expect(Object.keys(c.calls[0]!.env)).not.toContain(RELAY_ENV.key);
    expect(c.logs.join("\n")).not.toContain(KEY);
    expect(JSON.stringify(c.statuses)).not.toContain(KEY);
  });

  test("POSITIVE CONTROL for the stdin-only scan: a key in argv is caught", () => {
    const argv = ["codex", "login", "--with-api-key", KEY];
    expect(argv.some((a) => a.includes(KEY))).toBe(true);
  });

  test("writes the two config keys after the login, and starts no device login", async () => {
    const home = tmpHome();
    const c = fakeCodex();
    expect(await ensureRelayLogin(A, c.io, opts(home), RELAY)).toBe("ready");
    expect(readFileSync(join(home, "config.toml"), "utf8")).toBe(`openai_base_url = "${RELAY.baseUrl}"\nmodel = "fake-gpt"\n`);
    expect(c.calls.some((x) => x.argv.includes("--device-auth"))).toBe(false);
    expect(c.statuses).toEqual([{ state: "starting" }]);
  });

  test("a key codex refuses is failed, and the config is not written", async () => {
    const home = tmpHome();
    const c = fakeCodex({ acceptKey: false });
    let wrote = false;
    expect(await ensureRelayLogin(A, c.io, opts(home), RELAY, () => (wrote = true))).toBe("failed");
    expect(wrote).toBe(false);
    expect(c.statuses).toEqual([{ state: "starting", detail: "Codex did not accept the relay key" }]);
    expect(c.logs.join("\n")).not.toContain(KEY);
  });
});

describe("the runner's codex loop with a relay", () => {
  const runnerIo = (): RunnerIo => ({ spawn: async () => ({ exitCode: 0, stdout: "" }), sleep: async () => {}, log: () => {}, stopping: () => false });

  test("relay login, ready, then the bridge; the device login is skipped", async () => {
    const home = tmpHome();
    const c = fakeCodex();
    const bridges: string[][] = [];
    const code = await runCodexAgent(runnerIo(), c.io, A, opts(home), async (argv) => {
      bridges.push(argv);
      expect(c.statuses.at(-1)).toEqual({ state: "ready", login_kind: "relay" });
      return 0;
    }, undefined, undefined, RELAY);
    expect(code).toBe(1);
    expect(bridges).toEqual([CODEX_BRIDGE]);
    expect(c.calls.some((x) => x.argv.includes("--device-auth"))).toBe(false);
    expect(c.statuses.some((s) => s.state === "needs_login")).toBe(false);
  });

  test("a refused relay key exits 1 and never runs the bridge", async () => {
    const c = fakeCodex({ acceptKey: false });
    let bridged = false;
    const code = await runCodexAgent(runnerIo(), c.io, A, opts(tmpHome()), async () => {
      bridged = true;
      return 0;
    }, undefined, undefined, RELAY);
    expect(code).toBe(1);
    expect(bridged).toBe(false);
  });

  test("without a relay the runner still takes the device login (unchanged path)", async () => {
    const c = fakeCodex();
    await expect(runCodexAgent(runnerIo(), c.io, A, opts(tmpHome()), async () => 0)).rejects.toThrow("never starts a device login");
    expect(c.calls.map((x) => x.argv)).toEqual([
      ["codex", "login", "status"],
      ["codex", "login", "--device-auth"],
    ]);
  });
});
