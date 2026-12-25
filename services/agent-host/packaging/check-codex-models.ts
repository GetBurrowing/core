/**
 * Build-time check of codex-models.json with the image's own Codex (core task
 * 01a2ac68): what does it send in the first request of each of our models?
 *
 *   bun run packaging/check-codex-models.ts <codex-models.json>
 *
 * `codex exec` with the config an agent on credits gets, a made-up key and a
 * stand-in for the model service on 127.0.0.1; nothing leaves the machine. Fails
 * the build when Codex refuses the file, when tools aren't loaded on demand, when a
 * tool is there that can't work here, or when another effort is sent.
 */
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setRelayConfig } from "../src/codex_login.ts";
import { EFFORT, MODELS, WITHOUT, modelsFileProblem, setCreditsLines } from "../src/codex_models.ts";

type Tool = { type?: string; name?: string; description?: string; tools?: Tool[] };
type Request = { tools?: Tool[]; input: { type?: string; tools?: Tool[] }[]; reasoning?: { effort?: string } };

let seen: Request | null = null;
const events = [
  { type: "response.created", response: { id: "r1" } },
  { type: "response.output_item.done", output_index: 0, item: { type: "message", role: "assistant", id: "m1", content: [{ type: "output_text", text: "pong" }] } },
  { type: "response.completed", response: { id: "r1", usage: { input_tokens: 1, input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 } } },
];
const server = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  async fetch(req) {
    if (req.method !== "POST") return new Response("no", { status: 404 });
    let body = new Uint8Array(await req.arrayBuffer());
    if (req.headers.get("content-encoding") === "zstd") body = new Uint8Array(Bun.zstdDecompressSync(body));
    seen ??= JSON.parse(new TextDecoder().decode(body)) as Request;
    return new Response(events.map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
  },
});

/** Every tool the model is offered, those declared inside `exec` included. */
function offered(r: Request): { names: string[]; onDemand: boolean } {
  const flat = (tools: Tool[]): Tool[] => tools.flatMap((t) => [t, ...flat(t.tools ?? [])]);
  const all = flat([...(r.tools ?? []), ...r.input.flatMap((i) => (i.type === "additional_tools" ? (i.tools ?? []) : []))]);
  const exec = all.find((t) => t.name === "exec");
  const inside = [...(exec?.description ?? "").matchAll(/^#+ `?(\w+)/gm)].map((m) => m[1]!);
  return { names: [...all.map((t) => t.name ?? t.type ?? "?"), ...inside], onDemand: exec !== undefined };
}

const file = process.argv[2] ?? "";
const bad: string[] = [];
for (const model of Object.keys(MODELS)) {
  const problem = modelsFileProblem(model, file);
  if (problem !== null) throw new Error(`${file}: ${problem}`);
  const home = mkdtempSync(join(tmpdir(), "check-codex-models-"));
  const env = { PATH: process.env.PATH ?? "", HOME: home, CODEX_HOME: home };
  writeFileSync(join(home, "config.toml"), setRelayConfig(setCreditsLines("", { list: file }), { baseUrl: `http://127.0.0.1:${server.port}/v1`, model }));
  const login = Bun.spawn(["codex", "login", "--with-api-key"], { env, stdin: new Blob(["made-up-key\n"]), stdout: "ignore", stderr: "ignore" });
  if ((await login.exited) !== 0) throw new Error(`${model}: codex login refuses the file`);
  seen = null;
  const run = Bun.spawn(["codex", "exec", "--skip-git-repo-check", "ping"], { env, cwd: home, stdin: "ignore", stdout: "ignore", stderr: "ignore" });
  const limit = setTimeout(() => run.kill(), 60_000);
  await run.exited;
  clearTimeout(limit);
  if (seen === null) throw new Error(`${model}: codex sent no request`);
  const { names, onDemand } = offered(seen);
  const effort = (seen as Request).reasoning?.effort;
  if (!onDemand) bad.push(`${model}: tools are not loaded on demand`);
  for (const tool of [...WITHOUT, "web", "web__run", "web_search"]) if (names.includes(tool)) bad.push(`${model}: offers ${tool}`);
  if (effort !== EFFORT) bad.push(`${model}: sends effort ${effort}`);
  console.error(`check-codex-models: ${model}: effort ${effort}; ${names.join(" ")}`);
}
server.stop(true);
if (bad.length > 0) {
  console.error(bad.join("\n"));
  process.exit(1);
}
