/**
 * The protocol: core's commands in, observed state out.
 *
 *   in   agent.start | agent.restart  {agent_id, runtime_id, runtime_token, harness, core_url, env, files}
 *        agent.restart + ref          the same, answered by agent.restarted (tools.ts)
 *        agent.stop                   {agent_id}
 *        agent.logs                   {agent_id, lines, ref}
 *        agent.pane                   {agent_id, lines, ref}              read only (pane.ts)
 *        agent.file_read              {agent_id, key, ref}                one file, redacted (files.ts)
 *        agent.check_auth             {agent_id, ref}                     does its API key / sign-in work? (auth.ts)
 *        agent.claude_login_start     {agent_id, ref}                     start its own `claude auth login` (claude_login.ts)
 *        agent.claude_login_code      {agent_id, ref, code}               the owner's pasted code, to that login's stdin only
 *        agent.claude_logout          {agent_id, ref}                     `claude auth logout` as the agent
 *        host.env_names               {agent_id?, ref}                    env NAMES only, never values
 *        host.admin                   {op, service, tag?, ref}            restart|deploy|rollback, full_root only
 *   join hello                        {profile, full_root, features, build}
 *                                     features: HOST_FEATURES; build: the services/agent-host
 *                                     git tree id this code was built from, or "unknown" (build.ts)
 *   out  host.inventory               {profile, agents: [observation]}   on every join
 *        agent.state                  observation                         on every change
 *        agent.log                    {ref, agent_id, lines}
 *        agent.pane                   {ref, agent_id, lines, hidden}
 *        agent.file                   {ref, agent_id, content, sha256} | {ref, agent_id, error}
 *        agent.auth                   {ref, agent_id, result}             ok | rejected | unknown
 *                                     rejected: an API key's 401, or a subscription login Claude Code
 *                                     says is gone or whose pane ends in an auth error (checkSignIn)
 *        agent.restarted              {ref, agent_id, outcome, before, after}   tool snapshots, names only
 *        agent.claude_login           {ref, agent_id, result, url?, account?, plan?}
 *                                     url (start only) | ok (+ account, plan) | bad_code |
 *                                     no_subscription | no_session | failed
 *        host.reply                   {ref, result}                       answer to host.env_names | host.admin
 *
 * An observation's `login` is `{step}`, except a Codex agent at its device
 * login (step `device_code`), whose `{step, url, code}` is forwarded as is:
 * core shows the owner the auth.openai.com URL and the one-time code to
 * enter there (agents.ts `deviceLogin`, codex_login.ts). A new code is a
 * change, so it is reported like any other (`key` includes `login`).
 *
 * A Claude login (task 01a1b365; it reverses 01a17b10's "Burrow never relays
 * a Claude login" for the owner's own agent on the same install): the
 * claude.com sign-in URL goes ONLY into the ref'd `agent.claude_login` reply
 * to the start that asked for it, never into an observation, `agent.state`
 * or the inventory; the pasted code goes only to that login child's stdin
 * and is never echoed, logged or put in an argv. `claude auth status --json`
 * decides the reply, and an `ok` restarts the agent's unit so `burrow claude`
 * starts logged in.
 *
 * An agent whose key a check found `rejected` reads `needs_login` (detail
 * `auth_error`) until its next start, which is the only thing that can give
 * it a new key.
 *
 * A subscription-login Claude Code agent is looked at on every watch, not only
 * when core asks (sign_in.ts, core task 01a29d2c). While Claude Code itself
 * says it is signed out it reads `needs_login`: detail `auth_error` when its
 * pane shows a sign-in that failed, else `not_logged_in` (core tells the
 * admins about the first, which for a first-time setup would be wrong). It
 * returns to `running` by itself. An auth error in its pane that a signed-in
 * agent can have (`OAuth token revoked`) still counts on check_auth alone, and
 * until the error is no longer the last turn.
 *
 * The host REPORTS its profile (`AGENT_HOST_PROFILE`, set by packaging); core
 * displays it and never branches on it.
 *
 * Commands for one agent run one at a time, in arrival order, so a stop that
 * arrives during a start waits for it rather than racing it.
 */
