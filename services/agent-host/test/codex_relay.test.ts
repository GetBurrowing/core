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
import { existsSync, mkdirSync, mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  RELAY_ENV,
  codexEnv,
  ensureCodexLogin,
  ensureRelayLogin,
  relayFromEnv,
  setRelayConfig,
  writeRelayConfig,
  type CodexLoginIo,
  type CodexRelay,
  type CodexStatus,
} from "../src/codex_login.ts";
import { COMPARED_WITH, MODELS, SOURCES, NO_ANALYTICS, assembleModels, modelsFileProblem, setCreditsLines, setNoAnalytics } from "../src/codex_models.ts";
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
    expect(readFileSync(join(home, "config.toml"), "utf8")).toStartWith(`openai_base_url = "${RELAY.baseUrl}"\nmodel = "fake-gpt"\n`);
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
      expect(c.statuses.at(-1)).toEqual({ state: "ready" });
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

describe("the description of Burrow's models, for agents on credits (task 01a2ac68)", () => {
  const SOL: CodexRelay = { ...RELAY, model: "gpt-6.2-sol" };
  const MARK = "# set by Burrow while on credits";
  const good = JSON.stringify({ models: Object.keys(MODELS).map((slug) => ({ slug })) });

  /** An agent's Codex home and a list of models with this content; null for no file. */
  function setup(list: string | null, config?: string) {
    const home = tmpHome();
    const file = join(mkdtempSync(join(tmpdir(), "codex-models-")), "codex-models.json");
    if (list !== null) writeFileSync(file, list);
    mkdirSync(home);
    const path = join(home, "config.toml");
    if (config !== undefined) writeFileSync(path, config.replaceAll("FILE", file));
    const read = () => (existsSync(path) ? readFileSync(path, "utf8").replaceAll(file, "FILE") : null);
    return { home, file, read, opts: { ...opts(home), modelsFile: file } };
  }
  const noSearch = `web_search = "disabled" ${MARK}\n`;
  /** Not a line of credits: every Codex agent has it (task 01a2ad90). */
  const quiet = `${NO_ANALYTICS}\n`;
  const relayLines = `openai_base_url = "${RELAY.baseUrl}"\nmodel = "gpt-6.2-sol"\n`;
  const ours = `model_catalog_json = "FILE"\nmodel_reasoning_effort = "medium" ${MARK}\nmodel_context_window = 272000 ${MARK}\n${noSearch}`;

  test("C1 every GPT model on sale has an entry", () => {
    // Typed out, not read from the source: a model added to the offer is added in both.
    expect(Object.keys(MODELS).sort()).toEqual(["gpt-6-luna", "gpt-6.1-terra", "gpt-6.2-sol", "gpt-6.3-astra"]);
  });

  test("C2 the pinned Codex is the one the list was compared with", () => {
    const pin = /^CODEX_VERSION=(.+)$/m.exec(readFileSync(resolve(import.meta.dir, "../versions.env"), "utf8"))![1];
    if (pin !== COMPARED_WITH) {
      throw new Error(
        `CODEX_VERSION is ${pin}, and src/codex_models.ts was compared with ${COMPARED_WITH}. The entries there REPLACE Codex's own.\n` +
          `Read codex-rs/models-manager/models.json at tag rust-v${pin} of openai/codex: for each model in MODELS that it has, take the entry\n` +
          "from there (a newer SOURCES release), or remove the whole file when it has them all. Then measure a first request and set COMPARED_WITH.",
      );
    }
  });

  test("C3 the list has OpenAI's entries, each from its release, without the tools that reach nobody; a missing one fails the build", () => {
    const entry = (slug: string, from: string) => ({ slug, from, nested: { b: [1, null], a: "\u00e9" }, experimental_supported_tools: ["clock", "send_message_to_user_async", "send_user_message_async", "request_user_input_async", "z"] });
    const source = (from: string) => JSON.stringify({ models: ["other", ...Object.keys(MODELS)].map((s) => entry(s, from)) }, null, 2);
    const sources = Object.fromEntries(Object.keys(SOURCES).map((r) => [r, source(r)])) as Record<keyof typeof SOURCES, string>;
    expect(JSON.parse(assembleModels(sources))).toEqual({
      models: Object.entries(MODELS).map(([s, r]) => ({ ...entry(s, r), experimental_supported_tools: ["clock", "z"] })),
    });
    expect(() => assembleModels({ ...sources, "rust-v0.180.0": '{"models":[]}' })).toThrow("rust-v0.180.0 has no gpt-6.2-sol");
  });

  test("C4 with a good list a start on credits points Codex at it, before Codex runs", async () => {
    const s = setup(good);
    const c = fakeCodex();
    const atLogin: (string | null)[] = [];
    const io = { ...c.io, feed: async (...a: Parameters<CodexLoginIo["feed"]>) => (atLogin.push(s.read()), await c.io.feed(...a)) };
    expect(await ensureRelayLogin(A, io, s.opts, SOL)).toBe("ready");
    expect(atLogin).toEqual([ours + quiet]);
    expect(s.read()).toBe(relayLines + ours + quiet);
    expect(c.logs.join()).not.toContain("model list");
    // A restart changes nothing.
    expect(await ensureRelayLogin(A, c.io, s.opts, SOL)).toBe("ready");
    expect(s.read()).toBe(relayLines + ours + quiet);
    expect(statSync(join(s.home, "config.toml")).mode & 0o777).toBe(0o600);
  });

  test("C5 a missing, broken or empty list, or one without the model: the agent starts without it, and one line says so", async () => {
    for (const [list, why] of [
      [null, "it can't be read (ENOENT)"],
      [good.slice(0, 40), "it is not JSON"],
      ["", "it is not JSON"],
      ["null", "it lists no models"],
      ['{"models":[]}', "it lists no models"],
      ['{"models":{}}', "it lists no models"],
      ['{"models":[null,{"slug":"gpt-6-luna"}]}', "it has no entry for gpt-6.2-sol"],
    ] as const) {
      // An earlier start wrote the lines; the owner's own stay.
      const s = setup(list, `${relayLines}${ours}approval_policy = "never"\n`);
      const c = fakeCodex();
      const atLogin: (string | null)[] = [];
      const io = { ...c.io, feed: async (...a: Parameters<CodexLoginIo["feed"]>) => (atLogin.push(s.read()), await c.io.feed(...a)) };
      expect(modelsFileProblem("gpt-6.2-sol", s.file)).toBe(why);
      expect(await ensureRelayLogin(A, io, s.opts, SOL)).toBe("ready");
      expect({ why, atLogin }).toEqual({ why, atLogin: [`${noSearch}${quiet}${relayLines}approval_policy = "never"\n`] });
      expect(s.read()).toBe(`${relayLines}${noSearch}${quiet}approval_policy = "never"\n`);
      expect(c.logs.filter((l) => l.includes("without Burrow's model list"))).toEqual([`agent ${A}: Codex runs without Burrow's model list ${s.file}: ${why}`]);
    }
  });

  test("C6 the owner's effort wins, and a smaller window; a larger window does not", () => {
    const owner = 'model_reasoning_effort = "high"\nmodel_context_window = 100_000\n';
    expect(setCreditsLines(owner, { list: "/f" })).toBe(`model_catalog_json = "/f"\n${noSearch}${owner}`);
    expect(setCreditsLines("model_context_window = 500000\n", { list: "/f" })).toBe(
      `model_catalog_json = "/f"\nmodel_reasoning_effort = "medium" ${MARK}\nmodel_context_window = 272000 ${MARK}\n${noSearch}`,
    );
    // A table's keys are its own.
    const table = '[profiles.x]\nmodel_reasoning_effort = "high"\nmodel_catalog_json = "/mine"\n';
    expect(setCreditsLines(table, { list: "/f" })).toBe(`${ours.replace("FILE", "/f")}${table}`);
    // One key twice is a config Codex refuses.
    const twice = setCreditsLines('"model_catalog_json" = "/mine"\nmodel = "m"\n', { list: "/f" });
    expect(twice.match(/model_catalog_json/g)).toHaveLength(1);
  });

  test("C7 leaving credits takes out Burrow's lines and nothing else, before Codex runs", async () => {
    const s = setup(good, `${relayLines}${ours}# mine\nmodel_verbosity = "low"\n\n[profiles.x]\nmodel_context_window = 272000\n`);
    const c = fakeCodex();
    const atStatus: (string | null)[] = [];
    const io = { ...c.io, exitCode: async () => (atStatus.push(s.read()), 0) };
    expect(await ensureCodexLogin(A, io, s.opts)).toBe(true);
    const left = `${quiet}${relayLines}# mine\nmodel_verbosity = "low"\n\n[profiles.x]\nmodel_context_window = 272000\n`;
    expect(atStatus).toEqual([left]);
    // And back on credits.
    expect(await ensureRelayLogin(A, c.io, s.opts, SOL)).toBe("ready");
    expect(s.read()).toContain(ours);
  });

  test("C8 an agent with its own login never gets the list, and an owner's lines stay as they are", async () => {
    const own = 'web_search = "live"\nmodel_catalog_json = "/home/me/models.json"\r\nmodel_reasoning_effort = "low"\nmodel_context_window = 400000';
    for (const config of [undefined, own, `${quiet}${own}`, `[analytics]\nenabled = true\n`]) {
      const s = setup(good, config);
      const path = join(s.home, "config.toml");
      const before = config === undefined ? null : statSync(path).ino;
      expect(await ensureCodexLogin(A, { ...fakeCodex().io, exitCode: async () => 0 }, s.opts)).toBe(true);
      const settled = config?.includes("analytics") ?? false;
      expect(s.read()).toBe(settled ? config! : quiet + (config ?? ""));
      // A file that needs no change is not written again.
      if (settled) expect(statSync(path).ino).toBe(before!);
    }
  });

  test("C10 web search is off on credits, once, whatever the owner wrote, and with no list too", () => {
    for (const list of ["/f", null]) {
      const text = setCreditsLines('web_search = "live"\n[tools]\nweb_search = true\n', { list });
      expect(text.match(/^web_search.*$/gm)).toEqual([noSearch.trim(), "web_search = true"]);
      expect(text.indexOf(noSearch)).toBeLessThan(text.indexOf("[tools]"));
    }
  });

  test("C11 a conversation from before the list keeps its effort: the bridge gets it as an argument", async () => {
    const bridge = async (s: ReturnType<typeof setup>, relay: CodexRelay | null) => {
      let argv: string[] = [];
      const io = { ...fakeCodex().io, exitCode: async () => 0 };
      const runner: RunnerIo = { spawn: async () => ({ exitCode: 0, stdout: "" }), sleep: async () => {}, log: () => {}, stopping: () => false };
      await runCodexAgent(runner, io, A, s.opts, async (a) => ((argv = a), 0), undefined, undefined, relay);
      return argv;
    };
    expect(await bridge(setup(good), SOL)).toEqual([...CODEX_BRIDGE, "--effort", "medium"]);
    expect(await bridge(setup(good, 'model_reasoning_effort = "high"\n[x]\n'), SOL)).toEqual([...CODEX_BRIDGE, "--effort", "high"]);
    // Without the list Codex sends none, as before; an own login's is its own business.
    expect(await bridge(setup(null), SOL)).toEqual(CODEX_BRIDGE);
    expect(await bridge(setup(good, 'model_reasoning_effort = "high"\n'), null)).toEqual(CODEX_BRIDGE);
  });

  test("C9 no provider entry and no retry key is ever written", () => {
    const text = setRelayConfig(setCreditsLines("", { list: "/f" }), SOL);
    expect(text).not.toContain("[");
    expect(text).not.toMatch(/provider|retr/);
  });
});

