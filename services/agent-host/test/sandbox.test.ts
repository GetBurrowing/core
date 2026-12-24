/**
 * The sandboxed `openai_compatible` harness (core task 01a2337d stage 3),
 * pure parts: the user and group, the drop-in, the start payload and env
 * file, the bwrap argv, the fail-closed runner, the observed state, the auth
 * answer, and the output redaction. The real sandbox is measured in
 * test/isolation (AGENT_HOST_ISOLATION=1).
 *
 * The first block pins Claude Code and Codex: their drop-in, template, user
 * and group commands and runner are byte-identical to main's (goldens in
 * test/fixtures/main_golden, recorded from main 55691f0ab before this stage).
 */
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import type { Runner } from "../src/exec.ts";
import { SecretRegistry } from "../src/exec.ts";
import { AGENTS_GROUP, SANDBOX_GROUP, SANDBOX_SOCKET_DIR, SANDBOX_WORKSPACE, SANDBOXED_HARNESS } from "../src/ids.ts";
import { PACKAGED_RUNNER, PERMANENT_EXIT_CODES, dropIn, templateUnit } from "../src/units.ts";
import { ensureAgentUser } from "../src/users.ts";
import {
  PI_ENV_FILE_NAMES,
  SUPPORTED_HARNESSES,
  installMcpUrl,
  observePi,
  parseShow,
  parseStart,
  renderEnvFile,
  renderPiEnvFile,
} from "../src/agents.ts";
import { parseEnvFile, piAuthResult } from "../src/auth.ts";
import { ENDPOINT_SCRUBS, redactPane, redactSandboxedOutput, scrubEndpointText } from "../src/pane.ts";
import {
  SANDBOX_EXEC_MODE,
  cannotExecute,
  installSandboxExec,
  noexecMount,
  sandboxExecProblem,
  type ExecFs,
  type ExecStat,
} from "../src/sandbox_exec.ts";
import { refreshSandboxExecs, restartUnit, startUnit, stopAgent, type StartCommand } from "../src/agents.ts";
import { ENV_DIR, RUN_DIR, sandboxExecFile } from "../src/ids.ts";
import { SELF_TEST, SELF_TEST_OK, passwdFor, sandboxArgv, sandboxScript, selfTestProbes, selfTestVerdict, type PathKind } from "../src/sandbox.ts";
import { CONFIG_INVALID_EXIT, SANDBOX_UNAVAILABLE_EXIT, SCRIPT_MISSING_EXIT, SELF_TEST_ENV, livePiRunnerIo, bridgeArgv, runPiAgent, type PiRunnerIo, type PiRunnerState } from "../src/pi_runner.ts";
import { Host, type AuthDeps, type Transport } from "../src/host.ts";

const A = "01a10322-e24f-7001-8356-98259d347cbe";
const ROOT = resolve(import.meta.dir, "..");
const golden = (name: string) => readFileSync(resolve(import.meta.dir, "fixtures", "main_golden", name), "utf8");

/** The fake runner the goldens were recorded with. */
function recorder(opts: { exists: boolean; primary?: string; groups?: string } = { exists: false }) {
  const calls: string[][] = [];
  const runner: Runner = {
    run: async (argv) => {
      calls.push(argv);
      const [cmd, ...a] = argv;
      const ok = (stdout = "") => ({ exitCode: 0, stdout, stderr: "" });
      if (cmd === "getent") return { exitCode: opts.exists || a[0] === "group" ? 0 : 2, stdout: "", stderr: "" };
      if (cmd === "stat") return ok("directory 1001");
      if (cmd === "id" && a[0] === "-gn") return ok(`${opts.primary ?? SANDBOX_GROUP}\n`);
      if (cmd === "id" && a[0] === "-Gn") return ok(`${opts.groups ?? SANDBOX_GROUP}\n`);
      if (cmd === "id") return ok("1001\n");
      return ok();
    },
  };
  return { calls, runner };
}

describe("Claude Code and Codex are byte-identical to main", () => {
  test("the template unit (shared by every harness)", () => {
    expect(templateUnit(PACKAGED_RUNNER)).toBe(golden("template.service"));
    expect(readFileSync(resolve(ROOT, "packaging", "burrow-agent@.service"), "utf8")).toBe(golden("template.service"));
  });

  test("the drop-in, user and group, for claude_code, codex and no harness", () => {
    for (const h of [undefined, "claude_code", "codex"]) expect(dropIn(A, h)).toBe(golden("drop-in.conf"));
    expect(golden("drop-in.conf")).toContain(`Group=${AGENTS_GROUP}\n`);
  });

  test("ensureAgentUser runs exactly main's commands for a new and an existing user", async () => {
    for (const exists of [false, true]) {
      const r = recorder({ exists });
      await ensureAgentUser(r.runner, A);
      expect(`${JSON.stringify(r.calls, null, 1)}\n`).toBe(golden(`ensure-user-${exists ? "existing" : "new"}.json`));
    }
  });

  test("runner.ts is main's runner.ts with lines added, none changed or removed", () => {
    const main = golden("runner.ts.txt").split("\n");
    const now = readFileSync(resolve(ROOT, "src", "runner.ts"), "utf8").split("\n");
    let i = 0;
    for (const line of now) if (i < main.length && line === main[i]) i++;
    expect(main.length - i).toBe(0);
    // The added lines are the sandboxed branch, its import and its doc only.
    const added = now.length - main.length;
    expect(added).toBeGreaterThan(0);
    expect(added).toBeLessThanOrEqual(12);
  });

  test("the claude_code and codex env file and start parse are unchanged", () => {
    expect(renderEnvFile(A, { ANTHROPIC_API_KEY: "sk-'x" }, "claude_code")).toBe(
      `# Managed by Suite's agent host. This agent's values only.\nBURROW_AGENT_ID=${A}\nBURROW_AGENT_HARNESS=claude_code\nANTHROPIC_API_KEY='sk-\\'x'\n`,
    );
    const start = { agent_id: A, runtime_id: "r-1", runtime_token: "t".repeat(43), harness: "codex", core_url: "http://core:4000", env: { X_Y: "1" } };
    expect(parseStart(start)).toMatchObject({ harness: "codex", env: { X_Y: "1" }, endpoint: null });
    // An endpoint sent with another harness is ignored, never carried.
    expect(parseStart({ ...start, endpoint: { base_url: "http://m:1/v1", model: "x" } })).toMatchObject({ endpoint: null });
  });
});

