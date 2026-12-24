/**
 * The stand-in core and model service for nested_runs.sh, and the checks. Runs
 * as root in the agent host's container, beside the real daemon.
 *
 * The model is a script. Told "START <command>", it has the agent run the
 * command; told "WRITE <file>", it has Codex write that file. So the agent's own
 * Codex starts a second one, as an agent does, and the second has to write.
 */
import { existsSync, readFileSync } from "node:fs";

const CORE = "http://127.0.0.1:4000";
const RELAY = "/api/agents/llm/openai/v1";
const SPACE = "01a2a5fc-0000-7000-8000-00000000cafe";
const AGENT = "01a2a5fc-0000-7000-8000-0000000000a1";
const USER = `agent-${AGENT.slice(-12)}`;
const WORK = `/home/${USER}/work`;
const TOPIC = "runtime:stand-in-nested";

type Socket = { send(text: string): unknown };
let host: Socket | null = null;
let runtime: Socket | null = null;
let state = "";
let ref = 0;
let failures = 0;

const push = (ws: Socket, topic: string, event: string, payload: unknown) => ws.send(JSON.stringify(["1", String(++ref), topic, event, payload]));
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const file = (name: string) => (existsSync(`${WORK}/${name}`) ? readFileSync(`${WORK}/${name}`, "utf8") : null);

