/**
 * The stand-in core and model service for codex_conventions.sh, and the checks.
 * Runs as root in the agent host's container, beside the real daemon. It reads
 * what Codex sends to the model; every key is made up.
 */
import { existsSync, readFileSync } from "node:fs";

const CORE = "http://127.0.0.1:4000";
const RELAY = "/api/agents/llm/openai/v1";
const SPACE = "01a29f4c-0000-7000-8000-00000000cafe";
/** Straight onto the conventions; and one whose conversation begins without them. */
const FRESH = "01a29f4c-0000-7000-8000-0000000000a1";
const OWNERS = "01a29f4c-0000-7000-8000-0000000000b2";
const RULE = "House rule 4711: the blue printer is for invoices only.";
const OWN_FILE = "# Mine\n\nHouse rule 4712: kept in the Codex home by hand.\n";
// The text itself, from where the image has it: not through the host's code, which is what is checked.
const CLAUDE_MD: string = "/usr/local/share/burrow/cli/src/claude_md.ts";
const { BURROW_CONVENTIONS } = (await import(CLAUDE_MD)) as { BURROW_CONVENTIONS: string };

type Socket = { send(text: string): unknown };
const states = new Map<string, string[]>();
const requests: string[] = [];
const runtimes = new Map<string, Socket>();
let host: Socket | null = null;
let ref = 0;
let failures = 0;

const push = (ws: Socket, topic: string, event: string, payload: unknown) => ws.send(JSON.stringify(["1", String(++ref), topic, event, payload]));
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const count = (text: string, part: string) => text.split(part).length - 1;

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

/** Every string in a request, one after the other: what the model is told. */
function strings(v: unknown): string {
  if (typeof v === "string") return `${v}\n`;
  return typeof v === "object" && v !== null ? Object.values(v).map(strings).join("") : "";
}

const see = (o: Record<string, any>) => states.set(o.agent_id, [...(states.get(o.agent_id) ?? []), o.state]);

const answer = [
  { type: "response.created", response: { id: "r1" } },
  { type: "response.output_item.done", output_index: 0, item: { type: "message", role: "assistant", id: "m1", content: [{ type: "output_text", text: "pong" }] } },
  { type: "response.completed", response: { id: "r1", usage: { input_tokens: 1, input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 } } },
].map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join("");

Bun.serve({
  port: 4000,
  hostname: "127.0.0.1",
  idleTimeout: 120,
  async fetch(req: Request, server: { upgrade(r: Request): boolean }) {
    const url = new URL(req.url);
    if (url.pathname.endsWith("/websocket")) return server.upgrade(req) ? undefined : new Response("no", { status: 400 });
    if (req.method !== "POST" || url.pathname !== `${RELAY}/responses`) return new Response("{}", { status: 404 });
    let body = new Uint8Array(await req.arrayBuffer());
    if (req.headers.get("content-encoding") === "zstd") body = new Uint8Array(Bun.zstdDecompressSync(body));
    requests.push(strings(JSON.parse(new TextDecoder().decode(body))));
    return new Response(answer, { headers: { "content-type": "text/event-stream" } });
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
    },
    close(ws: any) {
      for (const [t, s] of runtimes) if (s === ws) runtimes.delete(t);
    },
  },
} as never);

const work = (id: string) => `/home/agent-${id.slice(-12)}/work`;
const topic = (id: string) => `runtime:stand-in-${id.slice(-4)}`;
const inHome = (id: string) => `${work(id)}/.codex/AGENTS.md`;
const file = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : null);

async function asAgent(id: string, script: string, stdin = ""): Promise<void> {
  const p = Bun.spawn(["runuser", "-u", `agent-${id.slice(-12)}`, "--", "sh", "-ec", script], { cwd: work(id), stdin: new Blob([stdin]) });
  if ((await p.exited) !== 0) throw new Error(`as the agent: ${script}`);
}