describe("the sandboxed agent's user, group and unit", () => {
  test("the harness is supported", () => {
    expect(SUPPORTED_HARNESSES.has(SANDBOXED_HARNESS)).toBe(true);
  });

  test("the drop-in: group burrow-sandboxed, no new privileges, permanent failures stop the unit", () => {
    const d = dropIn(A, SANDBOXED_HARNESS);
    expect(d).toContain(`Group=${SANDBOX_GROUP}\n`);
    expect(d).not.toContain(`Group=${AGENTS_GROUP}`);
    expect(d).toContain("User=agent-98259d347cbe\n");
    expect(d).toContain("NoNewPrivileges=yes\n");
    expect(d).toContain("RestartPreventExitStatus=2 3 4 5\n");
    // The codes the runner and burrow-cli's `burrow pi` exit with on a permanent failure.
    for (const code of [CONFIG_INVALID_EXIT, SANDBOX_UNAVAILABLE_EXIT, 2, 4]) expect(PERMANENT_EXIT_CODES).toContain(code as never);
    expect(PERMANENT_EXIT_CODES).not.toContain(1 as never);
  });

  test("the user is created in burrow-sandboxed, gets no linger, and the sudoers grant never names its group", async () => {
    const r = recorder({ exists: false });
    await ensureAgentUser(r.runner, A, SANDBOX_GROUP);
    const useradd = r.calls.find((c) => c[0] === "useradd")!;
    expect(useradd[useradd.indexOf("--gid") + 1]).toBe(SANDBOX_GROUP);
    expect(r.calls).toContainEqual(["getent", "group", SANDBOX_GROUP]);
    expect(r.calls.some((c) => c.includes(AGENTS_GROUP))).toBe(false);
    expect(r.calls.some((c) => c[0] === "loginctl")).toBe(false);
    expect(readFileSync(resolve(ROOT, "packaging", "sudoers-burrow-agents"), "utf8")).not.toContain(SANDBOX_GROUP);
  });

  test("a user an earlier harness put in burrow-agents is moved out of it", async () => {
    const r = recorder({ exists: true, primary: AGENTS_GROUP, groups: `${AGENTS_GROUP} ${SANDBOX_GROUP}` });
    await ensureAgentUser(r.runner, A, SANDBOX_GROUP);
    expect(r.calls).toContainEqual(["usermod", "-g", SANDBOX_GROUP, "agent-98259d347cbe"]);
    expect(r.calls).toContainEqual(["gpasswd", "-d", "agent-98259d347cbe", AGENTS_GROUP]);
    // POSITIVE CONTROL: a user already right is left alone.
    const ok = recorder({ exists: true });
    await ensureAgentUser(ok.runner, A, SANDBOX_GROUP);
    expect(ok.calls.some((c) => c[0] === "usermod" || c[0] === "gpasswd")).toBe(false);
  });
});