function check(what: string, ok: boolean, more = ""): void {
  if (!ok) failures++;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${more === "" ? "" : ` (${more.trim()})`}`);
}

async function until<T>(seconds: number, probe: () => T | null | undefined | false): Promise<T | null> {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(200)) {
    const v = probe();
    if (v) return v;
  }
  return null;
}

const say = (text: string) => ({ type: "message", role: "assistant", id: "m1", content: [{ type: "output_text", text }] });
const run = (cmd: string) => ({ type: "function_call", id: "f1", call_id: "c1", name: "exec_command", arguments: JSON.stringify({ cmd, yield_time_ms: 30_000 }) });

/** What the model does next, from the last thing it was told. */
function next(input: any[]): unknown {
  const last = input.at(-1);
  if (last.type === "function_call_output") return say(`The command said: ${JSON.stringify(last.output)}`);
  const text = JSON.stringify(last);
  const start = /START \[\[(.+?)\]\]/.exec(text);
  if (start) return run(start[1]!);
  const write = /WRITE ([a-z.]+)/.exec(text);
  return write ? run(`echo made > ${write[1]}`) : say("pong");
}

/** The same script for Claude Code: "WRITE <file>" has it write that file with its own tool. */
function claudeSays(body: any): Response {
  const parts = [body.messages.filter((m: any) => m.role === "user").at(-1).content].flat();
  const done = parts.some((p: any) => p.type === "tool_result");
  const write = /WRITE (\S+)/.exec(parts.map((p: any) => p.text ?? (typeof p === "string" ? p : "")).join(" "));
  const [block, delta, stop] =
    !done && write && body.tools?.length > 0
      ? [{ type: "tool_use", id: "t1", name: "Write", input: {} }, { type: "input_json_delta", partial_json: JSON.stringify({ file_path: write[1], content: "made\n" }) }, "tool_use"]
      : [{ type: "text", text: "" }, { type: "text_delta", text: JSON.stringify(parts).slice(0, 400) }, "end_turn"];
  const events = [
    { type: "message_start", message: { id: "m", type: "message", role: "assistant", model: body.model, content: [], stop_reason: null, usage: { input_tokens: 1, output_tokens: 1 } } },
    { type: "content_block_start", index: 0, content_block: block },
    { type: "content_block_delta", index: 0, delta },
    { type: "content_block_stop", index: 0 },
    { type: "message_delta", delta: { stop_reason: stop }, usage: { output_tokens: 1 } },
    { type: "message_stop" },
  ];
  return new Response(events.map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
}

Bun.serve({
  port: 4000,
  hostname: "127.0.0.1",
  idleTimeout: 120,
  async fetch(req: Request, server: { upgrade(r: Request): boolean }) {
    const url = new URL(req.url);
    if (url.pathname.endsWith("/websocket")) return server.upgrade(req) ? undefined : new Response("no", { status: 400 });
    if (req.method === "POST" && url.pathname === "/v1/messages") return claudeSays((await req.json()) as any);
    if (req.method !== "POST" || url.pathname !== `${RELAY}/responses`) return new Response("{}", { status: 404 });
    let body = new Uint8Array(await req.arrayBuffer());
    if (req.headers.get("content-encoding") === "zstd") body = new Uint8Array(Bun.zstdDecompressSync(body));
    const events = [
      { type: "response.created", response: { id: "r1" } },
      { type: "response.output_item.done", output_index: 0, item: next(JSON.parse(new TextDecoder().decode(body)).input) },
      { type: "response.completed", response: { id: "r1", usage: { input_tokens: 1, input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 } } },
    ];
    return new Response(events.map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
  },
  websocket: {
    message(ws: any, raw: string | Buffer) {
      const [join, r, topic, event, payload] = JSON.parse(String(raw)) as [string, string, string, string, any];
      ws.send(JSON.stringify([join, r, topic, "phx_reply", { status: "ok", response: {} }]));
      if (event === "phx_join") {
        if (topic === "agent_host:control") host = ws;
        if (topic === TOPIC) runtime = ws;
      }
      if (event === "agent.state") state = payload.state;
    },
  },
} as never);

/** A command as the agent, in its work dir, with the environment its own commands have. Not in sync: Codex asks this process for its model. */
async function asAgent(script: string, stdin = ""): Promise<{ code: number; out: string; err: string }> {
  const p = Bun.spawn(
    ["runuser", "-u", USER, "--", "env", `HOME=/home/${USER}`, "PATH=/usr/local/bin:/usr/bin:/bin", `CODEX_HOME=${WORK}/.codex`, "sh", "-c", script],
    { cwd: WORK, stdin: new Blob([stdin]), stdout: "pipe", stderr: "pipe" },
  );
  const [out, err, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  return { code, out, err };
}

const codex = (name: string, options = "") => `codex exec --skip-git-repo-check ${options} 'WRITE ${name}' </dev/null`;
const bwrapSaid = (text: string) => /bwrap: [^\n"\\]*/.exec(text)?.[0] ?? "no line of bwrap's";

if ((await until(60, () => host)) === null) {
  console.log("RESULT: FAIL (the agent host never connected)");
  process.exit(1);
}
push(host!, "agent_host:control", "agent.start", {
  agent_id: AGENT, runtime_id: TOPIC.slice("runtime:".length), runtime_token: "made-up-runtime-token-0000", harness: "codex", core_url: CORE,
  env: { CODEX_RELAY_KEY: "brk_MADE-UP-nested", CODEX_RELAY_BASE_URL: `${CORE}${RELAY}`, CODEX_RELAY_MODEL: "stand-in-model" }, files: [], force_keys: [],
});
check("the agent runs", (await until(150, () => state === "running" && runtime)) !== null, state);

// The agent's own Codex starts the nested one.
const command = `${codex("nested.txt")} > said.txt 2>&1; echo $? > code.txt`;
if (runtime) {
  push(runtime, TOPIC, "attention", {
    signal: { space_id: SPACE, message_id: "01a2a5fc-0000-7000-8000-000000000001", reason: "directed" },
    message: { content: `START [[${command}]]`, author: "someone" },
  });
}
await until(150, () => file("code.txt"));
check("the nested codex exec ended, with exit code 0 whatever it did", file("code.txt") === "0\n", file("code.txt") ?? "it never ended");
check("a nested codex exec started by the agent writes its file", file("nested.txt") === "made\n", bwrapSaid(file("said.txt") ?? ""));

// The agent keeps the last word.
const readOnly = await asAgent(codex("read.only", "--sandbox read-only"));
check("an explicit --sandbox wins", file("read.only") === null, bwrapSaid(readOnly.out));
await asAgent("cp .codex/config.toml kept.toml; { echo 'sandbox_mode = \"read-only\"'; cat kept.toml; } > .codex/config.toml");
const own = await asAgent(codex("own.setting"));
check("the agent's own sandbox_mode wins", file("own.setting") === null, bwrapSaid(own.out));
await asAgent("cp kept.toml .codex/config.toml");

const plain = await asAgent("bwrap --ro-bind / / --dev /dev true");
console.log(`note bwrap --dev as the agent: exit ${plain.code}, ${plain.err.trim() || "nothing"}`);

// Claude Code refuses this option for root: so whose process is an agent's?
const owner = Bun.spawnSync(["sh", "-c", `ps -o user:32= -p "$(systemctl show -p MainPID --value burrow-agent@${AGENT}.service)"`]).stdout.toString().trim();
check("the agent runs as its own user, not as root", owner === USER, owner);
const claude = (name: string, options = "") =>
  asAgent(`ANTHROPIC_BASE_URL=${CORE} ANTHROPIC_API_KEY=sk-ant-made-up CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 claude -p ${options} 'WRITE ${WORK}/${name}' </dev/null`);
const asks = await claude("claude.asks");
check("a nested claude -p without its option writes nothing and exits 0", file("claude.asks") === null && asks.code === 0, `exit ${asks.code}`);
const writes = await claude("claude.txt", "--dangerously-skip-permissions");
check("a nested claude -p with --dangerously-skip-permissions writes its file", file("claude.txt") === "made\n", writes.err || `exit ${writes.code}`);

const wrote = await asAgent("crontab -", "0 2 * * * true\n");
check("crontab warns and writes", wrote.code === 0 && wrote.err.startsWith("This schedule is deleted when Burrow updates this computer"), wrote.err);
const list = await asAgent("crontab -l");
check("crontab -l prints the schedule and nothing else", list.out === "0 2 * * * true\n" && list.err === "", list.err);

console.log(failures === 0 ? "RESULT: PASS" : `RESULT: FAIL (${failures})`);
process.exit(failures === 0 ? 0 : 1);
