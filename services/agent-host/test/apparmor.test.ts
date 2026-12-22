/**
 * The bwrap AppArmor profile exists only while an `openai_compatible` agent
 * is enabled (core task 01a2337d stage 4, apparmor.ts). A fake file system
 * and runner stand in for /etc/apparmor.d, the sysctl and apparmor_parser.
 *
 * Mutant this names: write the profile unconditionally (whatever `enabled`
 * says) -> "disabled: a host with no sandboxed agent is left exactly as it
 * was" and "removing the last sandboxed agent removes the profile". Never
 * unload it -> "the profile goes with the last agent that is up".
 */
import { describe, expect, test } from "bun:test";
import { SecretRegistry, type Runner } from "../src/exec.ts";
import { sandboxedAgentsUp, stopAgent, type AgentsDeps } from "../src/agents.ts";
import { Host } from "../src/host.ts";
import {
  BWRAP_APPARMOR,
  BWRAP_APPARMOR_PATH,
  USERNS_SYSCTL,
  reconcileBwrapProfile,
  BwrapProfile,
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
});

describe("who needs the profile (agents.ts, BwrapProfile)", () => {
  const P = "01a29ad3-0000-7000-8000-0000000000a1";
  const Q = "01a29ad3-0000-7000-8000-0000000000a2";
  const C = "01a29ad3-0000-7000-8000-0000000000c1";
  const envs: Record<string, string> = { [P]: "openai_compatible", [Q]: "openai_compatible", [C]: "claude_code" };

  /** A host with these units; every env file stays, as on a real host after a delete. */
  function setup(units: Record<string, string>) {
    const fs = fakeFs({ ...RESTRICTED });
    const parser: string[] = [];
    const runner: Runner = {
      async run(argv) {
        if (argv[0] === "apparmor_parser") parser.push(argv[1]!);
        const id = Object.keys(units).find((i) => argv.some((a) => a.includes(i)));
        if (argv[1] === "stop" && id !== undefined) units[id] = "inactive";
        return { exitCode: 0, stdout: argv[1] === "show" && id !== undefined ? `ActiveState=${units[id]}\nSubState=x\n` : "", stderr: "" };
      },
    };
    const profile = new BwrapProfile({ runner, log: () => {}, fs }, async () => (await sandboxedAgentsUp(runner, Object.keys(units), (id) => env(envs[id]!))).length > 0);
    const deps: AgentsDeps = { runner, secrets: new SecretRegistry(), runnerCommand: [], log: () => {}, bwrapProfile: profile, execFs: { install: () => {}, remove: () => {} } };
    return { fs, parser, units, runner, profile, deps, loaded: () => fs.exists(BWRAP_APPARMOR_PATH) };
  }

  test("up, or about to be restarted by systemd, needs it; stopped, failed, or another harness does not", async () => {
    const table = [
      [{ [P]: "active" }, true],
      [{ [P]: "activating" }, true],
      [{ [P]: "deactivating" }, true],
      // A state that could not be read never takes it away.
      [{ [P]: "" }, true],
      [{ [P]: "inactive" }, false],
      [{ [P]: "failed" }, false],
      [{ [C]: "active" }, false],
      [{ [P]: "inactive", [Q]: "active" }, true],
      [{}, false],
    ] as const;
    for (const [units, want] of table) {
      const h = setup({ ...units });
      await h.profile.reconcile();
      expect([units, h.loaded()]).toEqual([units, want]);
    }
  });

  test("the profile goes with the last agent that is up, though every env file is still there", async () => {
    const h = setup({ [P]: "active", [Q]: "active", [C]: "active" });
    await h.profile.reconcile();
    await stopAgent(h.deps, P);
    expect(h.loaded()).toBe(true);
    await stopAgent(h.deps, Q);
    expect(h.loaded()).toBe(false);
    expect(h.parser).toEqual(["-r", "-R"]);
    // A restart of the host finds two stopped agents, or two deleted ones.
    await h.profile.reconcile();
    expect(h.loaded()).toBe(false);
  });

  test("a start loads it before the unit, and keeps it while another agent stops", async () => {
    const h = setup({ [P]: "inactive", [Q]: "active" });
    let during = false;
    await h.profile.whileStarting(P, async () => {
      expect(h.loaded()).toBe(true);
      await stopAgent(h.deps, Q);
      during = h.loaded();
      h.units[P] = "active";
    });
    expect(during).toBe(true);
    await h.profile.reconcile();
    expect(h.loaded()).toBe(true);
  });

  test("a start that begins while a stop is being worked out is not lost to it", async () => {
    const h = setup({ [P]: "inactive", [Q]: "inactive" });
    const before = h.profile.reconcile();
    const started = h.profile.whileStarting(P, async () => h.loaded());
    await before;
    expect(await started).toBe(true);
  });

  test("a start that fails lets go of it", async () => {
    const h = setup({ [P]: "inactive" });
    await expect(h.profile.whileStarting(P, async () => Promise.reject(new Error("no")))).rejects.toThrow("no");
    await h.profile.reconcile();
    expect(h.loaded()).toBe(false);
  });

  test("the watch lets it go when the last agent goes down by itself", async () => {
    const h = setup({ [P]: "active" });
    const host = new Host(h.deps, { push: async () => "ok" }, "full_machine");
    await h.profile.reconcile();
    await host.watch([P]);
    expect(h.loaded()).toBe(true);
    h.units[P] = "failed";
    await host.watch([P]);
    expect(h.loaded()).toBe(false);

    // One the start itself already reported down is let go too.
    h.units[P] = "active";
    await h.profile.reconcile();
    h.units[P] = "failed";
    await host.report(await host.observe(P), true);
    expect(h.loaded()).toBe(true);
    await host.watch([P]);
    expect(h.loaded()).toBe(false);
  });
});
