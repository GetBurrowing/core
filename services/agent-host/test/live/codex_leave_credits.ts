/**
 * The stand-in core and model services for codex_leave_credits.sh, and the
 * checks. Runs as root in the agent host's container, beside the real daemon.
 * Prints what was there, never a key, a sign-in link or a code.
 */
import { createHash } from "node:crypto";
import { existsSync, lstatSync, readFileSync, readdirSync, renameSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";

const CORE = "http://127.0.0.1:4000";
const RELAY = "/api/agents/llm/openai/v1";
const OWN = "/own/v1";
const CREDITS_MODEL = "stand-in-credits-model";
const SPACE = "01a2a006-0000-7000-8000-00000000cafe";
const CONTROL = "01a2a006-0000-7000-8000-0000000000c0";
const AGENT = "01a2a006-0000-7000-8000-0000000000a1";

type Socket = { send(text: string): unknown; data: { url: URL } };
interface Seen { state: string; detail: string | null; kind: string | null; code: boolean }
const observed = new Map<string, Seen[]>();
const requests: Array<{ path: string; key: string; model: string | null }> = [];
const runtimes = new Map<string, Socket>();
const turnsDone: string[] = [];
const failedTurns: string[] = [];
let host: Socket | null = null;
let ref = 0;
let failures = 0;

const sha = (s: string | Uint8Array) => createHash("sha256").update(s).digest("hex").slice(0, 12);
const push = (ws: Socket, topic: string, event: string, payload: unknown) => ws.send(JSON.stringify(["1", String(++ref), topic, event, payload]));
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

function check(what: string, ok: boolean, more = ""): void {
  if (!ok) failures++;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${more === "" ? "" : ` (${more})`}`);
}

async function until<T>(seconds: number, probe: () => T | null | undefined | false): Promise<T | null> {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(200)) {
    const v = probe();
    if (v) return v;
  }
  return null;
}

function see(o: Record<string, any>): void {
  const code = o.login?.step === "device_code" && /^[A-Z0-9]+-[A-Z0-9]+$/.test(o.login.code ?? "") && String(o.login.url).startsWith("https://auth.openai.com/");
  const list = observed.get(o.agent_id) ?? [];
  list.push({ state: o.state, detail: o.detail ?? null, kind: o.login_kind ?? null, code });
  observed.set(o.agent_id, list);
}

const answer = (model: string) =>
  [
    { type: "response.created", response: { id: "r1" } },
    { type: "response.output_item.done", output_index: 0, item: { type: "message", role: "assistant", id: "m1", content: [{ type: "output_text", text: `pong from ${model}` }] } },
    { type: "response.completed", response: { id: "r1", usage: { input_tokens: 1, input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 } } },
  ].map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join("");

Bun.serve({
  port: 4000,
  hostname: "127.0.0.1",
  idleTimeout: 120,
  async fetch(req: Request, server: { upgrade(r: Request, o: never): boolean }) {
    const url = new URL(req.url);
    if (url.pathname.endsWith("/websocket")) return server.upgrade(req, { data: { url } } as never) ? undefined : new Response("no", { status: 400 });
    if (req.method !== "POST" || !url.pathname.endsWith("/responses")) return new Response("{}", { status: 404 });
    let body = new Uint8Array(await req.arrayBuffer());
    if (req.headers.get("content-encoding") === "zstd") body = new Uint8Array(Bun.zstdDecompressSync(body));
    const model = (JSON.parse(new TextDecoder().decode(body)) as { model?: string }).model ?? null;
    requests.push({ path: url.pathname, key: sha((req.headers.get("authorization") ?? "").replace("Bearer ", "")), model });
    return new Response(answer(model ?? "?"), { headers: { "content-type": "text/event-stream" } });
  },
  websocket: {
    message(ws: any, raw: string | Buffer) {
      const [join, r, topic, event, payload] = JSON.parse(String(raw)) as [string, string, string, string, any];
      ws.send(JSON.stringify([join, r, topic, "phx_reply", { status: "ok", response: {} }]));
      if (event === "phx_join") {
        if (topic === "agent_host:control") host = ws;
        else runtimes.set(topic, ws);
      }
      if (event === "agent.state") see(payload);
      if (event === "host.inventory") for (const o of payload.agents) see(o);
      if (event === "typing" && payload.typing === false) turnsDone.push(topic);
      if (event === "reply") failedTurns.push(topic);
    },
    close(ws: any) {
      for (const [t, s] of runtimes) if (s === ws) runtimes.delete(t);
    },
  },
} as never);

const home = (id: string) => `/home/agent-${id.slice(-12)}/work`;
const config = (id: string) => `${home(id)}/.codex/config.toml`;
const text = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : "");
const aside = (id: string) => (existsSync(`${home(id)}/.burrow-codex`) ? readdirSync(`${home(id)}/.burrow-codex`).filter((f) => f.startsWith("threads.left-credits-")).length : 0);
const topic = (id: string) => `runtime:stand-in-${id.slice(-4)}`;

/** agent.start as core sends it; resolves with the first settled state after it. */
async function start(id: string, env: Record<string, string>): Promise<Seen> {
  // systemd refuses a unit's sixth start within five minutes (units.ts). Nobody
  // switches an agent that often; this run does, so its count starts again here.
  Bun.spawnSync(["systemctl", "reset-failed", `burrow-agent@${id}.service`]);
  runtimes.delete(topic(id));
  observed.set(id, []);
  push(host!, "agent_host:control", "agent.restart", {
    agent_id: id, runtime_id: topic(id).slice("runtime:".length), runtime_token: "made-up-runtime-token-0000", harness: "codex", core_url: CORE, env, files: null, force_keys: [],
  });
  // The status file of the process before can be read once more, so a state counts when it holds.
  const last = await until(150, () => {
    const list = observed.get(id)!;
    const now = list.at(-1);
    return list.length > 1 && now && ["running", "needs_login", "crashed"].includes(now.state) ? now : null;
  });
  await sleep(12_000);
  return observed.get(id)!.at(-1) ?? last ?? { state: "nothing", detail: null, kind: null, code: false };
}

const credits = (key: string) => ({ CODEX_RELAY_KEY: key, CODEX_RELAY_BASE_URL: `${CORE}${RELAY}`, CODEX_RELAY_MODEL: CREDITS_MODEL });

/** One message to the agent, always in the same space; the model request its turn made. */
async function message(id: string) {
  const from = requests.length;
  const done = turnsDone.length;
  const bad = failedTurns.length;
  const ws = await until(60, () => runtimes.get(topic(id)));
  if (!ws) return { request: null, finished: false };
  const n = String(++ref).padStart(12, "0");
  push(ws, topic(id), "attention", { signal: { space_id: SPACE, message_id: `01a2a006-0000-7000-8000-${n}`, reason: "directed" }, message: { content: `ping ${n}`, author: "someone" } });
  const finished = (await until(120, () => turnsDone.length > done)) !== null && failedTurns.length === bad;
  return { request: requests.slice(from).at(0) ?? null, finished };
}

async function asAgent(id: string, argv: string[], stdin = ""): Promise<number> {
  const p = Bun.spawn(["runuser", "-u", `agent-${id.slice(-12)}`, "--", "env", `HOME=${home(id).replace(/\/work$/, "")}`, `CODEX_HOME=${home(id)}/.codex`, ...argv], {
    cwd: home(id), stdin: new Blob([stdin]), stdout: "ignore", stderr: "ignore",
  });
  return await p.exited;
}

/** `resumed`: the space has a thread from the own login, which keeps its model. Core's relay sets the model of every request. */
async function onCredits(round: string, key: string, resumed = false): Promise<void> {
  const s = await start(AGENT, credits(key));
  check(`${round}: on credits it runs`, s.state === "running", `${s.state} ${s.detail ?? ""}`);
  check(`${round}: the login is reported as the relay's`, s.kind === "relay", String(s.kind));
  const m = await message(AGENT);
  check(`${round}: a message goes to the relay with this start's key and is answered`, m.finished && m.request?.path === `${RELAY}/responses` && m.request.key === sha(key));
  check(`${round}: Codex asks for ${resumed ? "the thread's" : "the credits"} model`, (m.request?.model === CREDITS_MODEL) !== resumed, String(m.request?.model));
}

/** config.toml above its first table, where Burrow writes, and the rest, which is the owner's. */
function parts(id: string): { top: string; tables: string } {
  const all = text(config(id));
  const at = all.search(/^\[/m);
  return at === -1 ? { top: all, tables: "" } : { top: all.slice(0, at), tables: all.slice(at) };
}

async function leaves(round: string): Promise<void> {
  const owners = parts(AGENT);
  const before = requests.length;
  const s = await start(AGENT, {});
  check(`${round}: it asks for a ChatGPT sign-in, with a code`, s.state === "needs_login" && s.code, s.state);
  check(`${round}: it was never reported running`, !observed.get(AGENT)!.some((o) => o.state === "running" && o.kind !== "relay"));
  const left = parts(AGENT);
  const lines = owners.top.split("\n");
  check(`${round}: the config had Burrow's two lines, and lost exactly those`, lines[0]!.includes(RELAY) && lines[1]!.includes(CREDITS_MODEL) && left.top === lines.slice(2).join("\n") && left.tables === owners.tables);
  check(`${round}: its conversations are set aside`, !existsSync(`${home(AGENT)}/.burrow-codex/threads.json`) && aside(AGENT) > 0);
  check(`${round}: nothing went to a model service`, requests.length === before);
}

if ((await until(60, () => host)) === null) {
  console.log("RESULT: FAIL (the agent host never connected)");
  process.exit(1);
}
const control = await start(CONTROL, {});
if (control.state === "needs_login" && !control.code) {
  console.log("RESULT: NOT RUN (OpenAI's sign-in host gave no code; is it reachable from here?)");
  process.exit(3);
}
check("control: an agent that never ran on credits asks for a ChatGPT sign-in, with a code", control.state === "needs_login" && control.code, control.state);

for (const round of ["first round", "second round"]) {
  await onCredits(round, `brk_MADE-UP-${round.replace(" ", "-")}`);
  await leaves(round);
}

// The owner signs in: an own key and an own base URL stand in for ChatGPT, whose login nobody here has.
const ownKey = "sk-MADE-UP-own-key";
const hand = `# written by hand\nopenai_base_url = "${CORE}${OWN}"\n\n[profiles.mine]\nmodel = "${CREDITS_MODEL}"\n`;
await asAgent(AGENT, ["sh", "-c", "cat > .codex/config.toml"], hand);
await asAgent(AGENT, ["codex", "login", "--with-api-key"], `${ownKey}\n`);
const auth = `${home(AGENT)}/.codex/auth.json`;
const files = () => [auth, config(AGENT)].map((p) => sha(readFileSync(p))).join(" ");
const kept = files();
for (const round of ["own login", "own login, started again"]) {
  const s = await start(AGENT, {});
  check(`${round}: it runs, and the login is not called ChatGPT's`, s.state === "running" && s.kind === "api_key", `${s.state} ${s.kind} ${s.detail ?? ""}`);
  const m = await message(AGENT);
  check(`${round}: the old space is answered by the own service, not with the credits model`, m.finished && m.request?.path === `${OWN}/responses` && m.request.key === sha(ownKey) && m.request.model !== CREDITS_MODEL, String(m.request?.model));
  check(`${round}: login and config are byte for byte the same`, files() === kept);
}

// An agent that left credits on an older host: no marker.
await onCredits("stuck since an older host", "brk_MADE-UP-old", true);
unlinkSync(`${home(AGENT)}/.codex/burrow-relay.json`);
await leaves("stuck since an older host");

// A config Burrow will not write: the agent says why, and the manual steps get it out.
await onCredits("a config that is a link", "brk_MADE-UP-link");
renameSync(config(AGENT), `${config(AGENT)}.real`);
symlinkSync(`${config(AGENT)}.real`, config(AGENT));
await start(AGENT, {});
const refused = await until(90, () => (observed.get(AGENT)!.at(-1)?.state === "crashed" ? observed.get(AGENT)!.at(-1)! : null));
await sleep(45_000); // systemd gives up after five tries
const settled = observed.get(AGENT)!.at(-1)!;
check("a config that is a link: refused with its reason", refused?.detail === "credits_login_left: config_is_a_link" && settled.detail === refused.detail && settled.state === "crashed", `${settled.state} ${settled.detail}`);
check("a config that is a link: nothing was changed", lstatSync(config(AGENT)).isSymbolicLink() && text(config(AGENT)).includes(RELAY) && existsSync(auth));
unlinkSync(config(AGENT));
writeFileSync(`${config(AGENT)}.real`, text(`${config(AGENT)}.real`));
renameSync(`${config(AGENT)}.real`, config(AGENT));
await leaves("a config that is a link, made a file again");

console.log(failures === 0 ? "RESULT: PASS" : `RESULT: FAIL (${failures})`);
process.exit(failures === 0 ? 0 : 1);
