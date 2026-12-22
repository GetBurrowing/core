// Runs inside the agent host's container for scripts/agent-sign-in-e2e.sh (task
// 01a29d2c): the fake Anthropic, and the cases. One line per check, with the
// time it took. No pane text, token or sign-in link is ever printed.
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, readlinkSync, rmSync, statSync, writeFileSync } from "node:fs";
import { lookup } from "node:dns/promises";

const HOST = "/opt/burrow/agent-host/src";
const { captureArgv } = await import(`${HOST}/pane.ts`);
const auth = await import(`${HOST}/auth.ts`);
const { userName, homeDir, runDir } = await import(`${HOST}/ids.ts`);
const cases = (process.env.CASES ?? "1 2 3 4 5 6 7").split(" ").map(Number);
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// ── Output ───────────────────────────────────────────────────────────────
let checks = 0;
let failed = 0;
let since = Date.now();
const secs = (ms: number) => `${(ms / 1000).toFixed(1)} s`;
const load = () => readFileSync("/proc/loadavg", "utf8").split(" ").slice(0, 3).join(" ");
const say = (line: string) => console.log(`${new Date().toISOString().slice(11, 19)} ${line}`);
function check(what: string, ok: boolean, seen = ""): boolean {
  checks++;
  if (!ok) failed++;
  say(`${ok ? "ok  " : "FAIL"} ${what}${seen === "" ? "" : ` [${seen}]`} (${secs(Date.now() - since)})`);
  since = Date.now();
  return ok;
}
const measured = (what: string, value: string) => say(`time ${what}: ${value} [load ${load()}]`);
const title = (line: string) => (say(""), say(line), (since = Date.now()));
function stop(why: string): never {
  say(`FAIL ${why}`);
  say("1 FAILED");
  process.exit(1);
}

// ── A place with no way out ──────────────────────────────────────────────
const ANTHROPIC = ["api.anthropic.com", "platform.claude.com", "console.anthropic.com", "claude.ai", "claude.com", "mcp-proxy.anthropic.com"];
for (const h of ANTHROPIC) if ((await lookup(h)).address !== "127.0.0.1") stop(`${h} is not local here; nothing was started`);
for (const url of ["https://1.1.1.1/", "https://deb.debian.org/"]) {
  const r = Bun.spawnSync(["curl", "-s", "-o", "/dev/null", "--max-time", "5", url]);
  if (r.exitCode === 0) stop("a request to a real outside address got an answer; nothing was started");
}
check("a request to a real outside address fails", true);

// ── The fake Anthropic ───────────────────────────────────────────────────
const RIG = "/run/sign-in-rig";
mkdirSync(RIG, { recursive: true });
Bun.spawnSync(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", `${RIG}/k.pem`, "-out", `${RIG}/c.pem`, "-days", "2", "-subj", "/CN=stub",
  "-addext", `subjectAltName=${ANTHROPIC.map((h) => `DNS:${h}`).join(",")}`, "-addext", "basicConstraints=critical,CA:TRUE"]);
const BUNDLE = "/etc/ssl/certs/ca-certificates.crt";
writeFileSync(BUNDLE, `${readFileSync(BUNDLE, "utf8")}\n${readFileSync(`${RIG}/c.pem`, "utf8")}`);

type Mode = "ok" | "expired" | "down";
let mode: Mode = "ok";
let hold = 0; // ms a refresh answer takes
let serial = 0;
let live = ""; // the one refresh token that still works
const spent = new Set<string>();
const access = new Map<string, number>(); // access token -> valid until
let refusedAt = 0; // when the stub last refused a refresh
const refreshes: { at: number; who: string; reused: boolean; ok: boolean }[] = [];
const fromStatus: string[] = []; // every request `claude auth status` sent
let signingIn = false; // the status call right after a sign-in keeps its network, on purpose
let turns = 0;

const EXPIRES_EARLY = 300; // Claude Code refreshes this many seconds before the expiry it was told
function mint(seconds: number): { a: string; r: string } {
  serial++;
  live = `sk-ant-ort01-E2E-${serial}`;
  const a = `sk-ant-oat01-E2E-${serial}`;
  access.set(a, Date.now() + seconds * 1000);
  return { a, r: live };
}

