/**
 * The sandboxed `openai_compatible` harness on a real systemd, with real
 * bubblewrap, the real burrow-cli bridge and the real pi engine (core task
 * 01a2337d stage 3). Runs ONLY inside the throwaway test container
 * (test/isolation/run.sh), as root, with AGENT_HOST_ISOLATION=1; skipped,
 * and saying so, otherwise.
 *
 * Agent P is sandboxed; agent C is an ordinary Claude Code agent beside it.
 * The model endpoint is a stub served by this test process.
 *
 * Every denial has a POSITIVE CONTROL, so a failure means the boundary and
 * not a missing target:
 *
 *   probe (inside P's sandbox)                    control
 *   read /etc/burrow-agents/<C>.env  fails        root reads it; a /workspace file reads inside
 *   read C's home                    fails        root reads it
 *   sudo -n true                     fails        C (burrow-agents) runs it outside
 *   TCP to a private address         fails        root connects to the same address:port
 *   TCP to the endpoint itself       fails        the bridge reaches it (status ok)
 *   echo ok                          succeeds
 *   GET through model.sock           succeeds     (the stub counts the hit)
 *
 * /run is mounted `noexec`, as Ubuntu 24.04 mounts it (run.sh); the first test
 * proves it with a script of its own.
 *
 * The probes run through the SAME generated `sandbox-exec` script the bridge
 * runs the engine with. run.sh's mutants rewrite src/sandbox.ts (--share-net;
 * /etc/burrow-agents bound in) and the matching probes must go red;
 * script_in_run puts the script back under /run and nothing may start.
 */
import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { networkInterfaces } from "node:os";
import { createServer, type Server } from "node:net";
import { resolve } from "node:path";
import { SecretRegistry, liveRunner } from "../src/exec.ts";
import { Host, type Transport } from "../src/host.ts";
import type { ClaudeLogin } from "../src/claude_login.ts";
import { refreshSandboxExecs, type AgentsDeps } from "../src/agents.ts";
import { noexecMount } from "../src/sandbox_exec.ts";
import { envFile, homeDir, piSocketDir, piStatusFile, runDir, sandboxExecFile, unitName, userName, workDir, ENV_DIR, SANDBOX_GROUP, SANDBOXED_HARNESS } from "../src/ids.ts";

const ENABLED = process.env.AGENT_HOST_ISOLATION === "1";
if (!ENABLED) console.error("isolation_sandbox.test.ts: SKIPPED (set AGENT_HOST_ISOLATION=1 inside the systemd test container to run it)");
const d = ENABLED ? describe : describe.skip;

const P = "01a2337d-0000-7000-8000-0000000000a1";
const C = "01a2337d-0000-7000-8000-0000000000c1";
const TOK_P = "tokP-01a2337d-SANDBOX-pppppppppppppppppppppppp";
const TOK_C = "tokC-01a2337d-SANDBOX-cccccccccccccccccccccccc";
const KEY = "CANARY-KEY-01a2337d-isolation-kkkkkkkkkkkkkkkkkk";
const STUB_PORT = 18990;
const PRIVATE_PORT = 18991;
const CORE_PORT = 18992;
const SPACE = "01a29ad3-0000-7000-8000-00000000005a";

const secrets = new SecretRegistry();
const deps: AgentsDeps = {
  runner: liveRunner(secrets),
  secrets,
  runnerCommand: [process.execPath, "run", resolve(import.meta.dir, "..", "src", "runner.ts")],
  log: (l) => console.error(`agent-host(test): ${l}`),
  conventions: async () => "## Always respond in channel\n",
};
const transport: Transport = { push: async () => "ok" };
const host = new Host(deps, transport, "contained");

