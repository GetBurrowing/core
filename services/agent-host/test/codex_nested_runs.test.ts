/**
 * The two settings a Codex run needs that an agent starts itself, in the
 * agent's own config.toml (core task 01a2a5fc). The container has them in its
 * image, so this is for full_machine hosts. With the real Codex on Ubuntu:
 * test/live/nested_runs_on_a_host.ts.
 */
import { describe, expect, test } from "bun:test";
import { existsSync, lstatSync, mkdtempSync, readFileSync, readdirSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  addNestedRunDefaults,
  readRelayConfig,
  setRelayConfig,
  writeNestedRunDefaults,
  NESTED_RUN_DEFAULTS,
  type CodexLoginIo,
} from "../src/codex_login.ts";
import { runCodexAgent, type RunnerIo } from "../src/runner.ts";

const BOTH = 'sandbox_mode = "danger-full-access"\napproval_policy = "never"\n';
const RELAY = { key: "brk_FAKE", baseUrl: "https://core.example/api/agents/llm/openai/v1", model: "credits-model" };
const MACHINE = readFileSync(resolve(import.meta.dir, "..", "packaging", "codex-config.toml"), "utf8");
const dir = () => mkdtempSync(join(tmpdir(), "codex-nested-"));
const NONE = "/nowhere/config.toml";

describe("addNestedRunDefaults", () => {
  test("written when absent, and nothing else", () => {
    expect(addNestedRunDefaults("", null)).toBe(BOTH);
    expect(Bun.TOML.parse(BOTH)).toEqual({ ...NESTED_RUN_DEFAULTS });
    // Never a provider entry or a retry key.
    expect(BOTH).not.toMatch(/model_providers|retr/);
  });

  test("not over an existing value, and only the absent one of the two", () => {
    expect(addNestedRunDefaults('sandbox_mode = "read-only"\napproval_policy = "on-request"\n', null)).toBeNull();
    expect(addNestedRunDefaults('sandbox_mode = "read-only"\n', null)).toBe('sandbox_mode = "read-only"\napproval_policy = "never"\n');
    expect(addNestedRunDefaults('"approval_policy" = "on-request" # mine\n', null)).toBe('"approval_policy" = "on-request" # mine\nsandbox_mode = "danger-full-access"\n');
    // Codex's other way to set the sandbox.
    expect(addNestedRunDefaults('default_permissions = ":read-only"\n', null)).toBe('default_permissions = ":read-only"\napproval_policy = "never"\n');
  });

  test("a second start changes nothing", () => {
    const once = addNestedRunDefaults('model = "m"\n', null)!;
    expect(once).toBe(`model = "m"\n${BOTH}`);
    expect(addNestedRunDefaults(once, null)).toBeNull();
  });

  test("the relay's lines stay lines 1 and 2, and leaving credits still finds them", () => {
    const hand = '# notes\npersonality = "x"\n\n[projects."/a"]\ntrust_level = "trusted"\nsandbox_mode = "inside a table"\n';
    const text = addNestedRunDefaults(setRelayConfig(hand, RELAY), null)!;
    expect(text.split("\n").slice(0, 2)).toEqual([`openai_base_url = "${RELAY.baseUrl}"`, 'model = "credits-model"']);
    expect(text).toContain(`personality = "x"\n\n${BOTH}[projects."/a"]\n`);
    // Without its note, as for an agent that left before there was one.
    expect(readRelayConfig(text, null)).toEqual({ base: "ours", text: hand.replace("[projects", `${BOTH}[projects`) });
    // The next start on credits keeps them, and adds nothing.
    expect(addNestedRunDefaults(setRelayConfig(text, RELAY), null)).toBeNull();
  });

  test("every other byte stays: no last newline, CRLF", () => {
    expect(addNestedRunDefaults('a = 1', null)).toBe(`a = 1\n${BOTH}`);
    expect(addNestedRunDefaults('a = 1\r\n[t]\r\nb = 2', null)).toBe(`a = 1\r\n${BOTH.replaceAll("\n", "\r\n")}[t]\r\nb = 2`);
  });

  test("a machine-wide setting counts as set: the container's agents get nothing, and an admin's file is respected", () => {
    expect(addNestedRunDefaults("", MACHINE)).toBeNull();
    expect(addNestedRunDefaults("", 'sandbox_mode = "workspace-write"\n')).toBe('approval_policy = "never"\n');
  });

  test("a file that isn't TOML, or that the lines would damage, is left alone", () => {
    expect(addNestedRunDefaults("this is not toml", null)).toBeNull();
    // A line inside the text looks like a table: the settings would land in the text.
    expect(addNestedRunDefaults('notes = """\n[not a table]\n"""\n', null)).toBeNull();
  });
});