/** The process at the other end: `status`, `session`, or its user. Root here may read every process (CAP_SYS_PTRACE). */
function sender(port: number): string {
  const hex = port.toString(16).toUpperCase().padStart(4, "0");
  let inode = "";
  for (const f of ["/proc/net/tcp", "/proc/net/tcp6"]) {
    for (const l of readFileSync(f, "utf8").split("\n").slice(1)) {
      const c = l.trim().split(/\s+/);
      if (c.length > 9 && c[1]!.endsWith(`:${hex}`) && c[2]!.endsWith(":01BB")) inode = c[9]!;
    }
  }
  if (inode === "" || inode === "0") return "gone";
  for (const p of readdirSync("/proc")) {
    if (!/^\d+$/.test(p)) continue;
    try {
      for (const fd of readdirSync(`/proc/${p}/fd`)) {
        let to = "";
        try {
          to = readlinkSync(`/proc/${p}/fd/${fd}`);
        } catch {}
        if (to !== `socket:[${inode}]`) continue;
        return /\bauth\0status\b/.test(readFileSync(`/proc/${p}/cmdline`, "utf8")) ? "status" : "session";
      }
    } catch {}
  }
  return "unknown";
}

type Block = { type?: string; text?: string; content?: unknown };
type Msg = { role?: string; content?: string | Block[] };
const textOf = (c: unknown): string => (typeof c === "string" ? c : Array.isArray(c) ? c.map((b: Block) => b?.text ?? textOf(b?.content)).join("\n") : "");
const TAG = /<channel\b([^>]*\bsource="[^"]*"[^>]*)>([\s\S]*?)<\/channel>/g;
const MARK = `${" ".repeat(40)}Not logged in · run /login`;
const QUOTED = `The pane said:\n\nLogin expired · Please run /login\n\n${MARK}`;

/** What the model does: answer a channel message with Burrow's reply tool (loading it first when it is deferred), then end the turn. */
function decide(body: { messages?: Msg[]; tools?: { name?: string }[] }): { text?: string; tool?: { name: string; input: object }; wait: number } {
  const messages = body.messages ?? [];
  // Everything since the model last spoke: Claude Code may add a note of its own after the message.
  const fresh = messages.slice(messages.findLastIndex((m) => m.role === "assistant") + 1);
  const results = fresh.some((m) => Array.isArray(m.content) && m.content.some((b) => b?.type === "tool_result"));
  const tagText = (results ? messages : fresh).filter((m) => m.role === "user").map((m) => textOf(m.content)).findLast((t) => t.match(TAG) !== null);
  const tag = [...(tagText ?? "").matchAll(TAG)].at(-1);
  if (tag === undefined) return { text: "ok", wait: 0 };
  // The last one: after a restart core quotes the earlier messages first.
  const order = [...tag[2]!.matchAll(/E2E-(\w+)-(\d+)-(\w+)/g)].at(-1);
  const kind = order?.[1] ?? "PLAIN";
  const reply = body.tools?.find((t) => /(burrow|suite)_reply$/.test(t.name ?? ""))?.name;
  const answered = messages.some((m) => m.role === "assistant" && JSON.stringify(m.content).includes(`pong ${order?.[3]}`));
  if (answered) return { text: kind === "QUOTE" ? QUOTED : "Done.", wait: 0 };
  if (reply === undefined) {
    if (!body.tools?.some((t) => t.name === "ToolSearch")) return { text: "ok", wait: 0 };
    const name = /\b(mcp__[A-Za-z0-9_-]+__(?:burrow|suite)_reply)\b/.exec(JSON.stringify(body))?.[1];
    return { tool: { name: "ToolSearch", input: { query: name ? `select:${name}` : "burrow_reply", max_results: 5 } }, wait: 0 };
  }
  const space = /\bspace_id="([^"]*)"/.exec(tag[1]!)?.[1] ?? "";
  return { tool: { name: reply, input: { space_id: space, content: `pong ${order?.[3]}` } }, wait: kind === "LONG" ? Number(order![2]) * 1000 : 0 };
}

