/**
 * What `burrow-agent@<id>.service` runs, AS THE AGENT'S OWN USER.
 *
 * 0. EVERY HARNESS: wait until Burrow lists this agent's tools
 *    (burrow_ready.ts, core task 01a29e5b). Nothing below starts before that.
 *
 * 1. `burrow claude --session suite-agent --remote-terminal` (CLAUDE_LAUNCH),
 *    then the model arguments claude_model.ts decides (burrow-cli hands Claude
 *    any argument it does not know, verbatim),
 *    in the agent's work dir, with no terminal. burrow-cli does all the Claude
 *    wiring (plugin checkout, MCP entries, CLAUDE.md if absent), creates the
 *    tmux session, answers the launch dialogs it knows, and returns. Its tmux
 *    server's socket is under $TMUX_TMPDIR, this agent's 0700 runtime dir (see
 *    units.ts). `--remote-terminal` records the owner's terminal opt-in on the
 *    folder's record (`remoteTerminal`); every start re-runs it, so the opt-in
 *    is back after any restart or image update with no owner action.
 *    Then the terminal host child (terminal_host.ts): `burrow watch
 *    --no-install --host-only`, which serves that terminal to the runtime's
 *    current owner, never types, and is restarted 5 s after it exits. It
 *    never ends the runner.
 * 2. Every few seconds, `burrow pane-status --session suite-agent --answer`:
 *    suite-cli looks at the pane, answers a known dialog if one is up, and
 *    writes the status file the agent host reads. There is no pane classifier
 *    here; it is suite-cli's. Until Claude has listed Burrow's tools, also
 *    second_look.ts, which may end an idle Claude that missed them, once;
 *    steps 0 and 1 then run again in this process.
 * 3. When the session is gone without a stop, exit 1, so systemd's
 *    Restart=on-failure brings the agent back and the host reports `crashed`
 *    if it keeps failing. On SIGTERM (systemctl stop), kill this agent's tmux
 *    server and exit 0.
 *
 * Nothing here ever types into the pane, the terminal host included
 * (`--host-only`). Logging in is the person's, through Anthropic's own flow;
 * the owner's own keystrokes reach the pane only through the terminal core
 * lets that owner open.
 *
 * HARNESS `codex` (core task 01a10315 stage 4; the env file's
 * BURROW_AGENT_HARNESS says which):
 *
 * 0. The owner's terminal, FIRST, so it is there during a pending device
 *    login (core task 01a1f4c6 stage 2): a tmux session `suite-agent`
 *    running the agent's login shell in the work dir, `remoteTerminal` on
 *    the folder's record (burrow-cli's `codex` has no --remote-terminal, so
 *    the runner writes the marker itself, terminal_host.ts
 *    markRemoteTerminal), then the same terminal host child as the Claude
 *    path. Both are re-asserted every POLL_MS while the agent runs, so an
 *    owner who types `exit` gets a fresh shell on the next open. SIGTERM's
 *    `tmux kill-server` ends that shell with the rest.
 * 1r. A METERED agent (CODEX_RELAY_KEY in its env, core task 01a22e45):
 *    the key on stdin to `codex login --with-api-key`, `openai_base_url` and
 *    `model` written into $CODEX_HOME/config.toml (codex_login.ts
 *    ensureRelayLogin), and NO device login. A key Codex refuses is exit 1.
 * 1. Otherwise, while `codex login status` is non-zero, Codex's own device login
 *    (codex_login.ts): the status file carries its URL and one-time code for
 *    the owner to enter on auth.openai.com, and a fresh login starts when one
 *    expires, at most once a minute.
 * 2. Then `burrow codex --no-session` in the work dir, which runs burrow-cli's
 *    Codex bridge in this process's place and returns only when it ends. Not
 *    `--session`: burrow-cli 9a8ef75's `codex` refuses that option by name,
 *    and names its tmux session for the agent, not `suite-agent`, so this
 *    unit supervises the bridge directly, with systemd's restart.
 * 3. Ready (status `ready`) is: the unit is active and `codex login status`
 *    exits 0. `burrow pane-status` reads a Claude pane and is not used.
 *
 * HARNESS `openai_compatible` (core task 01a2337d stage 3): pi_runner.ts.
 * The bridge (`burrow pi --no-session`) runs here, outside; the engine runs
 * in a per-agent bwrap sandbox (sandbox.ts) after a self-test that fails
 * closed.
 */