describe("the sandboxed agent's start and env file", () => {
  const KEY = "CANARY-endpoint-key-01a2337d-xxxxxxxxxxxxxxxx";
  const good = {
    agent_id: A,
    runtime_id: "burrow-native-1a2b",
    runtime_token: "t".repeat(43),
    harness: SANDBOXED_HARNESS,
    core_url: "https://burrow.example.test",
    env: { OPENAI_COMPATIBLE_API_KEY: KEY },
    endpoint: { base_url: "http://10.0.0.9:8080/v1/", model: "qwen3:8b" },
  };

  test("a valid start parses, its endpoint normalised", () => {
    expect(parseStart(good)).toMatchObject({ endpoint: { base_url: "http://10.0.0.9:8080/v1", model: "qwen3:8b" } });
    expect(parseStart({ ...good, env: {} })).toMatchObject({ env: {} });
  });

  test("an endpoint is required and checked; the key is the only env name core may send", () => {
    expect(parseStart({ ...good, endpoint: undefined })).toBe("endpoint is not an object");
    expect(parseStart({ ...good, endpoint: { base_url: "ftp://x/", model: "m" } })).toBe("endpoint.base_url is not an http(s) URL");
    expect(parseStart({ ...good, endpoint: { base_url: "http://u:p@x/", model: "m" } })).toBe("endpoint.base_url must not carry a user or password");
    expect(parseStart({ ...good, endpoint: { base_url: "http://x/", model: "a b" } })).toBe("endpoint.model is not a model id");
    expect(parseStart({ ...good, env: { ANTHROPIC_API_KEY: "x" } })).toBe("env name ANTHROPIC_API_KEY is not allowed for openai_compatible");
    expect(parseStart({ ...good, env: { BURROW_MCP_URL: "http://wrong.invalid/mcp" } })).toBeString();
  });

  test("the env file carries only allow-listed names, and BURROW_MCP_URL is this install's own", () => {
    const cmd = parseStart(good);
    if (typeof cmd === "string" || cmd.endpoint === null) throw new Error(String(cmd));
    const text = renderPiEnvFile({ ...cmd, endpoint: cmd.endpoint });
    const env = parseEnvFile(text);
    expect(Object.keys(env)).toEqual([...PI_ENV_FILE_NAMES]);
    expect(env.BURROW_MCP_URL).toBe("https://burrow.example.test/mcp");
    expect(env.BURROW_MCP_URL).toBe(installMcpUrl(good.core_url));
    expect(env.BURROW_AGENT_HARNESS).toBe(SANDBOXED_HARNESS);
    expect(env.OPENAI_COMPATIBLE_BASE_URL).toBe("http://10.0.0.9:8080/v1");
    expect(env.OPENAI_COMPATIBLE_MODEL).toBe("qwen3:8b");
    expect(env.OPENAI_COMPATIBLE_API_KEY).toBe(KEY);
    // No key: the name is absent, not empty.
    expect(Object.keys(parseEnvFile(renderPiEnvFile({ ...cmd, env: {}, endpoint: cmd.endpoint })))).not.toContain("OPENAI_COMPATIBLE_API_KEY");
  });
});

describe("the bwrap argv", () => {
  const layout: Record<string, PathKind> = {
    "/usr": { kind: "dir" },
    "/bin": { kind: "symlink", target: "usr/bin" },
    "/sbin": { kind: "symlink", target: "usr/sbin" },
    "/lib": { kind: "symlink", target: "usr/lib" },
    "/lib64": { kind: "symlink", target: "usr/lib64" },
    "/etc/alternatives": { kind: "dir" },
    "/etc/ld.so.cache": { kind: "file" },
    "/etc/ssl/certs/ca-certificates.crt": { kind: "file" },
  };
  const debian = (p: string): PathKind => layout[p] ?? { kind: "absent" };
  const spec = {
    workDir: "/home/agent-98259d347cbe/work",
    home: "/home/agent-98259d347cbe",
    socketDir: `/run/burrow-agents/${A}/pi`,
    passwd: `/run/burrow-agents/${A}/sandbox-passwd`,
    group: `/run/burrow-agents/${A}/sandbox-group`,
    statusFile: "/home/agent-98259d347cbe/work/.burrow-pi/status.json",
  };
  const argv = sandboxArgv(spec, debian);
  const pairs = (flag: string) => argv.flatMap((a, i) => (a === flag ? [[argv[i + 1], argv[i + 2]]] : []));

  test("every namespace is unshared, network included, and nothing can nest or outlive the bridge", () => {
    expect(argv[0]).toBe("/usr/bin/bwrap");
    for (const f of ["--unshare-all", "--unshare-user", "--disable-userns", "--die-with-parent", "--new-session"]) expect(argv).toContain(f);
    expect(argv).not.toContain("--share-net");
    expect(argv.join(" ")).toContain("--cap-drop ALL");
  });

  test("system paths are read-only, a merged-/usr symlink stays a symlink, absent paths are skipped", () => {
    expect(pairs("--ro-bind")).toContainEqual(["/usr", "/usr"]);
    expect(pairs("--symlink")).toContainEqual(["usr/bin", "/bin"]);
    expect(argv).not.toContain("/lib32");
    expect(pairs("--ro-bind")).toContainEqual(["/etc/ssl/certs/ca-certificates.crt", "/etc/ssl/certs/ca-certificates.crt"]);
    expect(pairs("--ro-bind")).toContainEqual([spec.passwd, "/etc/passwd"]);
  });

  test("the only writable host paths are the work dir at /workspace and the socket dir", () => {
    expect(pairs("--bind")).toEqual([
      [spec.workDir, SANDBOX_WORKSPACE],
      [spec.socketDir, SANDBOX_SOCKET_DIR],
    ]);
    expect(pairs("--ro-bind-try")).toEqual([[spec.statusFile, `${SANDBOX_WORKSPACE}/.burrow-pi/status.json`]]);
    expect(pairs("--tmpfs").map((p) => p[0])).toEqual(["/tmp", spec.home]);
    const sources = [...pairs("--bind"), ...pairs("--ro-bind"), ...pairs("--ro-bind-try")].map((p) => p[0]!);
    for (const hidden of ["/etc/burrow-agents", "/home", "/run", "/proc", "/etc", "/"]) expect(sources).not.toContain(hidden);
    expect(argv.slice(-8)).toEqual(["--chdir", SANDBOX_WORKSPACE, "--setenv", "HOME", spec.home, "--setenv", "TMPDIR", "/tmp"]);
  });

  test("the two mutations are exactly what they say (used only by the isolation mutants)", () => {
    expect(sandboxArgv(spec, debian, { shareNet: true })).toContain("--share-net");
    expect(sandboxArgv(spec, debian, { showEnvDir: true }).join(" ")).toContain("--ro-bind /etc/burrow-agents /etc/burrow-agents");
  });

  test("the script execs bwrap then the bridge's command, quoting every path", () => {
    const s = sandboxScript(["/usr/bin/bwrap", "--bind", "/a b", "/workspace"]);
    expect(s).toStartWith("#!/bin/sh\n");
    expect(s).toContain(`exec '/usr/bin/bwrap' '--bind' '/a b' '/workspace' -- "$@"`);
  });

  test("the generated passwd and group name only root, nobody and this agent", () => {
    const f = passwdFor("agent-98259d347cbe", 1001, 999, SANDBOX_GROUP, "/home/agent-98259d347cbe");
    expect(f.passwd.trim().split("\n").map((l) => l.split(":")[0])).toEqual(["root", "agent-98259d347cbe", "nobody"]);
    expect(f.passwd).toContain("agent-98259d347cbe:x:1001:999:");
    expect(f.group).toContain(`${SANDBOX_GROUP}:x:999:`);
    expect(f.group).not.toContain(AGENTS_GROUP);
  });
});