function stream(d: ReturnType<typeof decide>): Response {
  const ev = (t: string, x: object = {}) => `event: ${t}\ndata: ${JSON.stringify({ type: t, ...x })}\n\n`;
  const block = d.tool ? { type: "tool_use", id: `toolu_${crypto.randomUUID().replaceAll("-", "")}`, name: d.tool.name, input: {} } : { type: "text", text: "" };
  const delta = d.tool ? { type: "input_json_delta", partial_json: JSON.stringify(d.tool.input) } : { type: "text_delta", text: d.text };
  return new Response(
    new ReadableStream({
      async start(c) {
        const out = (s: string) => c.enqueue(new TextEncoder().encode(s));
        out(ev("message_start", { message: { id: `msg_${crypto.randomUUID()}`, type: "message", role: "assistant", model: "claude-opus-5-6", content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 5, output_tokens: 1 } } }));
        for (const end = Date.now() + d.wait; Date.now() < end; await sleep(5_000)) out(ev("ping"));
        out(ev("content_block_start", { index: 0, content_block: block }));
        out(ev("content_block_delta", { index: 0, delta }));
        out(ev("content_block_stop", { index: 0 }));
        out(ev("message_delta", { delta: { stop_reason: d.tool ? "tool_use" : "end_turn", stop_sequence: null }, usage: { output_tokens: 9 } }));
        out(ev("message_stop"));
        c.close();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}
const refuse = (status: number, type: string, message: string) => Response.json({ type: "error", error: { type, message } }, { status });

Bun.serve({
  port: 443,
  hostname: "127.0.0.1",
  idleTimeout: 255,
  tls: { key: readFileSync(`${RIG}/k.pem`), cert: readFileSync(`${RIG}/c.pem`) },
  async fetch(req, server) {
    const u = new URL(req.url);
    const who = u.pathname === "/v1/messages" ? "session" : sender(server.requestIP(req)!.port);
    if (who === "status" && !signingIn) fromStatus.push(u.pathname);
    const raw = await req.text();
    if (u.pathname.endsWith("/oauth/token")) {
      let form: { grant_type?: string; refresh_token?: string } = {};
      try {
        form = JSON.parse(raw);
      } catch {
        form = Object.fromEntries(new URLSearchParams(raw));
      }
      const token = form.refresh_token ?? "";
      if (form.grant_type === "authorization_code") {
        const { a, r } = mint(28_800);
        return Response.json({ access_token: a, refresh_token: r, expires_in: 28_800, scope: "user:inference user:profile user:sessions:claude_code", token_type: "Bearer", account: { uuid: "00000000-0000-4000-8000-000000000000", email_address: "fake@example.invalid" }, organization: { uuid: "00000000-0000-4000-8000-000000000001", name: "Fake" } });
      }
      if (mode === "down") return new Response("", { status: 503 });
      const reused = spent.has(token);
      const ok = mode === "ok" && token === live && !reused;
      spent.add(token); // used up on arrival: whoever gives up waiting has lost it
      if (reused) (live = ""), access.clear(); // a strict provider ends the whole login
      refreshes.push({ at: Date.now(), who, reused, ok });
      const next = ok ? mint(28_800) : null;
      await sleep(hold);
      if (next !== null) return Response.json({ access_token: next.a, refresh_token: next.r, expires_in: 28_800, scope: "user:inference user:profile user:sessions:claude_code", token_type: "Bearer" });
      refusedAt = Date.now();
      return Response.json({ error: "invalid_grant", error_description: "Refresh token not found or invalid" }, { status: 400 });
    }
    if (u.pathname.startsWith("/api/eval/")) return Response.json({ features: { tengu_harbor: { defaultValue: true }, tengu_harbor_permissions: { defaultValue: true } } });
    if (mode === "down") return new Response("", { status: 503 });
    const valid = (access.get((req.headers.get("authorization") ?? "").replace("Bearer ", "")) ?? 0) > Date.now();
    if (u.pathname === "/v1/messages") {
      if (mode !== "ok" || !valid) return refuse(401, "authentication_error", "OAuth token has expired.");
      turns++;
      const body = JSON.parse(raw);
      const d = decide(body);
      if (body.stream === true) return stream(d);
      return Response.json({ id: "msg_1", type: "message", role: "assistant", model: "claude-opus-5-6", content: [{ type: "text", text: d.text ?? "ok" }], stop_reason: "end_turn", usage: { input_tokens: 5, output_tokens: 1 } });
    }
    if (u.pathname === "/api/oauth/profile" && valid) {
      return Response.json({ account: { uuid: "00000000-0000-4000-8000-000000000000", email: "fake@example.invalid", has_claude_max: true, has_claude_pro: false, display_name: "Fake" }, organization: { uuid: "00000000-0000-4000-8000-000000000001", organization_type: "claude_max", rate_limit_tier: "default_claude_max_20x", has_extra_usage_enabled: false, billing_type: "stripe_subscription" } });
    }
    return Response.json({});
  },
});
let creditsCalls = 0;
Bun.serve({
  port: 4997,
  hostname: "127.0.0.1",
  fetch(req) {
    if (new URL(req.url).pathname.endsWith("/messages")) creditsCalls++;
    // Not "invalid x-api-key": Claude Code words that one "Invalid API key", which burrow-cli reports by itself.
    return refuse(401, "authentication_error", "The provider refused this request.");
  },
});

// ── Core, the host, the agent ────────────────────────────────────────────
async function core(...command: unknown[]): Promise<any> {
  const r = await fetch("http://core-platform:4998/", { method: "POST", body: JSON.stringify(command), signal: AbortSignal.timeout(60_000) });
  if (r.status !== 200) throw new Error(`core could not ${command[0]}: ${await r.text()}`);
  return r.json();
}
async function until(what: string, seconds: number, fn: () => Promise<boolean> | boolean): Promise<boolean> {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(300)) if (await (async () => fn())().catch(() => false)) return true;
  if (what !== "") say(`     gave up after ${seconds} s waiting for ${what}`);
  return false;
}
type Entry = { state: string; detail: string | null; at: number };
const history = async (id: string): Promise<Entry[]> => (await core("history", id)).list;
const now = async (id: string): Promise<Entry> => (await history(id)).at(-1) ?? { state: "none", detail: null, at: 0 };
const show = (e: Entry | undefined) => (e === undefined ? "nothing new" : `${e.state}${e.detail === null ? "" : ` ${e.detail}`}`);
/** The first entry of that state recorded after `from`, waited for. */
async function becomes(id: string, state: string, from: number, seconds: number): Promise<Entry | undefined> {
  let hit: Entry | undefined;
  await until("", seconds, async () => (hit = (await history(id)).find((e) => e.at >= from && e.state === state)) !== undefined);
  return hit;
}
/** Every state since `from`, the one that was current then included. */
async function during(id: string, from: number): Promise<Entry[]> {
  const all = await history(id);
  const start = all.findLastIndex((e) => e.at <= from);
  return all.slice(Math.max(0, start));
}
async function stays(id: string, state: string, seconds: number): Promise<{ ok: boolean; seen: string }> {
  const from = Date.now();
  await sleep(seconds * 1000);
  const seen = await during(id, from);
  return { ok: seen.every((e) => e.state === state), seen: seen.map(show).join(", ") };
}
/** Never a blocking call: the fake Anthropic is this same process, and would stop answering. */
const sh = async (...argv: string[]): Promise<string> => new Response(Bun.spawn(argv, { stdout: "pipe", stderr: "ignore", stdin: "ignore" }).stdout).text();
const asAgent = (id: string, ...argv: string[]) => sh("runuser", "-u", userName(id), "--", "env", `TMUX_TMPDIR=${runDir(id)}`, ...argv);
const pane = (id: string): Promise<string> => sh(...captureArgv(id, 60));
const hostLog = async (id: string, from: number): Promise<string[]> => (await sh("journalctl", "-u", "burrow-agent-host", "--no-pager", "-o", "cat", "--since", `@${Math.floor(from / 1000)}`)).split("\n").filter((l) => l.includes(id));
const asks = async (id: string, from: number, why: string) => (await hostLog(id, from)).filter((l) => l.includes("sign-in check:") && l.includes(why));
const restartDaemon = () => sh("systemctl", "restart", "burrow-agent-host");

const creds = (id: string) => `${homeDir(id)}/.claude/.credentials.json`;
/** A made-up login that Claude Code starts to refresh in `dueIn` seconds. */
async function login(id: string, dueIn = 28_800 - EXPIRES_EARLY, works = true): Promise<void> {
  const { a, r } = mint(dueIn + EXPIRES_EARLY);
  if (!works) live = "";
  const owner = statSync(homeDir(id));
  mkdirSync(`${homeDir(id)}/.claude`, { recursive: true });
  writeFileSync(creds(id), JSON.stringify({ claudeAiOauth: { accessToken: a, refreshToken: r, expiresAt: Date.now() + (dueIn + EXPIRES_EARLY) * 1000, scopes: ["user:inference", "user:profile", "user:sessions:claude_code"], subscriptionType: "max", rateLimitTier: "default_claude_max_20x" } }), { mode: 0o600 });
  await sh("chown", "-R", `${owner.uid}:${owner.gid}`, `${homeDir(id)}/.claude`);
}
async function editConfig(id: string, change: (j: any) => void): Promise<void> {
  const f = `${homeDir(id)}/.claude.json`;
  const j = existsSync(f) ? JSON.parse(readFileSync(f, "utf8")) : {};
  change(j);
  const owner = statSync(homeDir(id));
  writeFileSync(f, JSON.stringify(j), { mode: 0o600 });
  await sh("chown", `${owner.uid}:${owner.gid}`, f);
}
/**
 * The agent's user, as the host would make it, with the channel plugin where
 * burrow-cli installs it: it clones that at the first launch, and there is no
 * way out here.
 */
async function prepare(id: string): Promise<void> {
  const data = `${homeDir(id)}/.local/share/burrow`;
  await sh("useradd", "--create-home", "--gid", "burrow-agents", "--shell", "/bin/bash", userName(id));
  mkdirSync(data, { recursive: true });
  await sh("cp", "-a", "/opt/burrow/channel-plugin", `${data}/burrow-channel-claude-code`);
  await sh("chown", "-R", `${userName(id)}:burrow-agents`, homeDir(id));
}
/**
 * This launch is over: burrow-cli answered Claude Code's dialogs and saw its
 * input box. `running` alone can be the session before, whose status file is
 * still there, and a message that arrives during a launch is not answered.
 */
async function launched(id: string, from: number, seconds = 90): Promise<boolean> {
  const f = `${homeDir(id)}/.local/state/burrow/sessions/suite-agent.launch.json`;
  const ok = await until("the launch to finish", seconds, () => {
    const l = JSON.parse(readFileSync(f, "utf8"));
    return l.outcome === "ready" && Date.parse(l.started_at) > from && Date.parse(l.finished_at) > from;
  });
  await sleep(3_000);
  return ok;
}
let nonce = 0;
const words = (kind = "PLAIN", seconds = 0) => `E2E-${kind}-${seconds}-n${++nonce}`;
const dm = (person: string, id: string, text: string): Promise<{ space: string; id: string }> => core("dm", person, id, text);
const pong = (text: string) => `pong ${text.split("-").at(-1)}`;
async function answered(space: string, id: string, text: string, seconds: number): Promise<boolean> {
  return until("", seconds, async () => (await core("space", space, id)).replies.some((r: string) => r.includes(pong(text))));
}
async function chat(what: string, person: string, id: string, kind = "PLAIN", seconds = 90): Promise<boolean> {
  const text = words(kind);
  const m = await dm(person, id, text);
  return check(what, await answered(m.space, id, text, seconds));
}

// ── Setup ────────────────────────────────────────────────────────────────
title(`Setup. Claude Code ${(await sh("claude", "--version")).trim().split(" ")[0]}, burrow-cli ${(await sh("burrow", "--version")).trim().split(/\s/).at(-1)}, load ${load()}`);
if (!(await until("core", 600, async () => (await core("ready")).host === true))) stop("core and the agent host did not connect");
const pat: string = (await core("person", "Pat", "admin")).id;
const robin: string = (await core("person", "Robin", "member")).id;
await core("watchdog", 3600);
const ada = (await core("agent", pat, "Ada", "subscription")) as { id: string; name: string };
const A = ada.id;
await prepare(A);
await core("start", A);
const first = await becomes(A, "needs_login", 0, 120);
check("a new agent with no login asks for one, and it is not reported as a failed sign-in", first !== undefined && first.detail !== "auth_error", show(first));
await editConfig(A, (j) => {
  j.hasCompletedOnboarding = true;
  j.oauthAccount = { accountUuid: "00000000-0000-4000-8000-000000000000", emailAddress: "fake@example.invalid", organizationUuid: "00000000-0000-4000-8000-000000000001" };
});

/** A working, running agent with a fresh login, whatever the case before it left. */
async function working(): Promise<void> {
  mode = "ok";
  hold = 0;
  await login(A);
  const from = Date.now();
  await core("restart", A);
  if (!(await launched(A, from)) || !(await becomes(A, "running", from, 60))) stop(`the agent did not come up (${show(await now(A))})`);
  await chat("a fresh login: the agent runs and answers", pat, A);
}
/** Make its turn fail the way an expired login does. Returns when the refresh was refused. */
async function expire(person = pat): Promise<{ failedAt: number; space: string; id: string }> {
  mode = "expired";
  refusedAt = 0;
  const m = await dm(person, A, words());
  if (!(await until("the refresh to be refused", 60, () => refusedAt > 0))) check("the turn failed at the login", false);
  return { failedAt: refusedAt || Date.now(), ...m };
}

title("Control. The stub sees and names a request from `claude auth status`");
{
  // The command as it would be without the block, in a home of its own.
  const home = `${RIG}/control`;
  mkdirSync(`${home}/.claude`, { recursive: true });
  const { a, r } = mint(-60);
  writeFileSync(`${home}/.claude.json`, "{}");
  writeFileSync(`${home}/.claude/.credentials.json`, JSON.stringify({ claudeAiOauth: { accessToken: a, refreshToken: r, expiresAt: Date.now() - 60_000, scopes: ["user:inference", "user:profile"], subscriptionType: "max" } }));
  await sh("env", "-i", `HOME=${home}`, "PATH=/usr/local/bin:/usr/bin:/bin", `NODE_EXTRA_CA_CERTS=${BUNDLE}`, "claude", "auth", "status", "--json");
  check("without the block it sends a refresh, and is named", refreshes.some((x) => x.who === "status"), `${fromStatus.length} requests`);
  fromStatus.length = 0;
  refreshes.length = 0;
}

// ── The cases ────────────────────────────────────────────────────────────
if (cases.includes(1)) {
  title("Case 1. The login expires in a session; the daemon restarts; the agent restarts");
  await core("watchdog", 3600);
  await working();
  const { failedAt } = await expire();
  const hit = await becomes(A, "needs_login", failedAt - 1000, 40);
  check("after the failed turn: needs_login auth_error within 20 s", hit?.detail === "auth_error" && hit.at - failedAt < 20_000, hit ? show(hit) : show(await now(A)));
  if (hit) measured("failed turn to needs_login", secs(hit.at - failedAt));
  await sleep(5_000);
  const restartedAt = Date.now();
  await restartDaemon();
  await sleep(3_000);
  const again = await becomes(A, "needs_login", restartedAt, 75);
  const nowIs = await now(A);
  check("after a restart of the daemon alone: needs_login auth_error within 60 s", again?.detail === "auth_error" && again.at - restartedAt < 60_000, again ? show(again) : show(nowIs));
  if (again) {
    measured("daemon restart to needs_login", secs(again.at - restartedAt));
    const s = await stays(A, "needs_login", 300);
    check("it is still needs_login 5 minutes later", s.ok, s.seen);
  }
  await login(A, -600, false); // expired, and not found out yet
  const from = Date.now();
  await core("restart", A);
  const up = await becomes(A, "running", from, 90);
  const start = await becomes(A, "needs_login", from, 90);
  const base = up !== undefined && start !== undefined && up.at < start.at ? up.at : from;
  check("after a restart of the agent with an expired login: needs_login within 60 s", start !== undefined && start.at - from < 60_000, show(start ?? (await now(A))));
  if (start) {
    measured(base === from ? "agent restart to needs_login (it never read running)" : "ready to needs_login after a start", secs(start.at - base));
    const s = await stays(A, "needs_login", 300);
    check("it is still needs_login 5 minutes later", s.ok, s.seen);
  }
}

if (cases.includes(2)) {
  title("Case 2. What people are told");
  await core("watchdog", 45);
  await working();
  const one = await expire();
  const hit = await becomes(A, "needs_login", one.failedAt - 1000, 40);
  check("needs_login within 20 s of the first failed turn", hit !== undefined && hit.at - one.failedAt < 20_000, hit ? secs(hit.at - one.failedAt) : show(await now(A)));
  await until("", 20, async () => (await now(A)).state === "needs_login");
  const two = await dm(pat, A, words());
  const three = await dm(robin, A, words());
  await sleep(100_000); // two of core's windows
  const line = `${ada.name} couldn't reply to this message.\n${ada.name}'s Claude login has expired.`;
  for (const [who, m] of [["the first message", one], ["a second one from the same person", two], ["one from another person", three]] as const) {
    const got = (await core("space", m.space, A)).notices.filter((n: { of: string }) => n.of === m.id);
    check(`${who} gets exactly one line, with today's text`, got.length === 1 && got[0].text === line, `${got.length} lines`);
  }
  const shown = [...(await core("space", two.space, A)).shown, ...(await core("space", three.space, A)).shown];
  check("no message is left at thinking or busy", shown.length === 0, shown.join(", "));

  // Renewed, and expired again: core still remembers the line from above.
  await working();
  const again = await expire();
  check("PRECONDITION it fails again less than 5 minutes after the first line", (await becomes(A, "needs_login", again.failedAt - 1000, 40)) !== undefined && Date.now() - one.failedAt < 280_000, secs(Date.now() - one.failedAt));
  await sleep(100_000);
  const told = (await core("space", again.space, A)).notices.filter((n: { of: string }) => n.of === again.id);
  check("the message that met the second failure gets exactly one line too", told.length === 1 && told[0].text === line, `${told.length} lines`);

  // A new daemon has forgotten the verdict and reads running until it has asked.
  const restarted = Date.now();
  await restartDaemon();
  const gap = await becomes(A, "running", restarted, 40);
  const early = await dm(pat, A, words());
  const sent = Date.now();
  await sleep(100_000);
  const then = await during(A, sent);
  check("PRECONDITION a message sent right after a restart of the daemon finds it running, then needs_login", gap !== undefined && then[0]?.state === "running" && then.at(-1)?.state === "needs_login", then.map(show).join(", "));
  const toldEarly = (await core("space", early.space, A)).notices.filter((n: { of: string }) => n.of === early.id);
  check("and gets exactly one line", toldEarly.length === 1 && toldEarly[0].text === line, `${toldEarly.length} lines`);
  await core("watchdog", 3600);
}

if (cases.includes(3)) {
  title("Case 3. A new login");
  await working();
  const { failedAt } = await expire();
  check("the agent needs a sign-in", (await becomes(A, "needs_login", failedAt - 1000, 40)) !== undefined, show(await now(A)));
  check("the admins have a sign-in notice", (await core("admin_notices", A)).admins > 0);
  mode = "ok";
  await login(A);
  const from = Date.now();
  const back = await becomes(A, "running", from, 75);
  check("a new login without a restart: running by itself within 60 s", back !== undefined && back.at - from < 60_000, show(back ?? (await now(A))));
  if (back) measured("new login to running, no restart", secs(back.at - from));
  await until("", 10, async () => (await core("admin_notices", A)).admins === 0);
  check("the admins' notice is gone", (await core("admin_notices", A)).admins === 0);

  const two = await expire();
  check("it fails again", (await becomes(A, "needs_login", two.failedAt - 1000, 40)) !== undefined, show(await now(A)));
  mode = "ok";
  const at = Date.now();
  signingIn = true;
  const signedIn = await core("sign_in", A, pat);
  signingIn = false;
  check("PRECONDITION a sign-in through Burrow works (any code; the stub takes it), and restarts the agent", signedIn.ok, signedIn.ok ? signedIn.plan : signedIn.reason);
  const up = await becomes(A, "running", at, 90);
  check("after it: running", up !== undefined && (await launched(A, at)), show(up ?? (await now(A))));
  const old = auth.paneAuthFailure((await pane(A))) !== null;
  check("PRECONDITION the old error is drawn again as the last turn", old);
  const s = await stays(A, "running", 180);
  check("it stays running for 3 minutes", s.ok, s.seen);
  check("PRECONDITION the old error was there all that time", auth.paneAuthFailure((await pane(A))) !== null);
  await chat("and answers a message", pat, A);
  check("the admins' notice is gone", (await core("admin_notices", A)).admins === 0);
}

if (cases.includes(4)) {
  title("Case 4. A working agent that quotes the words");
  await working();
  await sleep(125_000); // past the start checks, so every later ask is the screen's
  const from = Date.now();
  await chat("the agent answers and quotes the words", pat, A, "QUOTE");
  await sleep(3_000);
  const evidence = auth.paneSignInEvidence ? auth.paneSignInEvidence((await pane(A))) !== null : (await pane(A)).includes("Login expired · Please run /login");
  check("PRECONDITION its screen now reads like a failed sign-in", evidence);
  await asAgent(A, "tmux", "send-keys", "-t", "=suite-agent:", "-l", "Login expired · Please run /login Not logged in · run /login");
  await sleep(1_000);
  check("PRECONDITION the words are unsent in the input box", /^❯.*Login expired/m.test((await pane(A))));
  const s = await stays(A, "running", 300);
  check("it reads running for 5 minutes", s.ok, s.seen);
  const screen = await asks(A, from, "its screen");
  check("asked because of the screen at most 3 times, and signed in every time", screen.length <= 3 && screen.every((l) => l.includes("signed in")), `${screen.length} asks`);
  await asAgent(A, "tmux", "send-keys", "-t", "=suite-agent:", "C-u");
  await sleep(1_000);
  check("PRECONDITION the input box is empty again", !/^❯.*Login expired/m.test((await pane(A))));
  await chat("a normal message is answered", pat, A);
  check("it read running the whole time", (await during(A, from)).every((e) => e.state === "running"));
}

if (cases.includes(5)) {
  title("Case 5. Nothing it should not touch");
  await core("watchdog", 3600);
  await working();
  const from = Date.now();
  const text = words("LONG", 180);
  const long = await dm(pat, A, text);
  await sleep(3_000);
  await restartDaemon(); // so both start checks run while the turn does
  const done = await answered(long.space, A, text, 260);
  const took = Date.now() - from;
  check("a 3 minute turn finishes and its reply arrives", done && took > 175_000, secs(took));
  check("both start checks ran while it was running", (await asks(A, from, "after a start")).length === 2, `${(await asks(A, from, "after a start")).length} asks`);
  check("it read running", (await during(A, from + 10_000)).every((e) => e.state === "running"), show(await now(A)));

  mode = "down";
  const downAt = Date.now();
  await dm(pat, A, words());
  const s = await stays(A, "running", 120);
  check("with the API down (503) it stays running for 2 minutes", s.ok, s.seen);
  mode = "ok";
  await sleep(5_000);

  // `claude` in the agent's own ~/.local/bin comes first in the check's PATH.
  const bin = `${homeDir(A)}/.local/bin`;
  mkdirSync(bin, { recursive: true });
  const fake = `${bin}/claude`;
  writeFileSync(fake, `#!/bin/sh\nif [ "$1 $2" = "auth status" ]; then trap '' TERM; while :; do sleep 1; done; fi\nexec /usr/local/bin/claude "$@"\n`);
  chmodSync(fake, 0o755);
  const hanging = async () => (await sh("pgrep", "-u", userName(A), "-f", `${fake} auth status`)).trim() !== "";
  await restartDaemon();
  check("PRECONDITION a check hangs", await until("a hanging check", 60, hanging));
  const stopAt = Date.now();
  await core("stop", A);
  const stopped = await becomes(A, "stopped", stopAt, 30);
  const still = await hanging();
  check("a stop takes effect while the check hangs", stopped !== undefined && still, stopped ? secs(stopped.at - stopAt) : show(await now(A)));
  const startAt = Date.now();
  await core("start", A);
  check("so does a start", (await launched(A, startAt)) && (await now(A)).state === "running", show(await now(A)));
  await sleep(50_000); // one more hanging start check
  check("the hanging checks changed nothing", !(await during(A, downAt)).some((e) => e.state === "needs_login"));
  check("they were logged as no answer", (await asks(A, startAt, "no answer")).length === 1, `${(await asks(A, startAt, "no answer")).length} lines`);
  rmSync(fake);

  const bea = (await core("agent", pat, "Bea", "credits")) as { id: string; credits: boolean };
  await prepare(bea.id);
  const cAt = Date.now();
  await core("start_credits", bea.id, "http://127.0.0.1:4997");
  check("a credits agent (ANTHROPIC_API_KEY and ANTHROPIC_BASE_URL) runs", bea.credits && (await launched(bea.id, cAt)) && (await becomes(bea.id, "running", cAt, 60)) !== undefined, show(await now(bea.id)));
  await dm(pat, bea.id, words());
  // With an API key Claude Code tries 10 times first, about 3 minutes.
  const failedTurn = await until("the 401 on its screen", 300, async () => /Please run \/login · API Error: 401/.test(await pane(bea.id)));
  check("PRECONDITION its turn failed: its screen says to run /login, with the 401", failedTurn && creditsCalls > 0, `${creditsCalls} calls`);
  const c = await stays(bea.id, "running", 180);
  check("it stays running for 3 minutes", c.ok, c.seen);
  check("no sign-in check for it in the host's log", (await hostLog(bea.id, cAt)).filter((l) => l.includes("sign-in check")).length === 0);
  await core("stop", bea.id);
}

if (cases.includes(6)) {
  title("Case 6. Token refreshes that take 14 s, with a check running into each");
  await working();
  for (let i = 1; i <= 4; i++) {
    // The first start check comes about 30 to 36 s after the daemon is back. The
    // migration version is the state in which an unblocked check always refreshes.
    const lower = () => editConfig(A, (j) => (j.migrationVersion = (j.migrationVersion ?? 1) - 1));
    hold = 14_000;
    await login(A, 20);
    const from = Date.now();
    await restartDaemon();
    await sleep(25_000);
    await lower();
    const asked = await until("the start check", 40, async () => (await asks(A, from, "after a start")).length >= 1);
    const text = words();
    const m = await dm(pat, A, text);
    const ok = await answered(m.space, A, text, 90);
    const mine = refreshes.filter((r) => r.at >= from);
    const saved = JSON.parse(readFileSync(creds(A), "utf8")).claudeAiOauth.refreshToken;
    check(`expiry ${i}: the check ran, the session refreshed once in 14 s, answered, and is signed in`,
      asked && ok && mine.length === 1 && mine[0]!.ok && mine[0]!.who === "session" && saved === live && (await during(A, from + 5_000)).every((e) => e.state === "running"),
      `asked ${asked}, answered ${ok}, refreshes by ${mine.map((r) => r.who).join(",") || "nobody"}`);
    hold = 0;
  }
}

if (cases.includes(7)) {
  title("Case 7. An idle, working agent for 10 minutes");
  await working();
  const from = Date.now();
  await restartDaemon();
  const s = await stays(A, "running", 600);
  const n = (await hostLog(A, from)).filter((l) => l.includes("sign-in check:")).length;
  check("it stays running", s.ok || (await during(A, from + 10_000)).every((e) => e.state === "running"), s.seen);
  check("it was asked twice", n === 2, `${n} asks`);
}

title("The whole run");
check("no request came from `claude auth status`", fromStatus.length === 0, fromStatus.length === 0 ? `${refreshes.length} refreshes, ${turns} model calls` : [...new Set(fromStatus)].join(" "));
check("no refresh token was used twice", !refreshes.some((r) => r.reused));
check("every refresh came from the session", refreshes.every((r) => r.who === "session"), [...new Set(refreshes.map((r) => r.who))].join(", "));
say("");
console.log(failed === 0 ? `ALL PASSED (${checks} checks)` : `${failed} of ${checks} checks FAILED`);
process.exit(failed === 0 ? 0 : 1);