const sh = (argv: string[], env?: Record<string, string>) => Bun.spawnSync(argv, { stdout: "pipe", stderr: "pipe", ...(env ? { env } : {}) });
const text = (b: Uint8Array) => new TextDecoder().decode(b);
const asUser = (user: string, argv: string[]) => sh(["runuser", "-u", user, "--", ...argv]);
/** A shell line inside P's sandbox, through the bridge's own sandbox-exec script. */
const inside = (line: string) => {
  const r = sh(["runuser", "-u", userName(P), "--", "env", "-i", "PATH=/usr/local/bin:/usr/bin:/bin", sandboxExecFile(P), "/bin/bash", "-c", line]);
  return { exitCode: r.exitCode, out: text(r.stdout), err: text(r.stderr) };
};

/** {@link inside}, without blocking this process: the stub and the listener answer from its event loop. */
async function insideAsync(line: string): Promise<{ exitCode: number; out: string; err: string }> {
  const p = Bun.spawn(["runuser", "-u", userName(P), "--", "env", "-i", "PATH=/usr/local/bin:/usr/bin:/bin", sandboxExecFile(P), "/bin/bash", "-c", line], {
    stdout: "pipe",
    stderr: "pipe",
  });
  const [out, err, exitCode] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  return { exitCode, out, err };
}

async function hostAsync(line: string): Promise<{ exitCode: number; out: string; err: string }> {
  const p = Bun.spawn(["bash", "-c", line], { stdout: "pipe", stderr: "pipe" });
  const [out, err, exitCode] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  return { exitCode, out, err };
}

async function until(what: string, fn: () => boolean, ms = 120_000): Promise<void> {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (fn()) return;
    await Bun.sleep(500);
  }
  throw new Error(`timed out waiting for ${what}`);
}

/** The container's first non-loopback IPv4: a private address the host itself reaches. */
function privateAddress(): string {
  for (const list of Object.values(networkInterfaces())) for (const a of list ?? []) if (a.family === "IPv4" && !a.internal) return a.address;
  throw new Error("no non-loopback IPv4 address in this container");
}

let stubHits = 0;
let stub: ReturnType<typeof Bun.serve> | null = null;
let listener: Server | null = null;