import {
  SUPPORTED_HARNESSES,
  agentLogs,
  knownAgents,
  observeAgent,
  parseStart,
  statusSaysLogin,
  startAgent,
  knownSecrets,
  readPiStatus,
  type PiStatus,
  stopAgent,
  type AgentsDeps,
  type Observation,
  type StartCommand,
} from "./agents.ts";
import { SignIn } from "./sign_in.ts";
import { authHeaders, checkApiKey, paneAuthFailure, PANE_AUTH_LINES, piAuthResult, readAgentEnv, type AuthResult, type Fetch } from "./auth.ts";
import { isFileKey, readAgentFileRaw, redactForRead, sha256Hex } from "./files.ts";
import { SANDBOXED_HARNESS, homeDir, isAgentId, userName, workDir } from "./ids.ts";
import { snapshotTools, type ProbeUser, type ToolSnapshot } from "./tools.ts";
import { agentPane, captureArgv, redactSandboxedOutput } from "./pane.ts";
import { ClaudeLogin, liveLoginSpawn, restartArgv } from "./claude_login.ts";
import { ensureAgentUser } from "./users.ts";
import { assertNoSecretsInArgv, type Runner } from "./exec.ts";
import { deployService, restartService, rollbackService, type AdminResult, type DockerFetch } from "./docker.ts";
import type { Payload } from "./phoenix.ts";
import { UNKNOWN_BUILD } from "./build.ts";

export interface Transport {
  push(event: string, payload: Payload): Promise<string>;
}

export const WATCH_MS = 5_000;

/**
 * Commands this host handles that a host built before them silently ignores.
 * Core reads the list from the hello and refuses a command the connected host
 * does not list, at once and by name, instead of pushing it into a host that
 * will never answer. A full_machine host's daemon is installed at boot from the
 * agent-host image and is not moved by core's updater, so it can be older than
 * core: a hosted install's ran 31 Oct code with no Claude login while its
 * core asked for one, and every "Connect AI" waited out core's 35 s for
 * nothing and showed "Burrow didn't answer".
 */
export const HOST_FEATURES = ["claude_login"] as const;

export class Host {
  private readonly last = new Map<string, string>();
  private readonly queues = new Map<string, Promise<void>>();
  /** Agents whose API key a check found rejected since their last start. */
  private readonly authRejected = new Set<string>();
  /**
   * Subscription-login agents whose pane a check found showing an auth error
   * although Claude Code did not say it is signed out. Not sticky:
   * {@link observe} re-reads the pane and drops the agent once the error is
   * no longer the last turn. A pane that cannot be read drops nothing.
   */
  private readonly paneRejected = new Set<string>();

  constructor(
    private readonly deps: AgentsDeps,
    private readonly transport: Transport,
    private readonly profile: string,
    private readonly auth: AuthDeps = liveAuthDeps,
    /** True only when the install enabled `[agents] full_root`; advertised in the hello. */
    private readonly fullRoot: boolean = false,
    private readonly docker: DockerFetch | null = null,
    restart?: Partial<RestartDeps>,
    claude?: ClaudeLogin,
    /** The BUILD_TREE tree id (build.ts `readBuildTree`), advertised in the hello. */
    private readonly build: string = UNKNOWN_BUILD,
    watch?: Partial<WatchDeps>,
  ) {
    this.watchDeps = {
      agents: knownAgents,
      observe: observeAgent,
      now: () => Date.now(),
      sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
      ...watch,
    };
    this.claude =
      claude ??
      new ClaudeLogin({ spawn: liveLoginSpawn(deps.secrets, assertNoSecretsInArgv), runner: deps.runner, secrets: deps.secrets, log: deps.log });
    this.restartDeps = {
      snapshot: (user) => snapshotTools({ runner: deps.runner }, user),
      sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
      waitMs: RESTART_WAIT_MS,
      pollMs: 1_000,
      startAgent,
      ...restart,
    };
    this.signIn = new SignIn({
      now: this.watchDeps.now,
      sleep: this.watchDeps.sleep,
      status: async (id) => (await this.claude.statusOffline(id))?.loggedIn ?? null,
      log: deps.log,
      changed: (id) => void this.enqueue(id, async () => this.report(await this.observe(id))),
    });
  }

  private readonly restartDeps: RestartDeps;
  private readonly claude: ClaudeLogin;
  private readonly watchDeps: WatchDeps;
  private readonly signIn: SignIn;

