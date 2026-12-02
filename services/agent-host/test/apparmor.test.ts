/**
 * The bwrap AppArmor profile exists only while an `openai_compatible` agent
 * is enabled (core task 01a2337d stage 4, apparmor.ts). A fake file system
 * and runner stand in for /etc/apparmor.d, the sysctl and apparmor_parser.
 *
 * Mutant this names: write the profile unconditionally (whatever `enabled`
 * says) -> "disabled: a host with no sandboxed agent is left exactly as it
 * was" and "removing the last sandboxed agent removes the profile".
 */
import { describe, expect, test } from "bun:test";
import type { Runner } from "../src/exec.ts";
import {
  BWRAP_APPARMOR,
  BWRAP_APPARMOR_PATH,
  USERNS_SYSCTL,
  reconcileBwrapProfile,
  sandboxedAgentEnabled,
  type ProfileFs,
} from "../src/apparmor.ts";

function fakeFs(files: Record<string, string>): ProfileFs & { files: Map<string, string> } {
  const map = new Map(Object.entries(files));
  return {
    files: map,
    exists: (p) => map.has(p),
    read: (p) => map.get(p) ?? null,
    write: (p, t) => void map.set(p, t),
    remove: (p) => void map.delete(p),
  };
}

function fakeRunner(): Runner & { calls: string[][] } {
  const calls: string[][] = [];
  return {
    calls,
    async run(argv) {
      calls.push(argv);
      return { exitCode: 0, stdout: "", stderr: "" };
    },
  };
}

const RESTRICTED = { [USERNS_SYSCTL]: "1\n" };
const env = (harness: string) => ({ BURROW_AGENT_ID: "x", BURROW_AGENT_HARNESS: harness });

describe("the bwrap AppArmor profile follows the sandboxed agents", () => {
  test("the profile grants userns to /usr/bin/bwrap only", () => {
    expect(BWRAP_APPARMOR).toContain("profile burrow-bwrap /usr/bin/bwrap flags=(unconfined)");
    expect(BWRAP_APPARMOR).toContain("  userns,\n");
  });

  test("enabled: a sandboxed agent writes and loads the profile", async () => {
    const fs = fakeFs({ ...RESTRICTED });
    const runner = fakeRunner();
    expect(await reconcileBwrapProfile({ runner, log: () => {}, fs }, true)).toBe("written");
    expect(fs.files.get(BWRAP_APPARMOR_PATH)).toBe(BWRAP_APPARMOR);
    expect(runner.calls).toEqual([["apparmor_parser", "-r", BWRAP_APPARMOR_PATH]]);
    // Idempotent: a second start changes nothing.
    expect(await reconcileBwrapProfile({ runner, log: () => {}, fs }, true)).toBe("kept");
    expect(runner.calls.length).toBe(1);
  });

  test("disabled: a host with no sandboxed agent is left exactly as it was", async () => {
    const fs = fakeFs({ ...RESTRICTED });
    const before = new Map(fs.files);
    const runner = fakeRunner();
    expect(await reconcileBwrapProfile({ runner, log: () => {}, fs }, false)).toBe("absent");
    expect(fs.files).toEqual(before);
    expect(fs.exists(BWRAP_APPARMOR_PATH)).toBe(false);
    expect(runner.calls).toEqual([]);
  });

  test("removing the last sandboxed agent removes the profile", async () => {
    const fs = fakeFs({ ...RESTRICTED });
    const runner = fakeRunner();
    await reconcileBwrapProfile({ runner, log: () => {}, fs }, true);
    expect(fs.exists(BWRAP_APPARMOR_PATH)).toBe(true);

    expect(await reconcileBwrapProfile({ runner, log: () => {}, fs }, false)).toBe("removed");
    expect(fs.exists(BWRAP_APPARMOR_PATH)).toBe(false);
    expect(runner.calls.at(-1)).toEqual(["apparmor_parser", "-R", BWRAP_APPARMOR_PATH]);
    expect(fs.files).toEqual(new Map(Object.entries(RESTRICTED)));
  });

  test("where the kernel does not restrict user namespaces, nothing is written", async () => {
    const fs = fakeFs({ [USERNS_SYSCTL]: "0\n" });
    const runner = fakeRunner();
    expect(await reconcileBwrapProfile({ runner, log: () => {}, fs }, true)).toBe("not_restricted");
    expect(fs.exists(BWRAP_APPARMOR_PATH)).toBe(false);
    expect(runner.calls).toEqual([]);
    // No sysctl at all (an older kernel) reads the same.
    expect(await reconcileBwrapProfile({ runner, log: () => {}, fs: fakeFs({}) }, true)).toBe("not_restricted");
  });

  test("enabled means some agent's env names openai_compatible", () => {
    const envs: Record<string, Record<string, string> | null> = {
      a: env("claude_code"),
      b: env("codex"),
      c: null,
      d: env("openai_compatible"),
    };
    expect(sandboxedAgentEnabled(["a", "b", "c", "d"], (id) => envs[id] ?? null)).toBe(true);
    expect(sandboxedAgentEnabled(["a", "b", "c"], (id) => envs[id] ?? null)).toBe(false);
    expect(sandboxedAgentEnabled([], () => null)).toBe(false);
  });
});