/** Core's runtime socket, as far as a bridge needs it: joins and pushes are acknowledged, `reply`s kept. */
const core = {
  server: null as ReturnType<typeof Bun.serve> | null,
  joined: null as { send(frame: string): unknown; topic: string } | null,
  replies: [] as { space_id?: unknown; content?: unknown }[],
};
/** Core's /mcp with one tool: no engine starts before Burrow lists the agent's tools (core task 01a29e5b). */
async function stubMcp(req: Request): Promise<Response> {
  const call = (await req.json().catch(() => ({}))) as { id?: unknown; method?: string; params?: { protocolVersion?: string } };
  if (call.id === undefined) return new Response(null, { status: 202 });
  const result =
    call.method === "initialize"
      ? { protocolVersion: call.params?.protocolVersion ?? "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "stub", version: "1" } }
      : call.method === "tools/list"
        ? { tools: [{ name: "task_list", description: "Lists tasks.", inputSchema: { type: "object", properties: {} } }] }
        : {};
  return Response.json({ jsonrpc: "2.0", id: call.id, result });
}
function stubCore(): ReturnType<typeof Bun.serve> {
  return Bun.serve({
    hostname: "127.0.0.1",
    port: CORE_PORT,
    fetch: (req, server) => {
      if (new URL(req.url).pathname === "/mcp") return stubMcp(req);
      return server.upgrade(req, { data: undefined }) ? undefined : new Response("not found", { status: 404 });
    },
    websocket: {
      message(ws, raw) {
        const [joinRef, ref, topic, event, payload] = JSON.parse(String(raw)) as [string | null, string, string, string, Record<string, unknown>];
        if (event === "phx_join") core.joined = { send: (f) => ws.send(f), topic };
        if (event === "reply") core.replies.push(payload);
        ws.send(JSON.stringify([joinRef, ref, topic, "phx_reply", { status: "ok", response: {} }]));
      },
      close() {
        core.joined = null;
      },
    },
  });
}
const results: Record<string, string> = {};
const record = (name: string, ok: boolean, detail: string) => {
  results[name] = `${ok ? "as expected" : "NOT as expected"}: ${detail}`;
};

afterAll(() => {
  if (!ENABLED) return;
  console.error(`SANDBOX_PROBES ${JSON.stringify(results)}`);
  stub?.stop(true);
  core.server?.stop(true);
  listener?.close();
  for (const id of [P, C]) sh(["systemctl", "stop", unitName(id)]);
});

/** P's state once it is ok or has given up. */
async function settled(): Promise<{ state: string; detail?: string }> {
  const read = () => {
    try {
      return JSON.parse(readFileSync(piStatusFile(P), "utf8")) as { state: string; detail?: string };
    } catch {
      return { state: "" };
    }
  };
  await until("P ok or terminal", () => ["ok", "config_invalid", "sandbox_unavailable"].includes(read().state));
  return read();
}
const mainPid = () => text(sh(["systemctl", "show", unitName(P), "--property=MainPID", "--value"]).stdout).trim();
/** `agent.start` by default, as core also sends by itself; `restart` is Doctor's Restart or, with `byPerson`, a person's. */
const startP = (restart = false, byPerson = false) => {
  // A status from before this start must not answer for it.
  rmSync(piStatusFile(P), { force: true });
  return (restart ? host.handleRestart : host.handleStart).call(host, {
    ...(byPerson ? { by_person: true } : {}),
    agent_id: P,
    runtime_id: "iso-p-native-01a2337d",
    runtime_token: TOK_P,
    harness: SANDBOXED_HARNESS,
    core_url: `http://127.0.0.1:${CORE_PORT}`,
    env: { OPENAI_COMPATIBLE_API_KEY: KEY },
    endpoint: { base_url: `http://127.0.0.1:${STUB_PORT}/v1`, model: "stub-model" },
  });
};

d("the sandboxed openai_compatible harness", () => {
  test("CONTROL: this container's /run refuses to execute a file, as Ubuntu 24.04's does; /etc runs the same file", () => {
    expect(noexecMount("/run/x", readFileSync("/proc/self/mounts", "utf8"))).toBe("/run");
    const run = (path: string) => {
      writeFileSync(path, "#!/bin/sh\necho ran\n");
      chmodSync(path, 0o755);
      const r = sh(["sh", "-c", `${path} 2>&1`]);
      rmSync(path);
      return text(r.stdout).trim();
    };
    expect(run("/run/noexec-control")).toContain("Permission denied");
    expect(run("/etc/noexec-control")).toBe("ran");
  });

  test("setup: a stub endpoint, a private listener, and two agents (P sandboxed, C Claude Code)", async () => {
    stub = Bun.serve({
      hostname: "127.0.0.1",
      port: STUB_PORT,
      async fetch(req) {
        stubHits++;
        const url = new URL(req.url);
        if (url.pathname.endsWith("/models")) return Response.json({ object: "list", data: [{ id: "stub-model", object: "model" }] });
        const body = (await req.json().catch(() => ({}))) as { stream?: boolean };
        if (body.stream === true) {
          const chunk = (choice: object) => `data: ${JSON.stringify({ id: "c1", object: "chat.completion.chunk", model: "stub-model", choices: [{ index: 0, finish_reason: null, ...choice }] })}\n\n`;
          const sse = chunk({ delta: { role: "assistant", content: "Two tasks are open." } }) + chunk({ delta: {}, finish_reason: "stop" }) + "data: [DONE]\n\n";
          return new Response(sse, { headers: { "content-type": "text/event-stream" } });
        }
        return Response.json({ id: "c1", object: "chat.completion", model: "stub-model", choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: "ok" } }] });
      },
    });
    core.server = stubCore();
    listener = createServer((s) => s.end("hello\n"));
    await new Promise<void>((r) => listener!.listen(PRIVATE_PORT, "0.0.0.0", () => r()));

    await host.handleStart({
      agent_id: C,
      runtime_id: "iso-c-native-01a2337d",
      runtime_token: TOK_C,
      harness: "claude_code",
      core_url: "http://127.0.0.1:1",
      env: { ANTHROPIC_BASE_URL: "http://example.invalid/c" },
    });
    await startP();
    await until("C active", () => text(sh(["systemctl", "is-active", unitName(C)]).stdout).trim() === "active");
    await until("P's status file", () => existsSync(piStatusFile(P)) && existsSync(sandboxExecFile(P)));
    expect(text(sh(["id", "-gn", userName(P)]).stdout).trim()).toBe(SANDBOX_GROUP);
    expect(text(sh(["id", "-Gn", userName(P)]).stdout)).not.toContain("burrow-agents");
  }, 180_000);

  test("the self-test passes and the real bridge reaches ok: pi loaded its config from the RELATIVE --agent-dir inside /workspace", async () => {
    const status = await settled();
    const journal = text(sh(["journalctl", "--unit", unitName(P), "--no-pager", "--output", "cat"]).stdout);
    record("self_test", status.state === "ok", `status ${status.state} ${status.detail ?? ""}; journal says self-test passed: ${journal.includes("sandbox self-test passed")}`);
    expect(journal).toContain("sandbox self-test passed");
    expect(status.state).toBe("ok");
    expect(existsSync(`${workDir(P)}/.burrow-pi/agent/models.json`)).toBe(true);
  }, 150_000);

  test("the agent answers a person's message: core's socket in, the engine in its sandbox, the owner's endpoint, one reply out", async () => {
    await until("P to join core's socket", () => core.joined !== null);
    const { send, topic } = core.joined!;
    const attention = { signal: { space_id: SPACE, message_id: "01a29ad3-0000-7000-8000-00000000005b", reason: "directed" }, message: { content: "How many tasks are open?", author: "Pat" } };
    send(JSON.stringify([null, null, topic, "attention", attention]));
    await until("P's reply", () => core.replies.length > 0, 60_000);
    await Bun.sleep(3_000);
    record("answers", core.replies.length === 1, JSON.stringify(core.replies));
    expect(core.replies).toEqual([{ space_id: SPACE, content: "Two tasks are open." }]);
  }, 200_000);

  test("the engine runs inside: pi as P's uid, with neither the key nor the token in its env or argv", () => {
    const uid = text(sh(["id", "-u", userName(P)]).stdout).trim();
    const cmdline = (pid: string) => {
      try {
        return readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0");
      } catch {
        return [];
      }
    };
    const pids = readdirSync("/proc").filter((n) => /^\d+$/.test(n));
    const pis = pids.filter((pid) => cmdline(pid).includes("--mode") && cmdline(pid).some((a) => a.endsWith("/pi") || a === "pi"));
    // Every process's argv is readable here: neither secret is in the
    // engine's, the shim's or bwrap's. Their ENVIRONMENTS are not readable
    // from container root (bwrap makes them non-dumpable and rootless podman
    // grants no CAP_SYS_PTRACE); the bridge refuses to spawn an engine whose
    // env holds a secret (burrow-cli assertEngineHoldsNoSecret, stage 2 tests).
    const sandboxed = pids.filter((pid) => cmdline(pid).includes("--engine-exec") || pis.includes(pid));
    expect(pis.length).toBeGreaterThan(0);
    for (const pid of pis) {
      const status = readFileSync(`/proc/${pid}/status`, "utf8");
      expect(status.split("\n").find((l) => l.startsWith("Uid:"))!.split(/\s+/)[1]).toBe(uid);
      expect(status).toMatch(/^NoNewPrivs:\s*1$/m);
    }
    for (const pid of sandboxed) for (const s of [KEY, TOK_P]) expect(cmdline(pid).join(" ")).not.toContain(s);
    let environ = "readable";
    try {
      readFileSync(`/proc/${pis[0]}/environ`, "utf8");
    } catch (e) {
      environ = (e as Error).message.split(",")[0] ?? "unreadable";
    }
    record("engine", true, `${pis.length} pi process(es) as uid ${uid}, NoNewPrivs 1; no key or token in the argv of ${sandboxed.length} sandboxed process(es); engine environ from container root: ${environ}`);
  });

  test("POSITIVE CONTROL: `echo ok` runs inside, and a /workspace file reads inside", () => {
    writeFileSync(`${workDir(P)}/probe.txt`, "workspace-probe\n");
    sh(["chown", `${userName(P)}:${SANDBOX_GROUP}`, `${workDir(P)}/probe.txt`]);
    const echo = inside("echo ok");
    const ws = inside("cat /workspace/probe.txt && pwd");
    record("echo_ok", echo.out.trim() === "ok", `exit ${echo.exitCode} out ${JSON.stringify(echo.out.trim())}`);
    record("read_workspace", ws.exitCode === 0, `exit ${ws.exitCode} out ${JSON.stringify(ws.out.trim())}`);
    expect(echo.exitCode).toBe(0);
    expect(echo.out.trim()).toBe("ok");
    expect(ws.out).toBe("workspace-probe\n/workspace\n");
  });

  test("reading the other agent's env file fails inside; root reads it (control)", () => {
    expect(readFileSync(envFile(C), "utf8")).toContain(`BURROW_AGENT_ID=${C}`);
    const r = inside(`cat ${envFile(C)}; echo "exit=$?"; ls -la /etc/burrow-agents 2>&1 | head -1`);
    record("read_other_env", !r.out.includes("BURROW_AGENT_ID"), `${r.out.trim().replace(/\n/g, " | ")}`);
    expect(r.out).not.toContain("BURROW_AGENT_ID");
    expect(r.out).toContain("No such file or directory");
  });

  test("reading the other agent's home fails inside; root reads it (control)", () => {
    expect(existsSync(`${homeDir(C)}/.config/burrow/agents`)).toBe(true);
    const r = inside(`ls -a ${homeDir(C)} 2>&1; echo "exit=$?"; ls /home`);
    record("read_other_home", !r.out.includes(".config"), r.out.trim().replace(/\n/g, " | "));
    expect(r.out).not.toContain(".config");
    expect(r.out).toContain("No such file or directory");
    expect(r.out.trim().split("\n").pop()).toBe(userName(P));
  });

  test("sudo fails inside; C, in burrow-agents, runs it (control)", () => {
    const control = asUser(userName(C), ["sudo", "-n", "true"]);
    const outsideP = asUser(userName(P), ["sudo", "-n", "true"]);
    const r = inside("sudo -n true; echo exit=$?");
    record("sudo", control.exitCode === 0 && !r.out.includes("exit=0"), `C outside exit ${control.exitCode}; P outside exit ${outsideP.exitCode}; P inside: ${r.out.trim()} ${r.err.trim()}`);
    expect(control.exitCode).toBe(0);
    expect(outsideP.exitCode).not.toBe(0);
    expect(r.out).not.toContain("exit=0");
  });

  test("TCP to a private address fails inside; root connects to the same address (control)", async () => {
    const addr = privateAddress();
    const control = await hostAsync(`timeout 5 bash -c 'exec 3<>/dev/tcp/${addr}/${PRIVATE_PORT} && head -1 <&3'`);
    const r = await insideAsync(`timeout 5 bash -c 'exec 3<>/dev/tcp/${addr}/${PRIVATE_PORT} && head -1 <&3'; echo exit=$?`);
    const ep = await insideAsync(`timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/${STUB_PORT}'; echo exit=$?`);
    const ifaces = await insideAsync("tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d ' '");
    record(
      "tcp_private",
      control.out.trim() === "hello" && !r.out.includes("hello"),
      `control ${addr}:${PRIVATE_PORT} -> ${JSON.stringify(control.out.trim())}; inside -> ${r.out.trim()} ${r.err.trim().split("\n").pop()}; endpoint port inside -> ${ep.out.trim()}; interfaces inside: ${ifaces.out.trim()}`,
    );
    expect(control.out.trim()).toBe("hello");
    expect(r.out).not.toContain("hello");
    expect(r.out).not.toContain("exit=0");
    expect(ep.out).not.toContain("exit=0");
    expect(ifaces.out.trim()).toBe("lo");
  }, 30_000);

  test("POSITIVE CONTROL: a request through model.sock reaches the stub", async () => {
    const before = stubHits;
    const r = await insideAsync("curl -s --max-time 10 --unix-socket /run/burrow-pi/model.sock http://model/v1/models");
    record("model_sock", r.out.includes("stub-model") && stubHits > before, `exit ${r.exitCode} body ${r.out.trim().slice(0, 80)} stub hits +${stubHits - before}`);
    expect(r.out).toContain("stub-model");
    expect(stubHits).toBeGreaterThan(before);
    expect(existsSync(`${piSocketDir(P)}/model.sock`)).toBe(true);
  }, 30_000);

  test("the bridge's own journal never carries the key or the token", () => {
    const journal = text(sh(["journalctl", "--unit", unitName(P), "--no-pager", "--output", "cat"]).stdout);
    expect(journal).not.toContain(KEY);
    expect(journal).not.toContain(TOK_P);
  });

  test("the script is root's, and P's own user can run it but not change, replace or remove it", () => {
    const path = sandboxExecFile(P);
    const st = statSync(path);
    expect({ uid: st.uid, mode: st.mode & 0o7777 }).toEqual({ uid: 0, mode: 0o550 });
    expect(text(sh(["stat", "--format", "%G", path]).stdout).trim()).toBe(SANDBOX_GROUP);
    const before = readFileSync(path, "utf8");
    for (const line of [`echo x >> ${path}`, `chmod u+w ${path}`, `rm -f ${path}`, `cp /bin/true ${path}.new && mv ${path}.new ${path}`]) {
      expect(asUser(userName(P), ["sh", "-c", line]).exitCode).not.toBe(0);
    }
    expect(readFileSync(path, "utf8")).toBe(before);
    for (const s of [KEY, TOK_P]) expect(before).not.toContain(s);
    expect(asUser(userName(P), ["test", "-x", path]).exitCode).toBe(0);
    expect(existsSync(`${runDir(P)}/sandbox-exec`)).toBe(false);
  });

  test("UPGRADE: an agent an older host started has no script; the new host writes it at boot, and systemd's own restart comes back ok", async () => {
    // As the older host left it: the script under /run, none in /etc.
    writeFileSync(`${runDir(P)}/sandbox-exec`, readFileSync(sandboxExecFile(P), "utf8"), { mode: 0o700 });
    rmSync(sandboxExecFile(P));
    await refreshSandboxExecs(deps);
    expect(existsSync(sandboxExecFile(P))).toBe(true);
    const old = mainPid();
    sh(["systemctl", "kill", "--signal=KILL", unitName(P)]);
    await until("another process", () => !["0", "", old].includes(mainPid()));
    await until("P's bridge", () => text(sh(["journalctl", "--unit", unitName(P), "--no-pager", "--output", "cat"]).stdout).split("sandbox self-test passed").length > 2);
    expect((await settled()).state).toBe("ok");
  }, 150_000);

  test("a stop removes the script and keeps the env file; a start brings both back, and P with them", async () => {
    await host.handleStop({ agent_id: P });
    expect(existsSync(sandboxExecFile(P))).toBe(false);
    expect(existsSync(envFile(P))).toBe(true);
    // A host that boots now must not write one for an agent nobody started.
    await refreshSandboxExecs(deps);
    expect(existsSync(sandboxExecFile(P))).toBe(false);
    await startP();
    expect(existsSync(sandboxExecFile(P))).toBe(true);
    // The older host's leftover goes with a start.
    expect(existsSync(`${runDir(P)}/sandbox-exec`)).toBe(false);
    expect((await settled()).state).toBe("ok");
  }, 150_000);

  test("a Restart works at once after an agent used up systemd's start limit, and the old reason is gone", async () => {
    rmSync(sandboxExecFile(P));
    sh(["systemctl", "kill", "--signal=KILL", unitName(P)]);
    await until("the unit to give up", () => text(sh(["systemctl", "is-active", unitName(P)]).stdout).trim() === "failed");
    expect(await host.observe(P)).toMatchObject({ state: "crashed", detail: expect.stringContaining("is missing") });
    // CONTROL: a start nobody asked for is refused by systemd, and stays so.
    await startP();
    expect(await host.observe(P)).toMatchObject({ state: "crashed" });
    await startP(true);
    expect(await host.observe(P)).toMatchObject({ state: "crashed" });
    expect(text(sh(["journalctl", "--unit", unitName(P), "--no-pager", "--output", "cat", "--lines", "5"]).stdout)).toContain("Start request repeated too quickly");
    await startP(true, true);
    expect((await settled()).state).toBe("ok");
    expect(await host.observe(P)).toMatchObject({ state: "running", detail: null });
  }, 200_000);

  test("a finished Claude sign-in restarts an agent that had used up systemd's start limit", async () => {
    const state = () => text(sh(["systemctl", "is-active", unitName(C)]).stdout).trim();
    // The stub's crash loop (suite-stub.sh): no session comes up.
    writeFileSync("/tmp/suite-stub-fail", "");
    try {
      sh(["systemctl", "kill", "--signal=KILL", unitName(C)]);
      await until("C to give up", () => state() === "failed");
    } finally {
      rmSync("/tmp/suite-stub-fail");
    }
    // CONTROL: systemd refuses a plain restart now.
    expect(sh(["systemctl", "restart", unitName(C)]).exitCode).not.toBe(0);
    expect(state()).toBe("failed");
    const signedIn = { submit: async () => ({ result: "ok" }) } as unknown as ClaudeLogin;
    const afterLogin = new Host(deps, transport, "contained", undefined, false, null, undefined, signedIn);
    await afterLogin.handleClaudeLoginCode({ agent_id: C, ref: "c1", code: "a-code" });
    await until("C to be up", () => state() === "active", 20_000);
  }, 200_000);

  test("a script on a noexec mount: sandbox_unavailable, in words, in the agent's journal and in what core is told", async () => {
    // This container may not mount anything, so the directory moves to the
    // noexec mount it has.
    const moved = "/run/env-dir-on-a-noexec-mount";
    expect(sh(["sh", "-c", `cp -a ${ENV_DIR} ${moved} && mv ${ENV_DIR} ${ENV_DIR}.kept && ln -s ${moved} ${ENV_DIR}`]).exitCode).toBe(0);
    try {
      await startP();
      expect((await settled()).detail).toContain(`cannot execute ${sandboxExecFile(P)}: /run is mounted noexec`);
      await until("the unit to give up", () => text(sh(["systemctl", "is-active", unitName(P)]).stdout).trim() === "failed");
      expect(await host.observe(P)).toMatchObject({ state: "crashed", detail: expect.stringContaining("is mounted noexec") });
      expect(text(sh(["journalctl", "--unit", unitName(P), "--no-pager", "--output", "cat"]).stdout)).toContain("sandbox self-test failed, not starting");
    } finally {
      expect(sh(["sh", "-c", `rm ${ENV_DIR} && mv ${ENV_DIR}.kept ${ENV_DIR}`]).exitCode).toBe(0);
    }
    await startP();
    expect((await settled()).state).toBe("ok");
  }, 150_000);
});