/** A start as core sends it, with the owner's AGENTS.md; done when the agent runs and its runtime is connected. */
async function start(what: string, id: string): Promise<void> {
  Bun.spawnSync(["systemctl", "reset-failed", `burrow-agent@${id}.service`]);
  runtimes.delete(topic(id));
  states.set(id, []);
  push(host!, "agent_host:control", "agent.restart", {
    agent_id: id, runtime_id: topic(id).slice("runtime:".length), runtime_token: "made-up-runtime-token-0000", harness: "codex", core_url: CORE,
    env: { CODEX_RELAY_KEY: "brk_MADE-UP-conventions", CODEX_RELAY_BASE_URL: `${CORE}${RELAY}`, CODEX_RELAY_MODEL: "stand-in-model" },
    files: [{ key: "AGENTS.md", content: `# Owner\n\n${RULE}\n`, version: 1 }], force_keys: [],
  });
  const running = await until(150, () => states.get(id)!.at(-1) === "running" && runtimes.has(topic(id)));
  check(`${what}: the agent runs`, running !== null, states.get(id)!.at(-1) ?? "nothing");
}

/** One message, always in the same space, and what the model was told for it. */
async function told(id: string, words: string): Promise<string> {
  const ws = await until(60, () => runtimes.get(topic(id)));
  const from = requests.length;
  if (ws) {
    const n = String(++ref).padStart(12, "0");
    push(ws, topic(id), "attention", { signal: { space_id: SPACE, message_id: `01a29f4c-0000-7000-8000-${n}`, reason: "directed" }, message: { content: words, author: "someone" } });
  }
  return (await until(120, () => requests.slice(from).find((r) => r.includes(words)))) ?? "";
}

function hears(what: string, request: string, conventions: boolean): void {
  check(`${what}: the message reached the model`, request !== "");
  check(`${what}: the owner's rule is there`, request.includes(RULE));
  const n = count(request, BURROW_CONVENTIONS.trim());
  check(`${what}: Burrow's conventions are ${conventions ? "there, whole" : "not there"}`, conventions ? n > 0 : n === 0 && request !== "", `${n} times`);
}

if ((await until(60, () => host)) === null) {
  console.log("RESULT: FAIL (the agent host never connected)");
  process.exit(1);
}

await start("new conversation", FRESH);
hears("new conversation", await told(FRESH, "first words"), true);
await start("resumed after a restart", FRESH);
const again = await told(FRESH, "second words");
check("resumed after a restart: it is the same conversation", again.includes("first words"));
hears("resumed after a restart", again, true);

// An owner's own file at that path. It is planted before the start that counts,
// so this conversation begins without the conventions, as every one from before
// this task did.
await start("the owner's own file", OWNERS);
await asAgent(OWNERS, "rm -f .codex/AGENTS.md; cat > .codex/AGENTS.md", OWN_FILE);
await start("the owner's own file, started again", OWNERS);
const own = await told(OWNERS, "third words");
hears("the owner's own file", own, false);
check("the owner's own file: Codex reads it", own.includes("House rule 4712"));
check("the owner's own file: byte for byte the same", file(inHome(OWNERS)) === OWN_FILE);
const journal = Bun.spawnSync(["journalctl", "-u", "burrow-agent-host", "--no-pager", "-o", "cat"]).stdout.toString();
check("the owner's own file: the log says so, without its text", journal.includes(".codex/AGENTS.md is not the host's") && !journal.includes("House rule"));

await asAgent(OWNERS, "rm .codex/AGENTS.md");
await start("a conversation from before", OWNERS);
const before = await told(OWNERS, "fourth words");
check("a conversation from before: it is the same conversation", before.includes("third words"));
hears("a conversation from before", before, true);

console.log(failures === 0 ? "RESULT: PASS" : `RESULT: FAIL (${failures})`);
process.exit(failures === 0 ? 0 : 1);