  /**
   * The host's hello: its profile, whether full root is on, the commands it
   * understands beyond the original set ({@link HOST_FEATURES}), and the
   * agent-host tree it was built from (`build`, "unknown" when not stamped).
   */
  hello(): Payload {
    return { profile: this.profile, full_root: this.fullRoot, features: [...HOST_FEATURES], build: this.build };
  }

  /** Env names (never values) of one agent's env file. Answered as `host.reply`. */
  async handleEnvNames(payload: Payload): Promise<void> {
    const { agent_id: agentId, ref } = payload;
    if (typeof ref !== "string") return;
    const names = isAgentId(agentId) ? Object.keys(this.auth.readEnv(agentId) ?? {}).sort() : [];
    await this.transport.push("host.reply", { ref, result: { names } });
  }

  /**
   * restart | deploy | rollback of a compose service. Without full root the
   * answer is `requires_full_root` and the socket is never touched.
   */
  async handleAdmin(payload: Payload): Promise<void> {
    const { op, service, tag, ref } = payload;
    if (typeof ref !== "string") return;
    const reply = (result: AdminResult): Promise<string> => this.transport.push("host.reply", { ref, result: result as unknown as Payload });
    if (!this.fullRoot || this.docker === null) {
      await reply({ error: "requires_full_root", manifest_key: "agents.full_root" });
      return;
    }
    if (typeof service !== "string" || service.trim() === "") {
      await reply({ error: "invalid", detail: "service is required" });
      return;
    }
    try {
      const t = typeof tag === "string" && tag !== "" ? tag : undefined;
      if (op === "restart") await reply(await restartService(this.docker, service));
      else if (op === "deploy" && t !== undefined) await reply(await deployService(this.docker, service, t));
      else if (op === "rollback") await reply(await rollbackService(this.docker, service, t));
      else await reply({ error: "invalid", detail: "op must be restart, deploy (with tag) or rollback" });
    } catch (error) {
      await reply({ error: "failed", detail: error instanceof Error ? error.message : String(error) });
    }
  }

  /** What the host reports: the unit and status file, then a rejected key or sign-in on top. */
  async observe(agentId: string): Promise<Observation> {
    const o = await this.watchDeps.observe(this.deps, agentId);
    return this.withVerdicts(o, this.paneRejected.has(agentId) ? await this.readPane(agentId) : null);
  }

  /** `o` with what the checks found on top. `pane` is the one just read, null when it was not. */
  private withVerdicts(o: Observation, pane: string | null): Observation {
    const id = o.agent_id;
    if (pane !== null && this.paneRejected.has(id) && paneAuthFailure(pane) === null) this.paneRejected.delete(id);
    if (this.authRejected.has(id) || this.paneRejected.has(id)) return withAuth(o, true);
    const held = this.signIn.held(id);
    return held === null ? o : withAuth(o, true, held);
  }

  /** The agent's pane, or null when it cannot be read. Pane text stays here. */
  private readPane(agentId: string): Promise<string | null> {
    return this.auth.readPane ? this.auth.readPane(agentId) : capturePane(this.deps.runner, agentId);
  }

  /**
   * One look at an agent for {@link watch}. The pane of a subscription agent
   * that is up is read and handed to the sign-in check, which may ask Claude
   * Code in the background. The pane and the login of any other agent (an API
   * key, Burrow credits, Codex, sandboxed) are never read here.
   */
  private async look(agentId: string): Promise<Observation> {
    let launch = "";
    const o = await this.watchDeps.observe(this.deps, agentId, (id) => (launch = id));
    const ready = o.state === "running" && subscriptionClaude(this.auth.readEnv(agentId));
    const pane = ready ? await this.readPane(agentId) : null;
    this.signIn.look(agentId, { ready, launch, pane });
    return this.withVerdicts(o, pane);
  }

  /** Serialise work per agent. */
  private enqueue(agentId: string, work: () => Promise<void>): Promise<void> {
    const prev = this.queues.get(agentId) ?? Promise.resolve();
    const next = prev.then(work, work).catch((error: unknown) => {
      this.deps.log(`agent ${agentId}: ${error instanceof Error ? error.message : String(error)}`);
    });
    this.queues.set(agentId, next);
    return next;
  }

  async inventory(): Promise<void> {
    const agents: Observation[] = [];
    for (const id of this.watchDeps.agents()) agents.push(await this.observe(id));
    for (const o of agents) this.last.set(o.agent_id, key(o));
    await this.transport.push("host.inventory", { profile: this.profile, agents: agents as unknown as Payload[] });
  }

