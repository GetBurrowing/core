// Runs inside the agent host's container for scripts/agent-start-outage-e2e.sh
// (task 01a29e5b): the cases. One line per check, with the time it took. No
// pane text and no token is ever printed.
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { requests as modelRequests, serveModels } from "./models.ts";
import { hits, isUp, set, trapOn, type Hit } from "./wire.ts";

const { userName, homeDir, runDir, unitName, envFile } = await import("/opt/burrow/agent-host/src/ids.ts");
const cases = (process.env.CASES ?? "").split(" ").filter((c) => c !== "");
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

// ── Output ───────────────────────────────────────────────────────────────
let checks = 0;
let failed = 0;
const secs = (ms: number) => `${(ms / 1000).toFixed(1)} s`;
const load = () => readFileSync("/proc/loadavg", "utf8").split(" ").slice(0, 3).join(" ");
const say = (line: string) => console.log(`${new Date().toISOString().slice(11, 19)} ${line}`);
function check(what: string, ok: boolean, seen = ""): boolean {
  checks++;
  if (!ok) failed++;
  say(`${ok ? "ok  " : "FAIL"} ${what}${seen === "" ? "" : ` [${seen}]`}`);
  return ok;
}
const title = (line: string) => (say(""), say(`${line} [load ${load()}]`));
function stop(why: string): never {
  say(`FAIL ${why}`);
  say("1 FAILED");
  process.exit(1);
}
/** Never a blocking call: the models and the proxy are this same process. */
async function sh(...argv: string[]): Promise<string> {
  return await new Response(Bun.spawn(argv, { stdout: "pipe", stderr: "ignore", stdin: "ignore" }).stdout).text();
}
async function until(seconds: number, fn: () => Promise<boolean> | boolean, every = 250): Promise<boolean> {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(every)) if (await (async () => fn())().catch(() => false)) return true;
  return false;
}

// ── A place with no way out, the models, the way to core ─────────────────
for (const url of ["https://1.1.1.1/", "https://deb.debian.org/"]) {
  if (Bun.spawnSync(["curl", "-s", "-o", "/dev/null", "--max-time", "5", url]).exitCode === 0) stop("a request to a real outside address got an answer; nothing was started");
}
const RIG = "/run/start-rig";
mkdirSync(RIG, { recursive: true });
Bun.spawnSync(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", `${RIG}/k.pem`, "-out", `${RIG}/c.pem`, "-days", "2", "-subj", "/CN=stub", "-addext", "subjectAltName=DNS:api.anthropic.com", "-addext", "basicConstraints=critical,CA:TRUE"]);
const BUNDLE = "/etc/ssl/certs/ca-certificates.crt";
writeFileSync(BUNDLE, `${readFileSync(BUNDLE, "utf8")}\n${readFileSync(`${RIG}/c.pem`, "utf8")}`);
serveModels({ key: `${RIG}/k.pem`, cert: `${RIG}/c.pem` });
await set("up");

// ── Core ─────────────────────────────────────────────────────────────────
async function core(...command: unknown[]): Promise<any> {
  const r = await fetch("http://core-real:4998/", { method: "POST", body: JSON.stringify(command), signal: AbortSignal.timeout(90_000), keepalive: false });
  if (r.status !== 200) throw new Error(`core could not ${command[0]}: ${await r.text()}`);
  return r.json();
}
const coreReady = (seconds = 300) => until(seconds, async () => (await core("ready")).host === true, 500);
const coreAnswers = async () => (await fetch("http://core-real:4000/health", { signal: AbortSignal.timeout(2_000), keepalive: false }).catch(() => null))?.ok === true;
/** Core's own container, really stopped and started. */
async function container(what: "stop" | "start"): Promise<void> {
  writeFileSync(`/ctl/${what}`, "");
  await until(60, () => !existsSync(`/ctl/${what}`));
}
/** Stops core and starts it again; resolves when /mcp's server is there. Returns how long it was away. */
async function restartCore(pause = 0): Promise<number> {
  const from = Date.now();
  await container("stop");
  await sleep(pause);
  await container("start");
  if (!(await until(240, coreAnswers, 200))) stop("core did not come back");
  return Date.now() - from;
}

// ── The agents ───────────────────────────────────────────────────────────
type Kind = "claude" | "codex" | "pi" | "google";
interface Agent {
  name: string;
  kind: Kind;
  id: string;
  slug: string;
  unit: string;
  uid: number;
  /** Burrow tools with core up. */
  tools: number;
}
const LABEL: Record<Kind, string> = { claude: "Claude Code", codex: "Codex", pi: "pi", google: "pi (Google's wire)" };
const asAgent = (a: Agent, ...argv: string[]) => sh("runuser", "-u", userName(a.id), "--", "env", `TMUX_TMPDIR=${runDir(a.id)}`, ...argv);
const unit = async (a: Agent) => Object.fromEntries((await sh("systemctl", "show", a.unit, "--property=ActiveState,SubState,MainPID,NRestarts,InvocationID,Result")).trim().split("\n").map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1)])) as Record<string, string>;
const journal = async (a: Agent, from: number) => (await sh("journalctl", "-u", a.unit, "--no-pager", "-o", "cat", "--since", `@${Math.floor(from / 1000)}`)).split("\n");
const hostLog = async (from: number) => (await sh("journalctl", "-u", "burrow-agent-host", "--no-pager", "-o", "cat", "--since", `@${Math.floor(from / 1000)}`)).split("\n");