describe("writeNestedRunDefaults", () => {
  test("a new file is the agent's alone, an existing one keeps its mode, and nothing is left behind", () => {
    const home = dir();
    const path = join(home, "config.toml");
    writeNestedRunDefaults(home, () => {}, NONE);
    expect(readFileSync(path, "utf8")).toBe(BOTH);
    expect(statSync(path).mode & 0o777).toBe(0o600);
    writeFileSync(path, "a = 1\n", { mode: 0o600 });
    const before = statSync(path).mode;
    writeNestedRunDefaults(home, () => {}, NONE);
    expect(statSync(path).mode).toBe(before);
    const written = lstatSync(path).ino;
    writeNestedRunDefaults(home, () => {}, NONE);
    expect(lstatSync(path).ino).toBe(written);
    expect(readdirSync(home)).toEqual(["config.toml"]);
  });

  test("a link is left alone, and a home that isn't there is no error", () => {
    const home = dir();
    const target = join(dir(), "elsewhere.toml");
    writeFileSync(target, "a = 1\n");
    symlinkSync(target, join(home, "config.toml"));
    const logs: string[] = [];
    writeNestedRunDefaults(home, (l) => logs.push(l), NONE);
    expect(readFileSync(target, "utf8")).toBe("a = 1\n");
    expect(lstatSync(join(home, "config.toml")).isSymbolicLink()).toBe(true);
    writeNestedRunDefaults("/nowhere/.codex", (l) => logs.push(l), NONE);
    expect(logs).toHaveLength(2);
  });
});

describe("the runner", () => {
  test("adds them after the login and before the bridge, for credits and for an own login", async () => {
    for (const relay of [RELAY, null]) {
      const home = dir();
      const order: string[] = [];
      const login: CodexLoginIo = {
        start: () => ({ exited: Promise.resolve(0), kill: () => {} }),
        exitCode: async () => 0,
        loginStatus: async () => ({ exitCode: 0, stderr: "Logged in using ChatGPT\n" }),
        feed: async () => (order.push("login"), 0),
        writeStatus: () => {},
        now: () => 0,
        sleep: async () => {},
        log: () => {},
        stopping: () => false,
      };
      const io: RunnerIo = { spawn: async () => ({ exitCode: 0, stdout: "" }), sleep: async () => {}, log: () => {}, stopping: () => false };
      const seen: string[] = [];
      const bridge = async () => (order.push("bridge"), seen.push(readFileSync(join(home, "config.toml"), "utf8")), 0);
      const nested = (h: string, log: (l: string) => void) => (order.push("settings"), writeNestedRunDefaults(h, log, NONE));
      await runCodexAgent(io, login, "a", { codexBin: "codex", codexHome: home, env: {} }, bridge, undefined, undefined, relay, undefined, nested);
      expect(order).toEqual(relay ? ["login", "settings", "bridge"] : ["settings", "bridge"]);
      expect(seen[0]).toBe(relay ? `openai_base_url = "${RELAY.baseUrl}"\nmodel = "credits-model"\n${BOTH}` : BOTH);
    }
  });

  test("the real run uses it, and an openai_compatible agent never gets there", () => {
    const source = readFileSync(resolve(import.meta.dir, "..", "src", "runner.ts"), "utf8");
    expect(source).toContain("SESSION, relay, undefined, writeNestedRunDefaults)");
    const main = source.slice(source.indexOf("if (import.meta.main)"));
    expect(main.indexOf("runPiAgent(")).toBeGreaterThan(-1);
    expect(main.indexOf("runPiAgent(")).toBeLessThan(main.indexOf("runCodexAgent("));
    expect(existsSync(resolve(import.meta.dir, "..", "src", "pi_runner.ts"))).toBe(true);
    expect(readFileSync(resolve(import.meta.dir, "..", "src", "pi_runner.ts"), "utf8")).not.toContain("NestedRun");
  });
});