  async report(o: Observation, force = false): Promise<void> {
    const k = key(o);
    if (!force && this.last.get(o.agent_id) === k) return;
    this.last.set(o.agent_id, k);
    // Already scrubbed (agents.ts observePi). The agent's own journal has it too.
    if (o.state === "crashed" && o.detail?.startsWith("sandbox_unavailable")) this.deps.log(`agent ${o.agent_id}: ${o.detail}`);
    await this.transport.push("agent.state", o as unknown as Payload);
  }

  /** One pass over every known agent, reporting what changed. */
  async watch(): Promise<void> {
    for (const id of this.watchDeps.agents()) {
      await this.enqueue(id, async () => this.report(await this.look(id)));
    }
  }

  handleStart(payload: Payload): Promise<void> {
    const cmd = parseStart(payload);
    if (typeof cmd === "string") {
      this.deps.log(`agent.start refused: ${cmd}`);
      return Promise.resolve();
    }
    return this.enqueue(cmd.agent_id, async () => {
      await this.start(cmd);
    });
  }

  /** The start itself, inside the agent's queue. False when the harness is not runnable here. */
  private async start(cmd: StartCommand): Promise<boolean> {
    if (!SUPPORTED_HARNESSES.has(cmd.harness)) {
      await this.report(
        { agent_id: cmd.agent_id, state: "stopped", detail: `harness ${cmd.harness} is not available on this host yet`, files_applied: null },
        true,
      );
      return false;
    }
    // A start is the only way an agent gets a new key: forget the old verdict.
    this.authRejected.delete(cmd.agent_id);
    this.paneRejected.delete(cmd.agent_id);
    this.signIn.forget(cmd.agent_id);
    await this.report({ agent_id: cmd.agent_id, state: "starting", detail: null, files_applied: null }, true);
    try {
      await this.restartDeps.startAgent(this.deps, cmd);
    } catch (error) {
      await this.report(
        { agent_id: cmd.agent_id, state: "crashed", detail: error instanceof Error ? error.message : String(error), files_applied: null },
        true,
      );
      throw error;
    }
    await this.report(await this.observe(cmd.agent_id));
    return true;
  }

  /**
   * `agent.restart`. Without a `ref` it is a start (the old contract). With
   * one (task 01a17b1c stage 4) the host also answers `agent.restarted`
   * `{ref, agent_id, outcome, before, after}`: a tool snapshot BEFORE the
   * files are rewritten (what the running agent loaded at its last start),
   * the restart, a wait for the agent to come back, and a snapshot after.
   * An agent at a login screen is not probed: before and after are null.
   * The same command, never a second restart path.
   */
  handleRestart(payload: Payload): Promise<void> {
    const ref = typeof payload.ref === "string" && payload.ref !== "" ? payload.ref : null;
    if (ref === null) return this.handleStart(payload);
    const cmd = parseStart(payload);
    if (typeof cmd === "string") {
      this.deps.log(`agent.restart refused: ${cmd}`);
      const agentId = isAgentId(payload.agent_id) ? payload.agent_id : "";
      return this.transport.push("agent.restarted", { ref, agent_id: agentId, outcome: "gone", before: null, after: null }).then(() => undefined);
    }
    return this.enqueue(cmd.agent_id, async () => {
      const id = cmd.agent_id;
      const user = { name: userName(id), home: homeDir(id), work: workDir(id) };
      let outcome = "gone";
      let before: ToolSnapshot | null = null;
      let after: ToolSnapshot | null = null;
      try {
        const loginBefore = (await this.observe(id)).state === "needs_login";
        before = loginBefore ? null : await this.restartDeps.snapshot(user);
        if (await this.start(cmd)) {
          outcome = await this.waitBack(id);
          after = outcome === "needs_login" || loginBefore ? null : await this.restartDeps.snapshot(user);
          if (outcome === "needs_login") before = null;
        }
      } finally {
        await this.transport.push("agent.restarted", {
          ref,
          agent_id: id,
          outcome,
          before: before as unknown as Payload,
          after: after as unknown as Payload,
        });
      }
    });
  }