describe("the self-test verdict", () => {
  test("passes only on its marker and exit 0", () => {
    expect(selfTestVerdict(0, `${SELF_TEST_OK}\n`, "")).toBeNull();
    expect(selfTestVerdict(0, "", "")).toBe("the sandbox did not start (exit 0)");
  });
  test("names the failed check, or bwrap's own error", () => {
    expect(selfTestVerdict(1, "SELFTEST_FAIL /etc/burrow-agents is visible\n", "")).toBe("/etc/burrow-agents is visible");
    expect(selfTestVerdict(1, "", "bwrap: setting up uid map: Permission denied\n")).toBe(
      "the sandbox did not start (exit 1): bwrap: setting up uid map: Permission denied",
    );
  });
  test("checks the env dir, the interfaces, no_new_privs and a TCP connect out", () => {
    for (const s of ["/etc/burrow-agents", "/proc/net/dev", "NoNewPrivs", "/dev/tcp/"]) expect(SELF_TEST).toContain(s);
    expect(selfTestProbes("10.0.0.9", 8080)).toEqual(["10.0.0.9:8080", "1.1.1.1:443"]);
    expect(selfTestProbes(null, 443)).toEqual(["1.1.1.1:443"]);
  });
});

const OURS: ExecStat = { file: true, uid: 0, mode: 0o550 };