import { mkdirSync } from "node:fs";
import { readToolsState, waitForBurrow, writeToolsState, type ListedAt, type ReadyIo, type StartAnswer } from "./burrow_ready.ts";
import { SecondLook, liveLookIo, type LookIo } from "./second_look.ts";
import { SESSION, channelFile, statusFile, toolsStateFile } from "./ids.ts";
import { SANDBOXED_HARNESS } from "./ids.ts";
import { livePiRunnerIo, runPiAgent } from "./pi_runner.ts";
import { userInfo } from "node:os";
import { modelArgs, readSettingsFiles, type ModelInputs } from "./claude_model.ts";
import { assertCodexTerminal, superviseTerminalHost, type CodexTerminal, type TerminalHostIo } from "./terminal_host.ts";
import {
  codexEnv,
  codexHomeFor,
  ensureCodexLogin,
  ensureRelayLogin,
  relayFromEnv,
  writeStatusFile,
  type CodexRelay,
  type CodexLoginIo,
  type CodexLoginOptions,
} from "./codex_login.ts";

export const POLL_MS = 5_000;

export interface RunnerIo {
  spawn(argv: string[]): Promise<{ exitCode: number; stdout: string }>;
  sleep(ms: number): Promise<void>;
  log(line: string): void;
  stopping(): boolean;
}

/** What {@link runAgent} also needs: the env and settings files its model rules read. */
export interface ClaudeRunnerIo extends RunnerIo {
  modelInputs(): ModelInputs;
}

/** One check. Returns false when the session is gone. */
export async function alive(io: RunnerIo, session: string): Promise<boolean> {
  const status = await io.spawn(["burrow", "pane-status", "--session", session, "--answer"]);
  if (status.exitCode === 0) return true;
  if (status.exitCode === 1) return false;
  // An older burrow-cli without pane-status (exit 2): fall back to tmux itself.
  return (await io.spawn(["tmux", "has-session", "-t", `=${session}`])).exitCode === 0;
}

/** Step 1's launch. `--remote-terminal` is the owner's terminal opt-in, re-recorded on every start. */
export function claudeLaunch(session: string = SESSION): string[] {
  return ["burrow", "claude", "--session", session, "--remote-terminal"];
}
export const CLAUDE_LAUNCH = claudeLaunch(SESSION);

/** What {@link runAgent} needs to look once more after a launch (second_look.ts). */
export interface BurrowTools {
  /** From the wait before this start. */
  listedAt: ListedAt;
  look: LookIo;
  /** The wait again, before the one relaunch. */
  wait(): Promise<StartAnswer>;
}

export async function runAgent(io: ClaudeRunnerIo, session: string = SESSION, terminal?: TerminalHostIo, tools?: BurrowTools): Promise<number> {
  let listedAt = tools?.listedAt;
  for (let restarted = false; ; restarted = true) {
    const model = modelArgs(io.modelInputs());
    io.log(model.log);
    const launched = await io.spawn([...claudeLaunch(session), ...model.args]);
    // `burrow claude` ends by trying to attach, which fails with no terminal; its
    // exit code says nothing about the session. The session is the truth.
    io.log(`burrow claude returned ${launched.exitCode}`);
    // After the launch, so the record already carries remoteTerminal. Not awaited:
    // it runs for the agent's life and never decides the runner's exit.
    if (terminal !== undefined && !restarted) void superviseTerminalHost(terminal);
    const look = tools === undefined ? null : new SecondLook(tools.look, listedAt, restarted);
    for (;;) {
      if (io.stopping()) return 0;
      if (!(await alive(io, session))) {
        if (io.stopping()) return 0;
        io.log(`session ${session} is gone without a stop; exiting so systemd can restart it`);
        return 1;
      }
      if ((await look?.tick()) === "restart") break;
      await io.sleep(POLL_MS);
    }
    const again = await tools!.wait();
    if (!again.start) return 1;
    listedAt = again.listedAt;
  }
}