  /** Until the agent reads running (ready), needs_login, crashed (gone), or the wait runs out. */
  private async waitBack(agentId: string): Promise<string> {
    const deadline = Date.now() + this.restartDeps.waitMs;
    for (;;) {
      const o = await this.observe(agentId);
      if (o.state === "running") return "ready";
      if (o.state === "needs_login") return "needs_login";
      if (o.state === "crashed") return "gone";
      if (Date.now() >= deadline) return "timeout";
      await this.restartDeps.sleep(this.restartDeps.pollMs);
    }
  }

  handleStop(payload: Payload): Promise<void> {
    const agentId = payload.agent_id;
    if (!isAgentId(agentId)) return Promise.resolve();
    return this.enqueue(agentId, async () => {
      this.signIn.forget(agentId);
      await stopAgent(this.deps, agentId);
      await this.report(await this.observe(agentId), true);
    });
  }

  async handleLogs(payload: Payload): Promise<void> {
    const { agent_id: agentId, lines, ref } = payload;
    if (!isAgentId(agentId) || typeof ref !== "string") return;
    const out = await agentLogs(this.deps, agentId, typeof lines === "number" ? lines : 200);
    await this.transport.push("agent.log", { ref, agent_id: agentId, lines: out });
  }

  /** Recent pane text, read only, login screens withheld (pane.ts). */
  async handlePane(payload: Payload, pane: PaneDeps = { statusSaysLogin }): Promise<void> {
    const { agent_id: agentId, lines, ref } = payload;
    if (!isAgentId(agentId) || typeof ref !== "string") return;
    const env = this.auth.readEnv(agentId);
    if (env?.BURROW_AGENT_HARNESS === SANDBOXED_HARNESS) {
      // No pane: the bridge's own journal lines, scrubbed again with the
      // endpoint rules and every secret this host holds (pane.ts).
      const raw = await agentLogs(this.deps, agentId, typeof lines === "number" ? lines : 80);
      const out = redactSandboxedOutput(raw, [...knownSecrets(env), ...this.deps.secrets.values()]);
      await this.transport.push("agent.pane", { ref, agent_id: agentId, lines: out.lines, hidden: out.hidden, harness: SANDBOXED_HARNESS });
      return;
    }
    const out = await agentPane(this.deps.runner, agentId, typeof lines === "number" ? lines : 80, pane.statusSaysLogin(agentId));
    await this.transport.push("agent.pane", { ref, agent_id: agentId, lines: out.lines, hidden: out.hidden });
  }

  /**
   * One file of the agent's work dir, for Compare. Read as the agent, redacted
   * here (a secret value never leaves the machine) and again in core; the hash
   * is over the full bytes so core can use it as a precondition.
   */
  async handleFileRead(payload: Payload): Promise<void> {
    const { agent_id: agentId, key, ref } = payload;
    if (!isAgentId(agentId) || typeof ref !== "string") return;
    if (typeof key !== "string" || !isFileKey(key)) {
      await this.transport.push("agent.file", { ref, agent_id: agentId, error: "invalid_key" });
      return;
    }
    const r = await readAgentFileRaw(this.deps.runner, { name: userName(agentId), work: workDir(agentId) }, key);
    if (r.status === "ok") {
      await this.transport.push("agent.file", { ref, agent_id: agentId, content: redactForRead(key, r.content), sha256: sha256Hex(r.content) });
    } else {
      await this.transport.push("agent.file", { ref, agent_id: agentId, error: r.status === "not_found" ? "not_found" : "unreadable" });
    }
  }

  /**
   * core's no-reply watchdog asks whether the agent's key still works. The
   * answer goes back first; a rejected key then changes the observed state
   * (needs_login), which is reported as any change is.
   *
   * A Claude Code agent on a subscription login has no key to check:
   * {@link checkSignIn}. The result enum is unchanged, so an older core reads
   * the answer as it always has.
   */
  handleCheckAuth(payload: Payload): Promise<void> {
    const { agent_id: agentId, ref } = payload;
    if (!isAgentId(agentId) || typeof ref !== "string") return Promise.resolve();
    if (subscriptionClaude(this.auth.readEnv(agentId))) {
      return this.checkSignIn(agentId, ref).catch((error: unknown) => {
        this.deps.log(`agent ${agentId}: sign-in check failed: ${error instanceof Error ? error.name : "error"}`);
      });
    }
    return this.enqueue(agentId, async () => {
      const env = this.auth.readEnv(agentId);
      const result =
        env?.BURROW_AGENT_HARNESS === SANDBOXED_HARNESS
          ? piAuthResult((this.auth.readPiStatus ?? readPiStatus)(agentId))
          : await checkApiKey(env, this.auth.fetch);
      this.deps.log(`agent ${agentId}: API key check: ${result}`);
      await this.transport.push("agent.auth", { ref, agent_id: agentId, result });
      if (result === "rejected") {
        this.authRejected.add(agentId);
        await this.report(await this.observe(agentId));
      }
    });
  }