describe("Codex sends no analytics, unless the owner says so (task 01a2ad90)", () => {
  const parsed = (text: string) => (Bun.TOML.parse(text) as { analytics?: { enabled?: unknown } }).analytics;

  test("A1 the line switches it off at the top level, once, and a second start changes nothing", () => {
    for (const text of ["", 'model = "m"\n', '[profiles.x]\nanalytics = "a table\'s own"\n', "# analytics\n[tools]\nx = 1\n"]) {
      const once = setNoAnalytics(text);
      expect(once).toBe(`${NO_ANALYTICS}\n${text}`);
      expect(parsed(once)).toEqual({ enabled: false });
      expect(setNoAnalytics(once)).toBe(once);
    }
  });

  test("A2 an owner's own entry of any shape stays alone, also when Burrow's line was there first", () => {
    for (const own of [
      "[analytics]\nenabled = true\n",
      "[analytics]\n",
      "  [ analytics ] # mine\r\nenabled = true\r\n",
      '["analytics"]\nenabled = true\n',
      "['analytics']\nenabled = false\n",
      "[analytics.more]\nx = 1\n",
      "analytics.enabled = true\n",
      'analytics . "enabled" = true\n',
      "analytics = { enabled = true }\n",
      '"analytics".enabled = true\n',
      // Burrow's own line, switched on by the owner.
      `${NO_ANALYTICS.replace("false", "true")}\n`,
    ]) {
      const text = `model = "m"\n${own}`;
      expect({ own, now: setNoAnalytics(text) }).toEqual({ own, now: text });
      expect({ own, now: setNoAnalytics(`${NO_ANALYTICS}\n${text}`) }).toEqual({ own, now: text });
    }
  });

  test("A3 both kinds of agent have it before Codex runs", async () => {
    for (const relay of [RELAY, null]) {
      const home = tmpHome();
      const seen: unknown[] = [];
      const look = () => seen.push(parsed(readFileSync(join(home, "config.toml"), "utf8")));
      const io = { ...fakeCodex().io, feed: async () => (look(), 0), exitCode: async () => (look(), 0) };
      if (relay !== null) await ensureRelayLogin(A, io, opts(home), relay);
      else await ensureCodexLogin(A, io, opts(home));
      expect(seen.length).toBeGreaterThan(0);
      expect(seen.every((a) => JSON.stringify(a) === '{"enabled":false}')).toBe(true);
      expect(parsed(readFileSync(join(home, "config.toml"), "utf8"))).toEqual({ enabled: false });
    }
  });
});