/**
 * The Codex bridge, its mode spelled out (core task 01a29beb): no sandbox of
 * Codex's own and every command approved, because nobody is there to approve
 * one. It is the match of a Claude agent's `--dangerously-skip-permissions`;
 * what separates agents is each one's Unix user. It is also burrow-cli's
 * default today, and named here so a changed default cannot change it.
 */
export const CODEX_BRIDGE = ["burrow", "codex", "--no-session", "--sandbox", "danger-full-access", "--approvals", "accept"];

/**
 * The codex loop (steps 1-3 above). `io.spawn` of the bridge returns when the
 * bridge ends; without a stop that is a failure, so systemd restarts it.
 */
export async function runCodexAgent(
  io: RunnerIo,
  login: CodexLoginIo,
  agentId: string,
  opts: CodexLoginOptions,
  runBridge: (argv: string[]) => Promise<number> = async (argv) => (await io.spawn(argv)).exitCode,
  terminal?: CodexTerminal,
  session: string = SESSION,
  relay: CodexRelay | null = null,
  writeConfig?: (codexHome: string, relay: CodexRelay) => void,
): Promise<number> {
  login.writeStatus({ state: "starting" });
  let finished = false;
  if (terminal !== undefined) {
    const last = { v: "" };
    // Session and marker before the host starts, so its first pass finds both.
    await assertCodexTerminal(terminal, session, io.log, last);
    void superviseTerminalHost({ ...terminal.host, stopping: () => terminal.host.stopping() || finished });
    void (async () => {
      for (;;) {
        await io.sleep(POLL_MS);
        if (io.stopping() || finished) return;
        await assertCodexTerminal(terminal, session, io.log, last);
      }
    })().catch(() => {});
  }
  try {
    if (relay !== null) {
      const result = await ensureRelayLogin(agentId, login, opts, relay, writeConfig);
      if (result === "stopping") return 0;
      if (result === "failed") return 1;
    } else if (!(await ensureCodexLogin(agentId, login, opts))) return 0;
    login.writeStatus({ state: "ready" });
    const exitCode = await runBridge(CODEX_BRIDGE);
    if (io.stopping()) return 0;
    io.log(`burrow codex --no-session exited ${exitCode} without a stop; exiting so systemd can restart it`);
    login.writeStatus({ state: "starting", detail: "the Codex bridge exited" });
    return 1;
  } finally {
    finished = true;
  }
}

/** One way to run an agent, per harness. Each resolves with the runner's exit code. */
export interface Engines {
  pi(): Promise<number>;
  codex(): Promise<number>;
  claude(listedAt: ListedAt): Promise<number>;
}

/** Step 0, then the harness. The one place an engine is started from. */
export async function runHarness(harness: string | undefined, ready: ReadyIo, engines: Engines): Promise<number> {
  const answer = await waitForBurrow(ready);
  if (!answer.start) return 1;
  if (harness === SANDBOXED_HARNESS) return await engines.pi();
  if (harness === "codex") return await engines.codex();
  return await engines.claude(answer.listedAt);
}