  /**
   * check_auth for a subscription agent. `rejected` when Claude Code says it
   * is signed out, or when the last turn failed with an auth error its answer
   * does not settle: any error when there was no answer, and one a signed-in
   * agent can have (`OAuth token revoked`) when it says it is signed in. Not
   * when that same screen was there at this launch's first check: that is an
   * old error drawn again.
   *
   * Outside the agent's queue, because it waits for the answer; core waits 10 s
   * for this one. The log names the matched constant, never a pane line.
   */
  private async checkSignIn(agentId: string, ref: string): Promise<void> {
    const life = this.signIn.life(agentId);
    const pane = await this.readPane(agentId);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const signedIn = await Promise.race([
      this.signIn.ask(agentId, "core", pane),
      new Promise<null>((r) => (timer = setTimeout(() => r(null), CHECK_AUTH_WAIT_MS))),
    ]);
    clearTimeout(timer);
    let paneError = pane === null ? null : paneAuthFailure(pane);
    if (paneError !== null && signedIn === true && SIGNED_OUT_ERRORS.has(paneError)) paneError = null;
    if (paneError !== null && signedIn !== false && this.signIn.isRedrawn(agentId, pane!)) paneError = null;
    const result: AuthResult = signedIn === false || paneError !== null ? "rejected" : "unknown";
    this.deps.log(`agent ${agentId}: sign-in check: ${result}${paneError === null ? "" : ` (${paneError})`}`);
    await this.transport.push("agent.auth", { ref, agent_id: agentId, result });
    if (result !== "rejected") return;
    await this.enqueue(agentId, async () => {
      // A start or stop since then voids what this check saw.
      if (this.signIn.life(agentId) !== life) return;
      if (signedIn !== false) this.paneRejected.add(agentId);
      await this.report(await this.observe(agentId));
    });
  }

  /**
   * `agent.claude_login_start` (claude_login.ts): a fresh `claude auth
   * login` as the agent, answered `agent.claude_login {ref, agent_id,
   * result: "url", url}`. The URL is in that reply and nowhere else.
   *
   * The login runs as the agent's own user, in its home: an agent that was
   * never started on this host has neither, so the user is made first, as
   * prepareAgent makes it for a claude_code start (AGENTS_GROUP; a Claude
   * login is never the sandboxed harness). If that fails the reply is
   * `failed` at once, so core does not wait out its timeout.
   */
  handleClaudeLoginStart(payload: Payload): Promise<void> {
    const t = loginTarget(payload);
    if (t === null) return Promise.resolve();
    return this.enqueue(t.agentId, async () => {
      try {
        await ensureAgentUser(this.deps.runner, t.agentId);
      } catch (error) {
        this.deps.log(`agent ${t.agentId}: claude login: could not create its user (${error instanceof Error ? error.name : "unknown"})`);
        await this.transport.push("agent.claude_login", { ref: t.ref, agent_id: t.agentId, result: "failed" });
        return;
      }
      const reply = await this.claude.start(t.agentId);
      await this.transport.push("agent.claude_login", { ref: t.ref, agent_id: t.agentId, ...reply });
    });
  }

  /**
   * `agent.claude_login_code`: the code is taken out of the payload at once
   * (nothing that later logs or inspects the payload can see it) and goes
   * only to the waiting login's stdin. On `ok` the agent's unit restarts.
   */
  handleClaudeLoginCode(payload: Payload): Promise<void> {
    const code = payload.code;
    delete payload.code;
    const t = loginTarget(payload);
    if (t === null) return Promise.resolve();
    return this.enqueue(t.agentId, async () => {
      const reply = await this.claude.submit(t.agentId, code);
      await this.transport.push("agent.claude_login", { ref: t.ref, agent_id: t.agentId, ...reply });
      if (reply.result !== "ok") return;
      this.signIn.forget(t.agentId);
      this.paneRejected.delete(t.agentId);
      const r = await this.deps.runner.run(restartArgv(t.agentId));
      if (r.exitCode !== 0) this.deps.log(`agent ${t.agentId}: restart after claude login failed: ${r.stderr.trim()}`);
      await this.report(await this.observe(t.agentId), true);
    });
  }