/** Every process of the unit, as `<pid>:<start time>` and command line. */
async function processes(a: Agent): Promise<{ key: string; cmd: string; comm: string }[]> {
  const group = (await sh("systemctl", "show", a.unit, "--property=ControlGroup", "--value")).trim();
  const out: { key: string; cmd: string; comm: string }[] = [];
  const walk = (dir: string): void => {
    let pids: string[] = [];
    try {
      pids = readFileSync(`${dir}/cgroup.procs`, "utf8").trim().split("\n");
    } catch {
      return;
    }
    for (const pid of pids.filter((p) => p !== "")) {
      try {
        const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
        const cmd = readFileSync(`/proc/${pid}/cmdline`, "utf8").replaceAll("\0", " ").trim();
        out.push({ key: `${pid}:${stat.slice(stat.lastIndexOf(")") + 2).split(" ")[19]}`, cmd, comm: stat.slice(stat.indexOf("(") + 1, stat.lastIndexOf(")")) });
      } catch {
        // gone meanwhile
      }
    }
    for (const d of readdirSync(dir, { withFileTypes: true })) if (d.isDirectory()) walk(`${dir}/${d.name}`);
  };
  if (group !== "") walk(`/sys/fs/cgroup${group}`);
  return out;
}
/** The engines' own process names; `claude mcp list` is Claude Code too, and no engine. */
const ENGINE: Record<Kind, string> = { claude: "claude", codex: "codex", pi: "pi", google: "pi" };
const engine = async (a: Agent) => (await processes(a)).filter((p) => p.comm === ENGINE[a.kind] && !/^claude mcp /.test(p.cmd)).map((p) => p.key).sort();