if (import.meta.main) {
  let stopping = false;
  let waiting: { kill(): void } | null = null;
  const io: RunnerIo = {
    async spawn(argv) {
      const proc = Bun.spawn(argv, { stdin: "ignore", stdout: "pipe", stderr: "inherit" });
      if (argv[1] === "tools-ready") waiting = proc;
      const [stdout, exitCode] = await Promise.all([new Response(proc.stdout).text(), proc.exited]);
      return { exitCode, stdout };
    },
    sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
    log: (line) => console.error(`burrow-agent: ${line}`),
    stopping: () => stopping,
  };
  const agentId = process.env.BURROW_AGENT_ID ?? "";
  const toolsFile = toolsStateFile(agentId);
  const writeState: ReadyIo["writeState"] = (state) => {
    try {
      writeToolsState(toolsFile, state);
    } catch (e) {
      io.log(`${toolsFile} not written: ${e instanceof Error ? e.message : "error"}`);
    }
  };
  const ready: ReadyIo = { spawn: io.spawn, writeState, log: io.log };
  process.on("SIGTERM", () => {
    stopping = true;
    // A stop ends the wait for Burrow at once, and leaves no file saying it still waits.
    waiting?.kill();
    if (readToolsState(toolsFile)?.state === "waiting") writeState(null);
    // This agent's own tmux server only: TMUX_TMPDIR points at its runtime dir.
    // For codex that is also the owner's shell session (step 0).
    Bun.spawnSync(["tmux", "kill-server"]);
    process.exit(0);
  });
  const terminal: TerminalHostIo = {
    // Its own output goes to the journal (`terminal <runtime_id>: attached for session suite-agent`).
    start: (argv) => ({ exited: Bun.spawn(argv, { stdin: "ignore", stdout: "inherit", stderr: "inherit" }).exited }),
    sleep: io.sleep,
    log: io.log,
    stopping: io.stopping,
  };
  // core task 01a2337d stage 3: the bridge outside, the engine in a sandbox (pi_runner.ts).
  const pi = () => runPiAgent(livePiRunnerIo(agentId, io.log));
  const codex = async (): Promise<number> => {
    const codexHome = codexHomeFor(process.cwd());
    mkdirSync(codexHome, { recursive: true, mode: 0o700 });
    // A stop's SIGTERM exits above; systemd's KillMode=control-group ends a
    // login or bridge child with the unit.
    const login: CodexLoginIo = {
      start(argv, env, onStdout) {
        const proc = Bun.spawn(argv, { env, stdin: "ignore", stdout: "pipe", stderr: "inherit" });
        const decoder = new TextDecoder();
        const pump = (async () => {
          for await (const chunk of proc.stdout) onStdout(decoder.decode(chunk, { stream: true }));
        })();
        return {
          exited: pump.then(() => proc.exited),
          kill: () => proc.kill(),
        };
      },
      async exitCode(argv, env) {
        const proc = Bun.spawn(argv, { env, stdin: "ignore", stdout: "ignore", stderr: "ignore" });
        return await proc.exited;
      },
      // The relay key goes in on stdin only. Output is discarded: `codex login
      // status` prints a masked key, and an error could echo what it read.
      async feed(argv, env, stdin) {
        const proc = Bun.spawn(argv, { env, stdin: "pipe", stdout: "ignore", stderr: "ignore" });
        proc.stdin.write(stdin);
        await proc.stdin.end();
        return await proc.exited;
      },
      writeStatus: (status) => writeStatusFile(statusFile(agentId), status),
      now: () => Date.now(),
      sleep: io.sleep,
      log: io.log,
      stopping: io.stopping,
    };
    const opts = { codexBin: "codex", codexHome, env: codexEnv(process.env, codexHome) };
    const relay = relayFromEnv(process.env);
    if (typeof relay === "string") {
      io.log(`codex relay settings refused: ${relay}`);
      writeStatusFile(statusFile(agentId), { state: "starting", detail: "the relay settings are incomplete" });
      return 1;
    }
    // The bridge runs for the agent's life: its output goes to the journal, not a buffer.
    const runBridge = async (argv: string[]) => await Bun.spawn(argv, { stdin: "ignore", stdout: "inherit", stderr: "inherit" }).exited;
    const me = userInfo();
    const codexTerminal: CodexTerminal = {
      host: terminal,
      shell: io,
      home: process.env.HOME ?? me.homedir,
      workDir: process.cwd(),
      loginShell: me.shell ?? "/bin/bash",
    };
    return await runCodexAgent(io, login, agentId, opts, runBridge, codexTerminal, SESSION, relay);
  };
  const modelInputs = () => ({ env: process.env, files: readSettingsFiles(process.env.HOME ?? userInfo().homedir, process.cwd()) });
  const look = liveLookIo({ session: SESSION, channelFile: channelFile(agentId), spawn: io.spawn, writeState, sleep: io.sleep, log: io.log });
  const claude = (listedAt: ListedAt) => runAgent({ ...io, modelInputs }, SESSION, terminal, { listedAt, look, wait: () => waitForBurrow(ready) });
  process.exit(await runHarness(process.env.BURROW_AGENT_HARNESS, ready, { pi, codex, claude }));
}
