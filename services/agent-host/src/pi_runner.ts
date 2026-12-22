/**
 * The `openai_compatible` branch of runner.ts (core task 01a2337d stage 3),
 * run by `burrow-agent@<id>.service` AS THE AGENT'S OWN USER (group
 * `burrow-sandboxed`, no sudo, NoNewPrivileges).
 *
 * 1. Status `starting` in the bridge's status file, so a stale
 *    `config_invalid` / `sandbox_unavailable` does not outlive a restart.
 * 2. The endpoint from the env file (OPENAI_COMPATIBLE_BASE_URL / _MODEL; the
 *    bridge reads the wire, OPENAI_COMPATIBLE_API, from there itself); a
 *    missing one is `config_invalid`, exit 3, and the unit is not restarted.
 * 3. The sandbox for this start (sandbox.ts): a generated /etc/passwd and
 *    /etc/group in the agent's 0700 runtime dir, and the bridge's 0700 socket
 *    dir under it. The `--sandbox-exec` script is the daemon's, not this
 *    process's (sandbox_exec.ts): it is only checked here. A missing one is
 *    exit 1, so systemd tries again while the daemon writes it. A work-dir `.burrow-pi` the
 *    engine replaced with a symlink is removed, so the bridge (outside) never
 *    writes through it.
 * 4. FAIL CLOSED: the self-test, in that sandbox. If it fails, status
 *    `sandbox_unavailable` with the reason, and exit 5 (not restarted).
 * 5. `burrow pi --no-session --sandbox-exec <script> --socket-dir <dir>
 *    --sandbox-socket-dir /run/burrow-pi` in this process's place, with
 *    this process's environment (the bridge allow-lists what the engine gets).
 *    Its exit code is the runner's: 1 (the engine exited) is restarted by
 *    systemd; 2, 3 and 4 are permanent (units.ts PERMANENT_EXIT_CODES).
 */
import { chmodSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { lookup } from "node:dns/promises";
import { userInfo } from "node:os";
import { SANDBOX_GROUP, SANDBOX_SOCKET_DIR, SANDBOXED_HARNESS, piSocketDir, sandboxExecFile } from "./ids.ts";
import { scrubEndpointText } from "./pane.ts";
import { passwdFor, selfTestArgv, selfTestProbes, selfTestVerdict } from "./sandbox.ts";
import { cannotExecute, liveExecStat, sandboxExecProblem, sandboxGroupFile, sandboxPasswdFile, type ExecStat } from "./sandbox_exec.ts";

export const CONFIG_INVALID_EXIT = 3;
export const SANDBOX_UNAVAILABLE_EXIT = 5;
/** Not permanent (units.ts): systemd restarts the unit, and by then the daemon may have written the script. */
export const SCRIPT_MISSING_EXIT = 1;

export type PiRunnerState = "starting" | "config_invalid" | "sandbox_unavailable";

export interface PiRunnerIo {
  env: Record<string, string | undefined>;
  agentId: string;
  workDir: string;
  home: string;
  user: { name: string; uid: number; gid: number };
  /** Write the status file (`<work>/.burrow-pi/status.json`) in the bridge's shape. */
  writeStatus(state: PiRunnerState, detail: string): void;
  /** Write a file this start generates, mode 0600. */
  writeFile(path: string, content: string, mode: number): void;
  /** Create a 0700 dir. */
  mkdir(path: string): void;
  /** The sandbox script's type, owner and mode, or null when it is not there. */
  statScript(path: string): ExecStat | null;
  /** Remove `<work>/.burrow-pi` when it is anything but a real directory. */
  clearForgedStateDir(): void;
  /** The endpoint host's address, resolved outside the sandbox, or null. */
  resolve(host: string): Promise<string | null>;
  /** Run to completion with exactly `env`. */
  capture(argv: string[], env: Record<string, string>): Promise<{ exitCode: number; stdout: string; stderr: string }>;
  /** Run the bridge in this process's place; resolves with its exit code. */
  runBridge(argv: string[]): Promise<number>;
  log(line: string): void;
}

/** The env the self-test runs with: no value from the env file, so no secret. */
export const SELF_TEST_ENV = { PATH: "/usr/local/bin:/usr/bin:/bin", LANG: "C.UTF-8" };

export function bridgeArgv(script: string, socketDir: string): string[] {
  return ["burrow", "pi", "--no-session", "--sandbox-exec", script, "--socket-dir", socketDir, "--sandbox-socket-dir", SANDBOX_SOCKET_DIR];
}

export async function runPiAgent(io: PiRunnerIo): Promise<number> {
  const known = [io.env.OPENAI_COMPATIBLE_API_KEY].filter((v): v is string => typeof v === "string" && v !== "");
  const status = (state: PiRunnerState, detail: string) => io.writeStatus(state, scrubEndpointText(detail, known).slice(0, 300));
  io.clearForgedStateDir();
  status("starting", "");

  const baseUrl = io.env.OPENAI_COMPATIBLE_BASE_URL ?? "";
  const model = io.env.OPENAI_COMPATIBLE_MODEL ?? "";
  let endpoint: URL;
  try {
    endpoint = new URL(baseUrl);
  } catch {
    status("config_invalid", "no endpoint base URL is configured");
    io.log(`${SANDBOXED_HARNESS}: no endpoint base URL; not starting`);
    return CONFIG_INVALID_EXIT;
  }
  if (model === "") {
    status("config_invalid", "no endpoint model is configured");
    io.log(`${SANDBOXED_HARNESS}: no endpoint model; not starting`);
    return CONFIG_INVALID_EXIT;
  }

  const files = passwdFor(io.user.name, io.user.uid, io.user.gid, SANDBOX_GROUP, io.home);
  const script = sandboxExecFile(io.agentId);
  const socketDir = piSocketDir(io.agentId);
  io.mkdir(socketDir);
  io.writeFile(sandboxPasswdFile(io.agentId), files.passwd, 0o600);
  io.writeFile(sandboxGroupFile(io.agentId), files.group, 0o600);
  const problem = sandboxExecProblem(script, io.statScript(script));
  if (problem !== null) {
    status("sandbox_unavailable", problem.reason);
    io.log(`${SANDBOXED_HARNESS}: no sandbox, not starting: ${problem.reason}`);
    return problem.kind === "missing" ? SCRIPT_MISSING_EXIT : SANDBOX_UNAVAILABLE_EXIT;
  }

  const port = endpoint.port !== "" ? Number(endpoint.port) : endpoint.protocol === "https:" ? 443 : 80;
  const host = endpoint.hostname.replace(/^\[|\]$/g, "");
  const address = await io.resolve(host);
  const r = await io.capture(selfTestArgv(script, selfTestProbes(address, port)), { ...SELF_TEST_ENV, HOME: io.home });
  const verdict = selfTestVerdict(r.exitCode, r.stdout, r.stderr);
  if (verdict !== null) {
    status("sandbox_unavailable", verdict);
    io.log(`${SANDBOXED_HARNESS}: sandbox self-test failed, not starting: ${scrubEndpointText(verdict, known)}`);
    return SANDBOX_UNAVAILABLE_EXIT;
  }
  io.log(`${SANDBOXED_HARNESS}: sandbox self-test passed`);
  return await io.runBridge(bridgeArgv(script, socketDir));
}

/** The live {@link PiRunnerIo}, for runner.ts. */
export function livePiRunnerIo(agentId: string, log: (line: string) => void): PiRunnerIo {
  const env = process.env;
  const workDir = process.cwd();
  const home = env.HOME ?? userInfo().homedir;
  const stateDir = `${workDir}/.burrow-pi`;
  const me = userInfo();
  return {
    env,
    agentId,
    workDir,
    home,
    user: { name: me.username, uid: me.uid, gid: me.gid },
    writeStatus(state, detail) {
      mkdirSync(stateDir, { recursive: true, mode: 0o700 });
      const path = `${stateDir}/status.json`;
      const tmp = `${path}.tmp.${process.pid}`;
      writeFileSync(tmp, `${JSON.stringify({ harness: SANDBOXED_HARNESS, state, detail, updated_at: new Date().toISOString() })}\n`, { mode: 0o600 });
      renameSync(tmp, path);
    },
    writeFile(path, content, mode) {
      const tmp = `${path}.tmp.${process.pid}`;
      rmSync(tmp, { force: true });
      writeFileSync(tmp, content, { mode, flag: "wx" });
      chmodSync(tmp, mode);
      renameSync(tmp, path);
    },
    mkdir(path) {
      mkdirSync(path, { recursive: true, mode: 0o700 });
      chmodSync(path, 0o700);
    },
    statScript: liveExecStat,
    clearForgedStateDir() {
      try {
        if (!lstatSync(stateDir).isDirectory()) rmSync(stateDir, { force: true });
      } catch {
        // absent: nothing to clear
      }
    },
    async resolve(host) {
      if (/^[0-9.]+$/.test(host)) return host;
      try {
        return (await lookup(host, { family: 4 })).address;
      } catch {
        return null;
      }
    },
    async capture(argv, childEnv) {
      let p;
      try {
        p = Bun.spawn(argv, { env: childEnv, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
      } catch (e) {
        // Not a crash: the self-test fails, and says why.
        const code = (e as { code?: unknown }).code;
        const path = argv[0] ?? "";
        return { exitCode: 126, stdout: "", stderr: cannotExecute(path, typeof code === "string" ? code : "unknown error", readMounts(), realPath(path)) };
      }
      const [stdout, stderr, exitCode] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
      return { exitCode, stdout, stderr };
    },
    async runBridge(argv) {
      // The bridge runs for the agent's life; its (redacted) output goes to the journal.
      return await Bun.spawn(argv, { stdin: "ignore", stdout: "inherit", stderr: "inherit" }).exited;
    },
    log,
  };
}

function realPath(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
}

function readMounts(): string {
  try {
    return readFileSync("/proc/self/mounts", "utf8");
  } catch {
    return "";
  }
}