describe("the sandbox script (sandbox_exec.ts)", () => {
  /** Files by path, with the owner and mode they were installed with. */
  function fakeFs(before: Record<string, string> = {}) {
    const files = new Map<string, { content: string; mode?: number; uid?: number; gid?: number }>(Object.entries(before).map(([p, content]) => [p, { content }]));
    const fs: ExecFs = { install: (p, content, mode, uid, gid) => void files.set(p, { content, mode, uid, gid }), remove: (p) => void files.delete(p) };
    return { fs, files };
  }
  /** systemctl answers each unit's state; `id -g` answers 999. */
  function host(states: Record<string, string>) {
    const calls: string[][] = [];
    const logged: string[] = [];
    const runner: Runner = {
      run: async (argv) => {
        calls.push(argv);
        const id = Object.keys(states).find((i) => argv.some((a) => a.includes(i)));
        const out = argv[0] === "id" ? "999\n" : argv[1] === "show" ? `ActiveState=${id === undefined ? "" : states[id]}\nSubState=x\n` : "";
        return { exitCode: 0, stdout: out, stderr: "" };
      },
    };
    return { calls, logged, runner, log: (l: string) => void logged.push(l) };
  }
  const id = (n: number) => `01a10322-e24f-7001-8356-98259d347c0${n}`;

  test("is beside the env file and never under /run, which a host may mount noexec", () => {
    expect(sandboxExecFile(A)).toBe(`/etc/burrow-agents/${A}.sandbox-exec`);
    expect(sandboxExecFile(A).startsWith(`${ENV_DIR}/`)).toBe(true);
    expect(sandboxExecFile(A).startsWith("/run")).toBe(false);
    expect(RUN_DIR.startsWith("/run")).toBe(true);
  });

  test("is root's: the agent's group may run it, and nobody but root may change it", () => {
    const { fs, files } = fakeFs();
    installSandboxExec(A, 999, fs, () => ({ kind: "dir" }));
    const f = files.get(sandboxExecFile(A))!;
    expect({ mode: f.mode, uid: f.uid, gid: f.gid }).toEqual({ mode: 0o550, uid: 0, gid: 999 });
    expect(SANDBOX_EXEC_MODE & 0o222).toBe(0);
    // The binds are this agent's own, sockets and passwd included.
    for (const p of [`/home/agent-98259d347cbe/work`, `${RUN_DIR}/${A}/pi`, `${RUN_DIR}/${A}/sandbox-passwd`, `${RUN_DIR}/${A}/sandbox-group`]) expect(f.content).toContain(`'${p}'`);
    // Nothing in it is an address, a name of a secret, or an environment value.
    expect(f.content).not.toMatch(/https?:|KEY|TOKEN/);
  });

  test("a stop removes it, for every harness, and leaves the env file alone", async () => {
    const env = `${ENV_DIR}/${A}.env`;
    const { fs, files } = fakeFs({ [sandboxExecFile(A)]: "#!/bin/sh", [env]: "BURROW_AGENT_ID=x" });
    const h = host({ [A]: "inactive" });
    await stopAgent({ runner: h.runner, secrets: new SecretRegistry(), runnerCommand: [], log: h.log, execFs: fs }, A);
    expect([...files.keys()]).toEqual([env]);
    expect(h.calls[0]!.slice(0, 2)).toEqual(["systemctl", "stop"]);
  });

  test("at boot an agent an older host started gets its script; stopped, failed and other harnesses get none", async () => {
    const { fs, files } = fakeFs({ [`${RUN_DIR}/${id(1)}/sandbox-exec`]: "the older host's" });
    const h = host({ [id(1)]: "active", [id(2)]: "activating", [id(3)]: "inactive", [id(4)]: "failed", [id(5)]: "active" });
    const envs = (i: string) => ({ BURROW_AGENT_HARNESS: i === id(5) ? "claude_code" : SANDBOXED_HARNESS });
    await refreshSandboxExecs({ runner: h.runner, log: h.log, execFs: fs }, [1, 2, 3, 4, 5].map(id), envs);
    expect([...files.keys()].filter((p) => p.startsWith(ENV_DIR)).sort()).toEqual([sandboxExecFile(id(1)), sandboxExecFile(id(2))]);
    expect(files.get(sandboxExecFile(id(1)))).toMatchObject({ mode: 0o550, uid: 0, gid: 999 });
    expect(h.logged).toEqual([]);
  });

  test("the noexec mount is named, by the innermost mount that covers the path", () => {
    const mounts = ["/dev/vda1 / ext4 rw,relatime 0 0", "tmpfs /run tmpfs rw,nosuid,nodev,noexec,relatime 0 0", "tmpfs /run/user/0 tmpfs rw 0 0", "tmpfs /a\\040b tmpfs rw,noexec 0 0"].join("\n");
    expect(noexecMount("/run/x/sandbox-exec", mounts)).toBe("/run");
    expect(noexecMount("/run/user/0/x", mounts)).toBeNull();
    expect(noexecMount("/runner/x", mounts)).toBeNull();
    expect(noexecMount("/a b/x", mounts)).toBe("/a b");
    expect(noexecMount(sandboxExecFile(A), mounts)).toBeNull();
    expect(cannotExecute("/run/x/s", "EACCES", mounts)).toBe("cannot execute /run/x/s: /run is mounted noexec");
    expect(cannotExecute("/etc/s", "EACCES", mounts)).toBe("cannot execute /etc/s (EACCES)");
    expect(cannotExecute("/etc/s", "EACCES", mounts, "/run/s")).toBe("cannot execute /etc/s: /run is mounted noexec");
  });

  test("one the agent could have written, or that is not a file, is refused", () => {
    expect(sandboxExecProblem("/s", OURS)).toBeNull();
    for (const bad of [{ ...OURS, uid: 1001 }, { ...OURS, mode: 0o570 }, { ...OURS, mode: 0o552 }, { ...OURS, file: false }]) expect(sandboxExecProblem("/s", bad)?.kind).toBe("not_ours");
    expect(sandboxExecProblem("/s", null)?.kind).toBe("missing");
  });

  test("a script that cannot be executed is a failed self-test with the reason, not an exception", async () => {
    const lines: string[] = [];
    const r = await livePiRunnerIo(A, (l) => void lines.push(l)).capture([import.meta.path], {});
    expect(r.exitCode).toBe(126);
    expect(selfTestVerdict(r.exitCode, r.stdout, r.stderr)).toContain(`the sandbox did not start (exit 126): cannot execute ${import.meta.path}`);
  });

  test("only a start a person asked for clears the unit's failed state: one with by_person", async () => {
    const seen: [string, boolean | undefined][] = [];
    let event = "";
    const deps = { runner: host({}).runner, secrets: new SecretRegistry(), runnerCommand: [], log: () => {} };
    const startAgent = async (_: unknown, cmd: StartCommand, byPerson?: boolean) => void seen.push([`${event} ${cmd.agent_id === A}`, byPerson]);
    const h = new Host(deps, { push: async () => "ok" }, "full_machine", undefined, false, null, { startAgent, waitMs: 0 });
    const payload = { agent_id: A, runtime_id: "burrow-native-1a2b", runtime_token: "t".repeat(43), harness: "claude_code", core_url: "http://core:4000", env: {} };
    const send = async (extra: Record<string, unknown>) => {
      event = "agent.start";
      await h.handleStart({ ...payload, ...extra });
      event = "agent.restart";
      await h.handleRestart({ ...payload, ...extra });
      event = "agent.restart+ref";
      await h.handleRestart({ ...payload, ...extra, ref: "r1" });
      return seen.splice(0);
    };
    expect(await send({ by_person: true })).toEqual([["agent.start true", true], ["agent.restart true", true], ["agent.restart+ref true", true]]);
    // Core's own starts, Doctor's restart, and every start of an older core.
    expect(await send({})).toEqual([["agent.start true", false], ["agent.restart true", false], ["agent.restart+ref true", false]]);
    expect(await send({ by_person: "true" })).toEqual([["agent.start true", false], ["agent.restart true", false], ["agent.restart+ref true", false]]);
  });

  test("restartUnit clears the failed state first; startUnit leaves systemd's start limit alone", async () => {
    const plain = host({ [A]: "failed" });
    await startUnit(plain.runner, A);
    expect(plain.calls).toEqual([["systemctl", "restart", `burrow-agent@${A}.service`]]);
    const h = host({ [A]: "failed" });
    await restartUnit(h.runner, A);
    expect(h.calls).toEqual([
      ["systemctl", "reset-failed", `burrow-agent@${A}.service`],
      ["systemctl", "restart", `burrow-agent@${A}.service`],
    ]);
    // A unit systemd does not know yet has nothing to reset; that is no failure.
    const fresh: Runner = { run: async (argv) => ({ exitCode: argv[1] === "reset-failed" ? 1 : 0, stdout: "", stderr: "not loaded" }) };
    await restartUnit(fresh, A);
    const refused: Runner = { run: async (argv) => ({ exitCode: argv[1] === "restart" ? 1 : 0, stdout: "", stderr: "no" }) };
    await expect(restartUnit(refused, A)).rejects.toThrow("systemctl restart failed: no");
  });

  test("the host's log says why a sandboxed agent did not start", async () => {
    const lines: string[] = [];
    const deps = { runner: { run: async () => ({ exitCode: 0, stdout: "", stderr: "" }) }, secrets: new SecretRegistry(), runnerCommand: [], log: (l: string) => void lines.push(l) };
    const h = new Host(deps, { push: async () => "ok" }, "full_machine");
    const o = { agent_id: A, state: "crashed" as const, detail: "sandbox_unavailable: the sandbox did not start (exit 126): cannot execute /x: /run is mounted noexec", files_applied: null };
    await h.report(o);
    await h.report(o);
    await h.report({ ...o, detail: "the agent kept exiting" });
    expect(lines).toEqual([`agent ${A}: ${o.detail}`]);
  });
});