const mine = (a: Agent, from = 0) => hits.filter((h) => h.uid === a.uid && h.at >= from);
/** The engine asking for its tools: not burrow-cli's own questions, and not `claude mcp list`. */
const listings = (a: Agent, from = 0) => mine(a, from).filter((h) => h.method === "tools/list" && h.passed && !h.probe && !/\(sdk-/.test(h.agent));

/** Core's side of this wire is another task's; the agent's env file is where it ends up. Core writes that anew at each start it makes. */
async function googleWire(a: Agent): Promise<void> {
  const f = envFile(a.id);
  const env = readFileSync(f, "utf8");
  if (env.includes("OPENAI_COMPATIBLE_API=")) return;
  const changed = env.replace(/^OPENAI_COMPATIBLE_BASE_URL=.*$/m, "OPENAI_COMPATIBLE_BASE_URL='http://models:4912/v1beta'").replace(/^OPENAI_COMPATIBLE_MODEL=.*$/m, "OPENAI_COMPATIBLE_MODEL='gemini-4-carbon'");
  writeFileSync(f, `${changed.trimEnd()}\nOPENAI_COMPATIBLE_API='google-generative-ai'\n`);
  await sh("systemctl", "restart", a.unit);
}

/** The host makes the user; the plugin is put where burrow-cli would clone it, and there is no way out here. */
async function create(owner: string, name: string, kind: Kind): Promise<Agent> {
  const made = await core("agent", owner, name, kind === "google" ? "pi" : kind);
  const user = userName(made.id);
  if (kind === "claude" || kind === "codex") {
    await sh("useradd", "--create-home", "--gid", "burrow-agents", "--shell", "/bin/bash", user);
    const data = `${homeDir(made.id)}/.local/share/burrow`;
    mkdirSync(data, { recursive: true });
    await sh("cp", "-a", "/opt/burrow/channel-plugin", `${data}/burrow-channel-claude-code`);
    await sh("chown", "-R", `${user}:burrow-agents`, homeDir(made.id));
  }
  await core("start", made.id);
  if (!(await until(60, async () => (await sh("id", "-u", user)).trim() !== "" && existsSync(envFile(made.id))))) stop(`${name} was not prepared`);
  const a: Agent = { name, kind, id: made.id, slug: made.slug, unit: unitName(made.id), uid: Number((await sh("id", "-u", user)).trim()), tools: 0 };
  if (kind === "google") await googleWire(a);
  return a;
}

// ── Talking to them ──────────────────────────────────────────────────────
let person = "";
let count = 0;
interface Said {
  a: Agent;
  at: number;
  n: string;
  space: string;
}
async function tell(a: Agent, kind = "PLAIN", seconds = 0, from = person): Promise<Said> {
  const n = `n${++count}`;
  const at = Date.now();
  const m = await core("dm", from, a.id, `E2E-${kind}-${seconds}-${n}`);
  return { a, at, n, space: m.space };
}
interface Answer {
  /** How often it was answered. */
  times: number;
  /** Burrow tools the model counted. */
  tools: number;
  /** Whether the model's call of one arrived at core. */
  called: boolean;
  ms: number;
}
async function answer(s: Said, seconds: number): Promise<Answer> {
  let replies: string[] = [];
  let ms = 0;
  await until(seconds, async () => {
    replies = (await core("space", s.space, s.a.id)).replies.filter((r: string) => new RegExp(`pong ${s.n} `).test(r));
    if (replies.length > 0) ms = Date.now() - s.at;
    return replies.length > 0;
  }, 500);
  return { times: replies.length, tools: Number(/tools=(\d+)/.exec(replies[0] ?? "")?.[1] ?? -1), called: mine(s.a, s.at).some((h) => h.method === "tools/call" && h.tool === "space_list" && h.passed), ms };
}
const shown = (r: Answer) => (r.times === 0 ? "no answer" : `${r.tools} tools, call ${r.called ? "arrived" : "did not arrive"} at core, answered ${r.times} time${r.times === 1 ? "" : "s"}`);
/** The proof every case ends with: as many tools as in the control, and one of them used. */
async function works(a: Agent, what: string, seconds = 120, since?: number): Promise<boolean> {
  const s = await tell(a);
  const r = await answer(s, seconds);
  const usable = since === undefined ? "" : `, usable ${secs(s.at + r.ms - since)} after core's return`;
  return check(`${LABEL[a.kind]}: ${what}`, r.times === 1 && r.tools === a.tools && r.called, `${shown(r)}${usable}`);
}

type Entry = { state: string; detail: string | null; at: number };
const history = async (a: Agent): Promise<Entry[]> => (await core("history", a.id)).list;
const now = async (a: Agent): Promise<Entry> => (await history(a)).at(-1) ?? { state: "none", detail: null, at: 0 };
const show = (e: Entry) => `${e.state}${e.detail === null ? "" : ` ${e.detail}`}`;
const settled = (a: Agent, seconds = 120) => until(seconds, async () => show(await now(a)) === "running");

/** Restart the unit the way a crash, a script or a person does: past core. */
const kick = (list: Agent[]) => sh("systemctl", "restart", ...list.map((a) => a.unit));
const together = <T>(list: Agent[], fn: (a: Agent) => Promise<T>) => Promise.all(list.map(fn));

// ── Setup and the control every case compares with ───────────────────────
title("Setup and control, with core up");
if (!(await coreReady(600))) stop("core and the agent host did not connect");
person = (await core("person")).id;
const wanted: Kind[] = (process.env.ENGINES ?? "claude codex pi google").split(" ") as Kind[];
const agents: Agent[] = [];
for (const [i, kind] of wanted.entries()) agents.push(await create(person, ["Ada", "Bo", "Cy", "Di"][i]!, kind));
for (const a of agents) check(`${LABEL[a.kind]} starts and runs`, await settled(a), show(await now(a)));
await sleep(5_000);
await together(agents, async (a) => {
  let r = await answer(await tell(a), 120);
  check(`${LABEL[a.kind]}: control: the engine has Burrow tools in its first turn and uses one`, r.tools > 0 && r.called && r.times === 1, shown(r));
  for (let i = 0; i < 2 && !(r.tools > 0 && r.called); i++) {
    await sleep(5_000);
    r = await answer(await tell(a), 120);
    say(`     ${LABEL[a.kind]}: asked again: ${shown(r)}`);
  }
  a.tools = r.tools;
});
say(`     model requests in compressed form that were read: ${modelRequests.filter((r) => r.encoding !== "").length} of ${modelRequests.length}`);
if (agents.some((a) => a.tools < 1)) {
  say(`     offered to the last models: ${JSON.stringify(Object.fromEntries(modelRequests.map((r) => [r.path, r.offered.slice(0, 40)])))}`);
  stop("the control failed, so no case would prove anything");
}
const by = (kind: Kind) => agents.find((a) => a.kind === kind);

/** Put things back before the next case, whatever the last one left. */
async function calm(): Promise<void> {
  await set("up");
  if (!(await coreAnswers())) await container("start");
  await coreReady();
  for (const a of agents) {
    if ((await unit(a)).ActiveState === "active") continue;
    await core("restart", a.id);
    await settled(a);
    if (a.kind === "google") await googleWire(a);
  }
  await together(agents, (a) => settled(a, 180));
  await sleep(3_000);
}

async function outage(ms: number, log = false): Promise<void> {
  await calm();
  const from = Date.now();
  await set("down");
  await kick(agents);
  await sleep(ms);
  const early = await together(agents, engine);
  for (const [i, a] of agents.entries()) check(`${LABEL[a.kind]}: no engine runs after ${secs(ms)} without core`, early[i]!.length === 0, `${early[i]!.length} processes`);
  const waited = log ? (await hostLog(from)).filter((l) => /waiting for Burrow for \d+ minutes/.test(l)) : [];
  const back = Date.now();
  await set("up");
  await together(agents, (a) => works(a, `core back after ${secs(ms)}: the engine has its tools`, 150, back));
  for (const a of agents) check(`${LABEL[a.kind]}: one start of the engine`, listings(a, from).length === 1 && Number((await unit(a)).NRestarts) === 0, `${listings(a, from).length} listings, ${(await unit(a)).NRestarts} unit restarts`);
  if (log) {
    check("the host's log says who waits, while core is away", agents.every((a) => waited.some((l) => l.includes(a.id))), `${waited.length} lines for ${agents.length} agents`);
    check("and that it is over", await until(60, async () => { const l = await hostLog(from); return agents.every((a) => l.some((x) => x.includes(a.id) && x.includes("no longer waiting"))); }));
  }
}

// ── The cases ────────────────────────────────────────────────────────────
const CASES: Record<string, () => Promise<void>> = {
  "1": async () => {
    title("Case 1. The engine starts before core: 10 s, 50 s");
    await outage(10_000);
    await outage(50_000);
  },
  "1b": async () => {
    title("Case 1b. 2 minutes and more: the host's log looks every 30 s");
    await outage(160_000, true);
  },
  "1c": async () => {
    title("Case 1c. 20 minutes");
    await outage(1_200_000, true);
  },
  "2": async () => {
    title("Case 2. Core restarts twice during one wait");
    await calm();
    const from = Date.now();
    await set("no_mcp"); // the agents wait through both
    await kick(agents);
    const first = await restartCore();
    const second = await restartCore(3_000);
    const back = Date.now();
    await set("up");
    await coreReady();
    await together(agents, (a) => works(a, "tools after two restarts of core in one wait", 150, back));
    for (const a of agents) check(`${LABEL[a.kind]}: one start of the engine`, listings(a, from).length === 1, `${listings(a, from).length} listings; core away ${secs(first)} and ${secs(second)}`);
  },
  "3": async () => {
    title("Case 3. Core and the agents restart at the same moment");
    await calm();
    const from = Date.now();
    const [away] = await Promise.all([restartCore(), kick(agents)]);
    const back = Date.now();
    await coreReady();
    await together(agents, (a) => works(a, "tools", 180, back));
    for (const a of agents) check(`${LABEL[a.kind]}: at most one extra start of the engine`, listings(a, from).length === 1, `${listings(a, from).length} listings; core away ${secs(away)}`);
  },
  "4": async () => {
    title("Case 4. Core goes away between the check and the engine's first request, for 60 s");
    for (const a of agents) {
      await calm();
      const from = Date.now();
      let back = 0;
      trapOn((h) => h.uid === a.uid && h.probe && h.at > from, () => {
        void set("down").then(() => sleep(60_000)).then(() => set("up")).then(() => (back = Date.now()));
      });
      await kick([a]);
      check(`${LABEL[a.kind]}: the check was answered, then core was gone`, await until(30, () => !isUp()));
      await until(90, () => back > 0);
      await coreReady();
      // Claude Code: 30 s of core, 40 s of quiet, 10 s with its channel stopped, the start.
      const listed = await until(a.kind === "codex" ? 5 : 150, () => listings(a, back).length > 0);
      say(`     ${LABEL[a.kind]}: ${listed ? `listed its tools ${secs(listings(a, back)[0]!.at - back)} after core's return` : "has not asked for its tools yet"}`);
      await sleep(8_000);
      await works(a, "has its tools afterwards", 150, back);
      const u = await unit(a);
      check(`${LABEL[a.kind]}: one extra start of the engine at most, none by systemd`, listings(a, from).length === 1 && u.NRestarts === "0", `${listings(a, from).length} listings, ${u.NRestarts} unit restarts`);
      check(`${LABEL[a.kind]}: reads running, nothing missing`, await settled(a, 30), show(await now(a)));
    }
  },
  "4b": async () => {
    title("Case 4b. Claude Code, first start, then a long turn with a quiet child process");
    const a = by("claude");
    if (a === undefined) return;
    await calm();
    // As on a first start: the Burrow entries are not in Claude's config yet, so
    // burrow-cli writes them and runs `claude mcp list`, which lists the tools.
    await sh("systemctl", "stop", a.unit);
    await asAgent(a, "bun", "-e", "const f=process.env.HOME+'/.claude.json';const fs=require('fs');const j=JSON.parse(fs.readFileSync(f));for(const p of Object.values(j.projects??{}))delete p.mcpServers;fs.writeFileSync(f,JSON.stringify(j))");
    const from = Date.now();
    let back = 0;
    trapOn((h) => h.uid === a.uid && h.method === "tools/list" && /\(sdk-/.test(h.agent), () => {
      void set("down").then(() => sleep(60_000)).then(() => set("up")).then(() => (back = Date.now()));
    });
    await sh("systemctl", "start", a.unit);
    check("`claude mcp list` listed the tools, then core was gone", await until(60, () => !isUp()));
    await until(90, () => back > 0);
    await coreReady();
    const said = await tell(a, "CHILD", 240);
    await sleep(20_000);
    const before = await engine(a);
    check("its engine listed nothing", listings(a, from).length === 0);
    check("a quiet child process runs in the turn", (await processes(a)).some((p) => /^sleep 240$/.test(p.cmd)));
    check("core shows the missing tools while it works", await until(90, async () => show(await now(a)) === "running burrow_tools_missing"), show(await now(a)));
    const r = await answer(said, 330);
    // The resumed conversation still names the tools it once loaded; a call of one fails.
    check("a tool call does not arrive at core from this engine", !r.called);
    check("the turn is not interrupted: it ends, in the same engine", r.times === 1 && r.ms > 239_000 && (await engine(a)).join() === before.join(), `answered ${r.times} time after ${secs(r.ms)}`);
    const over = Date.now();
    check("then, idle, it is started again", await until(150, () => listings(a, over).length > 0), listings(a, over).length > 0 ? `${secs(listings(a, over)[0]!.at - over)} after the turn` : "no");
    await sleep(8_000);
    await works(a, "has its tools now", 120);
    check("one extra start, none by systemd", listings(a, from).length === 1 && (await unit(a)).NRestarts === "0", `${listings(a, from).length} listings`);
    check("reads running, nothing missing", await settled(a, 30), show(await now(a)));
  },
  "5": async () => {
    title("Case 5. Core answers, /mcp alone does not");
    await calm();
    const codex = by("codex");
    const before = codex === undefined ? {} : await threads(codex);
    const from = Date.now();
    await set("no_mcp");
    const others = agents.filter((a) => a.kind !== "codex");
    await kick(others);
    // Codex keeps running. The conversation it has open keeps its tools; a second
    // person's message needs a new one, and that has to wait.
    const open = codex === undefined ? null : await answer(await tell(codex), 60);
    if (open !== null) check("Codex: an open conversation goes on, and still has its tools", open.times === 1 && open.tools === codex!.tools && !open.called, shown(open));
    await sleep(5_000); // that turn's last words
    const asked = Date.now();
    const said = codex === undefined ? null : await tell(codex, "PLAIN", 0, (await core("other")).id);
    await sleep(60_000);
    for (const a of others) check(`${LABEL[a.kind]}: no engine runs without /mcp`, (await engine(a)).length === 0 && show(await now(a)) === "starting waiting_for_burrow", show(await now(a)));
    if (said !== null) check("Codex: a new conversation is not opened without tools: the message waits", (await answer(said, 1)).times === 0 && !modelRequests.some((r) => r.at > asked && r.path.endsWith("/responses")));
    const back = Date.now();
    await set("up");
    if (said !== null) {
      const r = await answer(said, 90);
      check("Codex: the waiting message is answered, with tools", r.times === 1 && r.tools === codex!.tools && r.called, shown(r));
    }
    await together(others, (a) => works(a, "tools once /mcp is back", 150, back));
    if (codex !== undefined) {
      await set("no_mcp");
      const again = Date.now();
      await kick([codex]);
      await sleep(30_000);
      check("Codex: no engine runs without /mcp either", (await engine(codex)).length === 0, show(await now(codex)));
      const up = Date.now();
      await set("up");
      await works(codex, "tools once /mcp is back", 150, up);
      const after = await threads(codex);
      check("Codex: the same conversation as before, resumed", Object.keys(before).length > 0 && Object.entries(before).every(([space, id]) => after[space] === id), `${Object.keys(before).length} conversations before, ${Object.keys(after).length} now`);
      check("Codex: one start of the engine", listings(codex, again).length === 1, `${listings(codex, again).length} listings`);
    }
    const loops = await together(agents, async (a) => Number((await unit(a)).NRestarts));
    check("no unit restarted in a loop", loops.every((n) => n === 0), loops.join(", "));
    for (const a of others) check(`${LABEL[a.kind]}: one start of the engine`, listings(a, from).length === 1, `${listings(a, from).length} listings`);
  },
  "6": async () => {
    title("Case 6. A refused token");
    await calm();
    await together(agents, (a) => core("refuse", a.id));
    const from = Date.now();
    await kick(agents);
    await together(agents, async (a) => {
      const told = await until(60, async () => show(await now(a)) === "crashed token_refused");
      check(`${LABEL[a.kind]}: core records why, while systemd still tries`, told, `${show(await now(a))} after ${secs(Date.now() - from)}`);
      const ended = await until(300, async () => (await unit(a)).ActiveState === "failed", 1000);
      check(`${LABEL[a.kind]}: the unit ends by itself within 4 minutes`, ended && Date.now() - from < 240_000, `${(await unit(a)).ActiveState} after ${secs(Date.now() - from)}`);
      check(`${LABEL[a.kind]}: no engine was started`, (await engine(a)).length === 0 && listings(a, from).length === 0);
      const html = await page(a);
      check(`${LABEL[a.kind]}: its page says that Burrow refused its token`, html.includes("Burrow refused its token") && !html.includes("waiting_for_burrow"), `${html.length} bytes`);
    });
    // Nothing but a person clears systemd's limit (5 starts in 300 s): not
    // Doctor's restart, which an older core's restart looks like, and not an
    // agent host that comes back.
    const limited = Date.now();
    const kept = async (what: string) => {
      for (const a of agents) {
        const u = await unit(a);
        check(`${LABEL[a.kind]}: ${what} leaves the start limit alone`, u.ActiveState === "failed" && listings(a, from).length === 0, `${u.ActiveState}, ${secs(Date.now() - from)} after the first refused start`);
      }
    };
    await together(agents, (a) => core("doctor_restart", a.id));
    await sleep(8_000);
    for (const a of agents) check(`${LABEL[a.kind]}: systemd refused Doctor's restart`, (await journal(a, limited)).some((l) => l.includes("Start request repeated too quickly")));
    await kept("Doctor's restart");
    await sh("systemctl", "restart", "burrow-agent-host");
    await sleep(3_000);
    check("the agent host is back", await coreReady(60));
    await sleep(5_000);
    await kept("a host that comes back");
    check("the limit still held when Restart was pressed", Date.now() - from < 290_000, secs(Date.now() - from));
    // The page's Restart button: a new token, and at once.
    await together(agents, async (a) => {
      await core("restart", a.id);
      check(`${LABEL[a.kind]}: Restart starts the unit at once`, await until(30, async () => (await unit(a)).ActiveState === "active"), (await unit(a)).ActiveState);
      await settled(a);
      if (a.kind === "google") await googleWire(a);
      await settled(a);
    });
    await sleep(5_000);
    await together(agents, (a) => works(a, "Restart gives it a new token, and it has its tools", 150));
  },
  "7": async () => {
    title("Case 7. Core restarts alone, twice, with an agent in a long turn");
    await calm();
    const before = await together(agents, async (a) => ({ pid: (await unit(a)).MainPID, engine: await engine(a) }));
    for (const [i, a] of agents.entries()) check(`${LABEL[a.kind]}: its engine is known`, before[i]!.engine.length > 0, `${before[i]!.engine.length} processes`);
    const from = Date.now();
    const busy = by("claude") ?? agents[0]!;
    const said = await tell(busy, "CHILD", 240);
    const sleeping = await until(30, async () => (await processes(busy)).some((p) => /sleep 240$/.test(p.cmd)));
    check(`${LABEL[busy.kind]}: a quiet child process runs in the turn`, sleeping);
    const one = await restartCore();
    await sleep(30_000);
    const two = await restartCore();
    await coreReady();
    const r = await answer(said, 300);
    check(`${LABEL[busy.kind]}: the turn finished and its answer arrived`, r.times === 1 && r.tools === busy.tools && r.called && r.ms > 239_000, `${shown(r)}, after ${secs(r.ms)}; core away ${secs(one)} and ${secs(two)}`);
    await sleep(Math.max(0, from + 420_000 - Date.now())); // long enough for a wrong second look
    const after = await together(agents, async (a) => ({ pid: (await unit(a)).MainPID, engine: await engine(a) }));
    for (const [i, a] of agents.entries()) check(`${LABEL[a.kind]}: the same unit process and the same engine`, JSON.stringify(after[i]) === JSON.stringify(before[i]), `${after[i]!.engine.length} engine processes`);
    await together(agents, (a) => works(a, "still has its tools", 120));
  },
  "8": async () => {
    title("Case 8. Stop during the wait");
    await calm();
    await set("down");
    await kick(agents);
    await sleep(8_000);
    for (const a of agents) {
      const at = Date.now();
      await sh("systemctl", "stop", a.unit);
      const ms = Date.now() - at;
      check(`${LABEL[a.kind]}: stopped in under 2 s`, ms < 2_000 && (await unit(a)).ActiveState === "inactive", `${ms} ms, ${(await unit(a)).ActiveState}`);
    }
    await set("up");
  },
  "9": async () => {
    title("Case 9. The nightly restart, by the updater's own code");
    await calm();
    writeFileSync("/usr/local/bin/rig-docker", `#!/bin/sh
case "$*" in
  inspect*) curl -sf --max-time 2 http://core-real:4000/health >/dev/null && echo healthy || echo unhealthy ;;
  *wget*) curl -sf --max-time 2 http://core-real:4000/health ;;
  *psql*) echo 0 ;;
esac
`);
    chmodSync("/usr/local/bin/rig-docker", 0o755);
    const nightly = async () => JSON.parse((await sh("env", "BURROW_UPDATE_DOCKER=/usr/local/bin/rig-docker", "python3", "/rig/updater.py")).trim().split("\n").at(-1) ?? "{}");
    const pids = await together(agents, async (a) => (await unit(a)).MainPID);
    await container("stop");
    const away = await nightly();
    check("core away: nobody is restarted, and it stays pending", (await together(agents, async (a) => (await unit(a)).MainPID)).join() === pids.join() && away.agents_restart_pending !== null && away.agents_restart_error === "core is not healthy", String(away.agents_restart_error));
    await container("start");
    await until(240, coreAnswers);
    await coreReady();
    const from = Date.now();
    const up = await nightly();
    check("core up: each agent is restarted once", up.agents_restarted === agents.length && up.agents_restart_pending === null, `${up.agents_restarted} restarted`);
    await together(agents, (a) => works(a, "tools after the nightly restart", 150));
    for (const a of agents) check(`${LABEL[a.kind]}: one start of the engine`, listings(a, from).length === 1, `${listings(a, from).length} listings`);
  },
  "10": async () => {
    title("Case 10. Ten waiting agents");
    await calm();
    const more: Agent[] = [];
    for (let i = agents.length; i < 10; i++) more.push(await create(person, `Extra ${i}`, "pi"));
    await together(more, (a) => settled(a));
    const all = [...agents, ...more];
    await set("no_mcp"); // turned away, but counted
    const from = Date.now();
    await kick(all);
    await sleep(100_000);
    const tries = hits.filter((h) => h.at > from + 40_000 && h.probe && all.some((a) => a.uid === h.uid));
    const rate = tries.length / 60;
    check("no more than 5 tries per second in total", rate <= 5 && rate > 0, `${rate.toFixed(1)} per second`);
    const per = new Map<number, Set<number>>();
    for (const t of tries) per.set(Math.floor(t.at / 200), (per.get(Math.floor(t.at / 200)) ?? new Set()).add(t.uid));
    const most = Math.max(...[...per.values()].map((s) => s.size));
    check("they do not try in step", most <= 5, `at most ${most} of ${all.length} in the same fifth of a second`);
    const back = Date.now();
    await set("up");
    await together(agents, (a) => works(a, "tools afterwards", 200, back));
    for (const a of more) await core("stop", a.id);
  },
};

/** The Codex conversations burrow-cli saved, by space: ids only. */
async function threads(a: Agent): Promise<Record<string, string>> {
  const file = (await sh("find", homeDir(a.id), "-path", "*burrow*", "-name", "threads.json")).trim().split("\n")[0] ?? "";
  return file === "" ? {} : (JSON.parse(readFileSync(file, "utf8")).threads ?? {});
}
/** The agent's page, as its owner gets it. */
async function page(a: Agent): Promise<string> {
  const jar = `${RIG}/jar-${a.slug}`;
  await sh("curl", "-s", "-o", "/dev/null", "-c", jar, "http://core-real:4000/dev/login?as=rig");
  return await sh("curl", "-sL", "-b", jar, "-c", jar, `http://core-real:4000/control/${a.slug}`);
}
for (const c of cases) {
  try {
    await CASES[c]!();
  } catch (e) {
    check(`case ${c} ran to its end`, false, e instanceof Error ? e.message : String(e));
  }
}

// ── No token anywhere ────────────────────────────────────────────────────
title("No token in a journal, a process argument or a state file");
{
  const planted = `rig-planted-${crypto.randomUUID()}`;
  await sh("systemd-cat", "-t", "rig", "echo", planted);
  await sleep(1_000);
  const secrets: string[] = [];
  for (const a of agents) {
    const dir = `${homeDir(a.id)}/.config/burrow/agents`;
    for (const f of existsSync(dir) ? readdirSync(dir).filter((x) => x.endsWith(".credentials.json")) : []) secrets.push(JSON.parse(readFileSync(`${dir}/${f}`, "utf8")).token);
  }
  const log = await sh("journalctl", "--no-pager", "-o", "cat");
  const args: string[] = [];
  for (const p of readdirSync("/proc").filter((x) => /^\d+$/.test(x))) {
    try {
      args.push(readFileSync(`/proc/${p}/cmdline`, "utf8"));
    } catch {
      // gone
    }
  }
  let state = "";
  for (const a of agents) {
    const dir = `${homeDir(a.id)}/.local/state/burrow/sessions`;
    for (const f of existsSync(dir) ? readdirSync(dir).filter((x) => /\.(json|log)$/.test(x)) : []) state += readFileSync(`${dir}/${f}`, "utf8");
  }
  let pages = "";
  if (await coreAnswers()) for (const a of agents) pages += await page(a);
  const count = (text: string) => secrets.filter((s) => s !== "" && text.includes(s)).length;
  check("the planted value is found in the journal", log.includes(planted));
  check("no token is", secrets.length === agents.length && count(log) + count(args.join("\n")) + count(state) + count(pages) === 0, `${secrets.length} tokens; journal ${count(log)}, arguments ${count(args.join("\n"))}, state files ${count(state)}, pages ${count(pages)}`);
}
say("");
say(failed === 0 ? `ALL PASSED, ${checks} checks` : `${failed} of ${checks} checks FAILED`);
process.exit(failed === 0 ? 0 : 1);
