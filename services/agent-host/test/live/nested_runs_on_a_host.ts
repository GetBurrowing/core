/**
 * Nested Codex runs on a full_machine host (core task 01a2a5fc). A manual
 * check, never in CI. Run it on a Linux test host, as an ordinary user, with the
 * pinned codex on PATH:
 *
 *   bun run services/agent-host/test/live/nested_runs_on_a_host.ts
 *
 * WHAT IS REAL: the host with its AppArmor and kernel settings, Codex, and the
 * agent host's code that writes the settings. WHAT IS NOT: the model, a script
 * on 127.0.0.1, and the key. Everything it writes is in one temp folder.
 *
 * The first run is the control: without the settings its file must be missing.
 */
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { MACHINE_CODEX_CONFIG, setRelayConfig, writeNestedRunDefaults } from "../../src/codex_login.ts";

const home = mkdtempSync(join(tmpdir(), "nested-runs-"));
const work = join(home, "work");
const codexHome = join(work, ".codex");
const config = join(codexHome, "config.toml");
mkdirSync(codexHome, { recursive: true, mode: 0o700 });
let failures = 0;

function check(what: string, ok: boolean, more = ""): void {
  if (!ok) failures++;
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${more === "" ? "" : ` (${more})`}`);
}

const model = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  async fetch(req: Request) {
    if (req.method !== "POST" || !new URL(req.url).pathname.endsWith("/responses")) return new Response("{}", { status: 404 });
    let body = new Uint8Array(await req.arrayBuffer());
    if (req.headers.get("content-encoding") === "zstd") body = new Uint8Array(Bun.zstdDecompressSync(body));
    const last = JSON.parse(new TextDecoder().decode(body)).input.at(-1);
    const write = /WRITE ([a-z.]+)/.exec(JSON.stringify(last));
    const item =
      last.type === "function_call_output" || write === null
        ? { type: "message", role: "assistant", id: "m1", content: [{ type: "output_text", text: JSON.stringify(last.output ?? "pong") }] }
        : { type: "function_call", id: "f1", call_id: "c1", name: "exec_command", arguments: JSON.stringify({ cmd: `echo made > ${write[1]}` }) };
    const events = [
      { type: "response.created", response: { id: "r1" } },
      { type: "response.output_item.done", output_index: 0, item },
      { type: "response.completed", response: { id: "r1", usage: { input_tokens: 1, input_tokens_details: null, output_tokens: 1, output_tokens_details: null, total_tokens: 2 } } },
    ];
    return new Response(events.map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
  },
});

async function codex(args: string[], stdin = ""): Promise<{ code: number; said: string }> {
  const p = Bun.spawn(["codex", ...args], {
    cwd: work,
    env: { PATH: process.env.PATH ?? "", HOME: home, CODEX_HOME: codexHome },
    stdin: new Blob([stdin]),
    stdout: "pipe",
    stderr: "pipe",
  });
  const [out, err, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  return { code, said: /bwrap: [^\n"\\]*/.exec(out + err)?.[0] ?? "nothing from bwrap" };
}

async function nested(name: string, ...options: string[]) {
  const r = await codex(["exec", "--skip-git-repo-check", ...options, `WRITE ${name}`]);
  return { ...r, wrote: existsSync(join(work, name)) };
}

console.log(`uid ${process.getuid?.()}, ${MACHINE_CODEX_CONFIG} ${existsSync(MACHINE_CODEX_CONFIG) ? "IS THERE" : "is not there"}`);
const base = `http://127.0.0.1:${model.port}/api/agents/llm/openai/v1`;
writeFileSync(config, setRelayConfig("", { baseUrl: base, model: "stand-in-model" }), { mode: 0o600 });
check("codex takes the made-up key", (await codex(["login", "--with-api-key"], "brk_MADE-UP\n")).code === 0);

const without = await nested("without.txt");
check("control: without the settings nothing is written, and the exit code is 0", !without.wrote && without.code === 0, without.said);

writeNestedRunDefaults(codexHome, (l) => console.log(`note ${l}`));
const text = readFileSync(config, "utf8");
check("the relay's lines are still lines 1 and 2", text.startsWith(`openai_base_url = "${base}"\nmodel = "stand-in-model"\n`));
const plain = await nested("plain.txt");
check("with them a plain nested run writes its file", plain.wrote, plain.said);
check("the login still works", (await codex(["login", "status"])).code === 0);
writeNestedRunDefaults(codexHome, (l) => console.log(`note ${l}`));
check("a second start changes nothing", readFileSync(config, "utf8") === text);
const asked = await nested("asked.txt", "--sandbox", "read-only");
check("an explicit --sandbox wins", !asked.wrote, asked.said);

writeFileSync(config, setRelayConfig('sandbox_mode = "read-only"\n', { baseUrl: base, model: "stand-in-model" }));
writeNestedRunDefaults(codexHome, () => {});
const own = await nested("own.txt");
check("the agent's own sandbox_mode stays, and wins", !own.wrote && readFileSync(config, "utf8").includes('sandbox_mode = "read-only"\napproval_policy = "never"\n'), own.said);

model.stop(true);
console.log(`${failures === 0 ? "RESULT: PASS" : `RESULT: FAIL (${failures})`}; files in ${home}`);
process.exit(failures === 0 ? 0 : 1);