describe("the sandboxed runner fails closed", () => {
  const KEY = "CANARY-endpoint-key-01a2337d-yyyyyyyyyyyyyyyy";
  function fakeIo(over: Partial<PiRunnerIo> & { selfTest?: { exitCode: number; stdout: string; stderr: string } } = {}) {
    const statuses: [PiRunnerState, string][] = [];
    const files = new Map<string, string>();
    const captured: { argv: string[]; env: Record<string, string> }[] = [];
    const bridged: string[][] = [];
    const io: PiRunnerIo = {
      env: { OPENAI_COMPATIBLE_BASE_URL: "http://10.0.0.9:8080/v1", OPENAI_COMPATIBLE_MODEL: "m", OPENAI_COMPATIBLE_API_KEY: KEY },
      agentId: A,
      workDir: "/home/agent-98259d347cbe/work",
      home: "/home/agent-98259d347cbe",
      user: { name: "agent-98259d347cbe", uid: 1001, gid: 999 },
      writeStatus: (s, d) => statuses.push([s, d]),
      writeFile: (p, c) => files.set(p, c),
      mkdir: () => {},
      statScript: () => OURS,
      clearForgedStateDir: () => {},
      resolve: async (h) => (h === "10.0.0.9" ? h : null),
      capture: async (argv, env) => {
        captured.push({ argv, env });
        return over.selfTest ?? { exitCode: 0, stdout: `${SELF_TEST_OK}\n`, stderr: "" };
      },
      runBridge: async (argv) => {
        bridged.push(argv);
        return 1;
      },
      log: () => {},
      ...over,
    };
    return { io, statuses, files, captured, bridged };
  }

  test("a passing self-test starts the bridge with the sandbox script and the socket dirs", async () => {
    const f = fakeIo();
    expect(await runPiAgent(f.io)).toBe(1);
    const script = `/etc/burrow-agents/${A}.sandbox-exec`;
    expect(f.bridged).toEqual([bridgeArgv(script, `/run/burrow-agents/${A}/pi`)]);
    expect(f.bridged[0]).toEqual(["burrow", "pi", "--no-session", "--sandbox-exec", script, "--socket-dir", `/run/burrow-agents/${A}/pi`, "--sandbox-socket-dir", "/run/burrow-pi"]);
    expect(f.statuses).toEqual([["starting", ""]]);
    // The self-test ran in the same script, against the endpoint itself.
    expect(f.captured[0]!.argv[0]).toBe(script);
    expect(f.captured[0]!.argv).toContain("10.0.0.9:8080");
  });

  test("no secret in the script, the generated files or the self-test's env and argv", async () => {
    const f = fakeIo();
    await runPiAgent(f.io);
    for (const c of f.files.values()) expect(c).not.toContain(KEY);
    expect(JSON.stringify(f.captured)).not.toContain(KEY);
    expect(Object.keys(f.captured[0]!.env).sort()).toEqual([...Object.keys(SELF_TEST_ENV), "HOME"].sort());
    expect(JSON.stringify(f.bridged)).not.toContain(KEY);
  });

  test("a failed self-test: sandbox_unavailable with the reason, exit 5, and the bridge never runs", async () => {
    const f = fakeIo({ selfTest: { exitCode: 1, stdout: "", stderr: `bwrap: Creating new namespace failed: Operation not permitted ${KEY}\n` } });
    expect(await runPiAgent(f.io)).toBe(SANDBOX_UNAVAILABLE_EXIT);
    expect(f.bridged).toEqual([]);
    const last = f.statuses[f.statuses.length - 1]!;
    expect(last[0]).toBe("sandbox_unavailable");
    expect(last[1]).toContain("Creating new namespace failed: Operation not permitted");
    expect(last[1]).not.toContain(KEY);
  });

  test("a check that fails inside (the env dir visible) is sandbox_unavailable too", async () => {
    const f = fakeIo({ selfTest: { exitCode: 1, stdout: "SELFTEST_FAIL /etc/burrow-agents is visible\n", stderr: "" } });
    expect(await runPiAgent(f.io)).toBe(SANDBOX_UNAVAILABLE_EXIT);
    expect(f.statuses.at(-1)).toEqual(["sandbox_unavailable", "/etc/burrow-agents is visible"]);
  });

  test("no script yet: says so and exits 1, so systemd tries again; one that is not root's is permanent. Neither runs it", async () => {
    const missing = fakeIo({ statScript: () => null });
    expect(await runPiAgent(missing.io)).toBe(SCRIPT_MISSING_EXIT);
    expect(PERMANENT_EXIT_CODES as readonly number[]).not.toContain(SCRIPT_MISSING_EXIT);
    const forged = fakeIo({ statScript: () => ({ ...OURS, uid: 1001 }) });
    expect(await runPiAgent(forged.io)).toBe(SANDBOX_UNAVAILABLE_EXIT);
    for (const f of [missing, forged]) {
      expect(f.statuses.at(-1)![0]).toBe("sandbox_unavailable");
      expect(f.statuses.at(-1)![1]).toContain(sandboxExecFile(A));
      expect([f.captured, f.bridged]).toEqual([[], []]);
    }
  });

  test("no endpoint is config_invalid, exit 3, before any sandbox is built", async () => {
    for (const env of [{ OPENAI_COMPATIBLE_MODEL: "m" }, { OPENAI_COMPATIBLE_BASE_URL: "http://x/v1" }]) {
      const f = fakeIo({ env });
      expect(await runPiAgent(f.io)).toBe(CONFIG_INVALID_EXIT);
      expect(f.statuses.at(-1)![0]).toBe("config_invalid");
      expect(f.captured).toEqual([]);
      expect(f.bridged).toEqual([]);
    }
  });
});