  /** `agent.claude_logout`: `claude auth logout` as the agent; `claude auth status` decides the reply. */
  handleClaudeLogout(payload: Payload): Promise<void> {
    const t = loginTarget(payload);
    if (t === null) return Promise.resolve();
    return this.enqueue(t.agentId, async () => {
      const reply = await this.claude.logout(t.agentId);
      await this.transport.push("agent.claude_login", { ref: t.ref, agent_id: t.agentId, ...reply });
    });
  }
}

export const RESTART_WAIT_MS = 90_000;

/** Core gives check_auth 10 s (`Platform.AgentHost` @auth_timeout_ms). */
export const CHECK_AUTH_WAIT_MS = 8_000;

/** Errors that mean "signed out": Claude Code saying it is signed in since then settles them. */
const SIGNED_OUT_ERRORS: ReadonlySet<string> = new Set(["Login expired · Please run /login", "Not logged in · Please run /login"]);

/** What the watch reads and how it tells time; a test seam. */
export interface WatchDeps {
  agents(): string[];
  observe(deps: AgentsDeps, agentId: string, launch?: (invocation: string) => void): Promise<Observation>;
  now(): number;
  sleep(ms: number): Promise<void>;
}

/** `{agent_id, ref}` of a Claude login command, or null when either is not there. */
function loginTarget(payload: Payload): { agentId: string; ref: string } | null {
  const { agent_id: agentId, ref } = payload;
  if (!isAgentId(agentId) || typeof ref !== "string" || ref === "") return null;
  return { agentId, ref };
}

export interface RestartDeps {
  snapshot(user: ProbeUser): Promise<ToolSnapshot>;
  /** Test seam: {@link startAgent} needs root. */
  startAgent(deps: AgentsDeps, cmd: StartCommand): Promise<void>;
  sleep(ms: number): Promise<void>;
  waitMs: number;
  pollMs: number;
}

export interface AuthDeps {
  readEnv(agentId: string): Record<string, string> | null;
  fetch: Fetch;
  /** The sandboxed harness's status file (agents.ts readPiStatus). */
  readPiStatus?(agentId: string): PiStatus | null;
  /** Test seam: the agent's raw pane text, or null. Default: {@link capturePane} through the host's runner. */
  readPane?(agentId: string): Promise<string | null>;
}

/**
 * A Claude Code agent on its own subscription login: not Codex, not the
 * sandboxed harness, and no ANTHROPIC_API_KEY / ANTHROPIC_AUTH_TOKEN in its
 * env (runner.ts runs Claude Code when no other harness is named). Pure.
 */
export function subscriptionClaude(env: Record<string, string> | null): boolean {
  if (env === null) return false;
  const harness = env.BURROW_AGENT_HARNESS;
  if (harness === "codex" || harness === SANDBOXED_HARNESS) return false;
  return authHeaders(env) === null;
}

/** The last {@link PANE_AUTH_LINES} lines of the agent's pane, raw, or null. Never leaves the host. */
export async function capturePane(runner: Runner, agentId: string): Promise<string | null> {
  const r = await runner.run(captureArgv(agentId, PANE_AUTH_LINES));
  return r.exitCode === 0 ? r.stdout : null;
}

export const liveAuthDeps: AuthDeps = {
  readEnv: readAgentEnv,
  fetch: (url, init) => fetch(url, init),
};

/**
 * A rejected key or sign-in overrides a live observation: the unit is up and
 * the pane reads ready, but no turn can run. A stopped or crashed agent reads
 * as itself, and so does one burrow-cli already reports as needs_login.
 */
export function withAuth(o: Observation, rejected: boolean, detail: "auth_error" | "not_logged_in" = "auth_error"): Observation {
  if (!rejected || (o.state !== "running" && o.state !== "starting")) return o;
  return { ...o, state: "needs_login", detail, login: { step: detail } };
}

export type { AuthResult };

export interface PaneDeps {
  statusSaysLogin(agentId: string): boolean;
}

function key(o: Observation): string {
  return JSON.stringify([o.state, o.detail, o.login ?? null, o.files_applied ?? null, o.files_drifted ?? null]);
}