describe("the sandboxed agent's observed state and auth answer", () => {
  const show = (active: string, sub = "") => parseShow(`ActiveState=${active}\nSubState=${sub}\n`);
  test("table", () => {
    expect(observePi(A, show("active"), { state: "ok" })).toMatchObject({ state: "running", detail: null });
    expect(observePi(A, show("active"), { state: "endpoint_unreachable", detail: "connect ECONNREFUSED" })).toMatchObject({
      state: "running",
      detail: "endpoint_unreachable: connect ECONNREFUSED",
    });
    expect(observePi(A, show("active"), { state: "starting" }).state).toBe("starting");
    expect(observePi(A, show("failed"), { state: "sandbox_unavailable", detail: "bwrap: no" })).toMatchObject({
      state: "crashed",
      detail: "sandbox_unavailable: bwrap: no",
    });
    expect(observePi(A, show("failed"), { state: "config_invalid", detail: "x" }).detail).toBe("config_invalid: x");
    expect(observePi(A, show("failed"), { state: "ok" })).toMatchObject({ state: "crashed", detail: "the agent kept exiting" });
    expect(observePi(A, show("inactive"), { state: "sandbox_unavailable" }).state).toBe("stopped");
    // A stale terminal status during a restart reads starting, not crashed.
    expect(observePi(A, show("activating", "start"), { state: "sandbox_unavailable" }).state).toBe("starting");
  });

  test("a detail never carries the key or a credential shape", () => {
    const o = observePi(A, show("active"), { state: "endpoint_unreachable", detail: "401 for Bearer abcdefgh with KEYVALUE-123456" }, ["KEYVALUE-123456"]);
    expect(o.detail).toBe("endpoint_unreachable: 401 for Bearer [redacted] with [redacted]");
  });

  test("check_auth answers from the bridge status", () => {
    expect(piAuthResult({ state: "ok" })).toBe("ok");
    expect(piAuthResult({ state: "endpoint_unreachable" })).toBe("endpoint_unreachable");
    expect(piAuthResult({ state: "config_invalid" })).toBe("unknown");
    expect(piAuthResult(null)).toBe("unknown");
  });

  test("the host answers check_auth from the status file and sends no request", async () => {
    const pushed: { event: string; payload: unknown }[] = [];
    const transport: Transport = { push: async (event, payload) => (pushed.push({ event, payload }), "ok") };
    const auth: AuthDeps = {
      readEnv: () => ({ BURROW_AGENT_HARNESS: SANDBOXED_HARNESS, OPENAI_COMPATIBLE_API_KEY: "k".repeat(20) }),
      fetch: async () => {
        throw new Error("no request may be sent for the sandboxed harness");
      },
      readPiStatus: () => ({ state: "endpoint_unreachable" }),
    };
    const deps = { runner: { run: async () => ({ exitCode: 0, stdout: "", stderr: "" }) }, secrets: new SecretRegistry(), runnerCommand: [], log: () => {} };
    const host = new Host(deps, transport, "contained", auth);
    await host.handleCheckAuth({ agent_id: A, ref: "r1" });
    expect(pushed[0]).toEqual({ event: "agent.auth", payload: { ref: "r1", agent_id: A, result: "endpoint_unreachable" } });
  });

  test("Recent output is the journal, scrubbed with the endpoint rules and the known key, marked with the harness", async () => {
    const KEY = "KEYVALUE-0123456789";
    const pushed: { event: string; payload: Record<string, unknown> }[] = [];
    const transport: Transport = { push: async (event, payload) => (pushed.push({ event, payload: payload as Record<string, unknown> }), "ok") };
    const journal = ["burrow pi: model endpoint unreachable", `engine: key ${KEY}`, "engine: GET http://u:pw@h/x?token=abc"].join("\n");
    const runner: Runner = { run: async (argv) => ({ exitCode: 0, stdout: argv[0] === "journalctl" ? journal : "", stderr: "" }) };
    const auth: AuthDeps = { readEnv: () => ({ BURROW_AGENT_HARNESS: SANDBOXED_HARNESS, OPENAI_COMPATIBLE_API_KEY: KEY }), fetch: async () => ({ status: 200 }) };
    const host = new Host({ runner, secrets: new SecretRegistry(), runnerCommand: [], log: () => {} }, transport, "contained", auth);
    await host.handlePane({ agent_id: A, ref: "p1", lines: 10 });
    expect(pushed[0]!.payload).toEqual({
      ref: "p1",
      agent_id: A,
      hidden: null,
      harness: SANDBOXED_HARNESS,
      lines: ["burrow pi: model endpoint unreachable", "engine: key [redacted]", "engine: GET http://[redacted]@h/x?token=[redacted]"],
    });
  });
});

describe("the endpoint redaction rules (burrow-cli src/pi/redact.ts)", () => {
  const cases: [string, string][] = [
    ["Authorization: Bearer abc.def-123", "Authorization: Bearer [redacted]"],
    ["key sk-proj-ABCDEFGH123 used", "key [redacted] used"],
    ["GET https://user:pass@host/v1", "GET https://[redacted]@host/v1"],
    ["GET /x?token=abc&key=def&api_key=g&apikey=h&access_token=i&q=1", "GET /x?token=[redacted]&key=[redacted]&api_key=[redacted]&apikey=[redacted]&access_token=[redacted]&q=1"],
    ['{"apiKey": "v1", "token":"v2", "secret": "v3", "password": "v4", "authorization": "v5", "auth": "v6"}', '{"apiKey": "[redacted]", "token":"[redacted]", "secret": "[redacted]", "password": "[redacted]", "authorization": "[redacted]", "auth": "[redacted]"}'],
    ["apiKey: v1 api_key=v2 token: 'v3' secret=v4 password: v5", "apiKey: [redacted] api_key=[redacted] token: '[redacted]' secret=[redacted] password: [redacted]"],
  ];
  test.each(cases)("%s", (input, want) => {
    expect(scrubEndpointText(input)).toBe(want);
    // Idempotent: core's second pass changes nothing.
    expect(scrubEndpointText(want)).toBe(want);
  });

  test("known values go wherever they appear; a too-short one is not replaced", () => {
    expect(scrubEndpointText("x KNOWNVALUE y", ["KNOWNVALUE", "ab"])).toBe("x [redacted] y");
    expect(scrubEndpointText("ab", ["ab"])).toBe("ab");
  });

  test("six rules, and Claude's pane output is unchanged by them", () => {
    expect(ENDPOINT_SCRUBS.length).toBe(6);
    // The Claude pane path does not apply them: token= in a pane stays as it was.
    expect(redactPane("see ?token=abc", false).lines).toEqual(["see ?token=abc"]);
    expect(redactSandboxedOutput(["see ?token=abc"], []).lines).toEqual(["see ?token=[redacted]"]);
  });
});

describe("the image", () => {
  const read = (p: string) => readFileSync(resolve(ROOT, p), "utf8");
  test("bubblewrap is installed and the engine is pinned exactly and installed without scripts", () => {
    expect(read("Dockerfile")).toMatch(/apt-get install[^\n]*\n[^\n]*\n[^\n]*bubblewrap/);
    expect(read("versions.env")).toMatch(/^PI_CODING_AGENT_VERSION=\d+\.\d+\.\d+$/m);
    expect(read("packaging/install-tools.sh")).toContain('npm install --global --ignore-scripts --no-fund --no-audit --loglevel=error \\\n\t\t"@earendil-works/pi-coding-agent@$pi_version"');
    expect(read("packaging/install-tools.sh")).toContain("third-party-notices.mjs");
    expect(read("Dockerfile")).toContain("packaging/third-party-notices.mjs");
  });
});
