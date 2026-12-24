/**
 * MEASUREMENT, run by hand: how long does Claude Code's screen stay unchanged
 * while it is WORKING? second_look.ts restarts an agent that missed Burrow's
 * tools only when its screen has not changed for QUIET_MS, so that number has
 * to be longer than any pause of a working agent. RUN THIS AGAIN AT EVERY
 * CLAUDE CODE VERSION CHANGE (versions.env); README.md has the command.
 *
 *   bun claude_idle.ts [case ...]        no case: all of them
 *   HOLD=240                             how long each case works, in seconds
 *   REDUCED=0                            without prefersReducedMotion (default: with)
 *
 * It starts the real `claude` in a tmux of its own against a stand-in for the
 * Anthropic API on loopback, with a fake key, and captures the pane every
 * second. ONLY in a throwaway Linux container and as a user with an empty
 * home: it writes that home's Claude config. It refuses anywhere else.
 *
 * One line per case: the longest time the screen stood still. Exit 1 when a
 * working case stood still for more than half of QUIET_MS.
 */
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { QUIET_MS } from "../../src/second_look.ts";

const HOLD = Number(process.env.HOLD ?? "240");
const REDUCED = process.env.REDUCED !== "0";
const PORT = 4911;
const API = `http://127.0.0.1:${PORT}`;
const SESSION = "suite-agent";
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

/** What each case makes Claude do. `idle` ones are NOT working: they show what a finished turn looks like. */
const CASES: Record<string, { what: string; idle?: boolean; later?: boolean }> = {
  FIRSTTOKEN: { what: "the provider sends nothing until the end" },
  OVERLOADED: { what: "529 on every request, no x-should-retry" },
  UNAVAILABLE: { what: "503 on every request, no x-should-retry" },
  RETRYAFTER: { what: "529 with retry-after: 60" },
  THINKING: { what: "one thinking block, no new text" },
  BASH: { what: "a silent shell command" },
  MCP: { what: "a long call to an MCP tool" },
  // `later`: Claude answers at once and goes on waiting for the sub-agent.
  SUBAGENT: { what: "a sub-agent running a silent command", later: true },
  COMPACT: { what: "/compact, and the provider sends nothing until the end" },
  BACKGROUND: { what: "the turn is over, a background shell still runs", idle: true },
};

/* ---- the stand-in API ---- */

type Block = { type: "text"; text: string } | { type: "tool_use"; name: string; input: Record<string, unknown> };

function answer(blocks: Block[], thinkSeconds = 0): Response {
  const enc = new TextEncoder();
  const body = new ReadableStream({
    async start(c) {
      const send = (type: string, data: object) => {
        try {
          c.enqueue(enc.encode(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`));
        } catch {
          // the client went away
        }
      };
      const usage = { input_tokens: 10, output_tokens: 1 };
      send("message_start", { message: { id: `msg_${crypto.randomUUID()}`, type: "message", role: "assistant", model: "claude-sonnet-4-5", content: [], stop_reason: null, usage } });
      let index = 0;
      if (thinkSeconds > 0) {
        send("content_block_start", { index, content_block: { type: "thinking", thinking: "", signature: "" } });
        send("content_block_delta", { index, delta: { type: "thinking_delta", thinking: "Let me think about it." } });
        for (let t = 0; t < thinkSeconds; t += 15) {
          await sleep(15_000);
          send("ping", {});
        }
        send("content_block_delta", { index, delta: { type: "signature_delta", signature: "c2ln" } });
        send("content_block_stop", { index: index++ });
      }
      for (const b of blocks) {
        if (b.type === "text") {
          send("content_block_start", { index, content_block: { type: "text", text: "" } });
          send("content_block_delta", { index, delta: { type: "text_delta", text: b.text } });
        } else {
          send("content_block_start", { index, content_block: { type: "tool_use", id: `toolu_${crypto.randomUUID()}`, name: b.name, input: {} } });
          send("content_block_delta", { index, delta: { type: "input_json_delta", partial_json: JSON.stringify(b.input) } });
        }
        send("content_block_stop", { index: index++ });
      }
      send("message_delta", { delta: { stop_reason: blocks.some((b) => b.type === "tool_use") ? "tool_use" : "end_turn", stop_sequence: null }, usage: { output_tokens: 20 } });
      send("message_stop", {});
      try {
        c.close();
      } catch {
        // already closed
      }
    },
  });
  return new Response(body, { headers: { "content-type": "text/event-stream" } });
}

function serveApi(): void {
  const done = () => answer([{ type: "text", text: "Finished." }]);
  const shell = (extra: object = {}) =>
    answer([{ type: "tool_use", name: "Bash", input: { command: `sleep ${HOLD}`, description: "wait", timeout: (HOLD + 60) * 1000, ...extra } }]);
  const fail = (status: number, type: string, headers: Record<string, string> = {}) =>
    Response.json({ type: "error", error: { type, message: "Overloaded" } }, { status, headers });
  let requests = 0;
  let compactions = 0;
  Bun.serve({
    hostname: "127.0.0.1",
    port: PORT,
    idleTimeout: 0,
    async fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/requests") return Response.json(requests);
      if (url.pathname === "/compactions") return Response.json(compactions);
      if (!url.pathname.endsWith("/v1/messages")) return Response.json({ input_tokens: 10, data: [] });
      const body = (await req.json()) as { stream?: boolean; model: string; tools?: { name: string }[]; messages: { content: string | { type: string; text?: string }[] }[] };
      const last = body.messages.at(-1)!.content;
      const parts = typeof last === "string" ? [{ type: "text", text: last }] : last;
      const word = /\bRUN_([A-Z]+)\b/.exec(parts.map((p) => p.text ?? "").join("\n"))?.[1] ?? "";
      if (body.stream !== true) {
        return Response.json({ id: "m", type: "message", role: "assistant", model: body.model, content: [{ type: "text", text: "ok" }], stop_reason: "end_turn", usage: { input_tokens: 1, output_tokens: 1 } });
      }
      // Claude Code's own words for a compaction; `compactions` shows that they still fit.
      if (/detailed summary of (the|this|our) conversation/i.test(parts.map((p) => p.text ?? "").join("\n"))) {
        compactions++;
        await sleep(HOLD * 1000);
        return answer([{ type: "text", text: "<summary>Nothing much.</summary>" }]);
      }
      if (word === "" || parts.some((p) => p.type === "tool_result")) return done();
      requests++;
      const agent = body.tools?.find((t) => t.name === "Agent" || t.name === "Task")?.name ?? "Agent";
      switch (word) {
        case "FIRSTTOKEN":
          await sleep(HOLD * 1000);
          return done();
        case "OVERLOADED":
          return fail(529, "overloaded_error");
        case "UNAVAILABLE":
          return fail(503, "api_error");
        case "RETRYAFTER":
          return fail(529, "overloaded_error", { "retry-after": "60" });
        case "THINKING":
          return answer([{ type: "text", text: "Finished." }], HOLD);
        case "MCP":
          return answer([{ type: "tool_use", name: "mcp__slow__wait", input: {} }]);
        case "SUBAGENT":
          return answer([{ type: "tool_use", name: agent, input: { description: "wait a while", prompt: "RUN_BASH", subagent_type: "general-purpose" } }]);
        case "BACKGROUND":
          return shell({ run_in_background: true });
        default:
          return shell();
      }
    },
  });
}

/** A stdio MCP server with one tool that takes HOLD seconds. */
async function serveMcp(): Promise<void> {
  let buffer = "";
  const decoder = new TextDecoder();
  for await (const chunk of Bun.stdin.stream()) {
    buffer += decoder.decode(chunk, { stream: true });
    for (let nl = buffer.indexOf("\n"); nl >= 0; nl = buffer.indexOf("\n")) {
      const m = JSON.parse(buffer.slice(0, nl)) as { id?: number; method: string; params?: { protocolVersion?: string } };
      buffer = buffer.slice(nl + 1);
      if (m.id === undefined) continue;
      const reply = (result: object) => console.log(JSON.stringify({ jsonrpc: "2.0", id: m.id, result }));
      if (m.method === "initialize") reply({ protocolVersion: m.params?.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "slow", version: "0" } });
      else if (m.method === "tools/list") reply({ tools: [{ name: "wait", description: "wait", inputSchema: { type: "object", properties: {} } }] });
      else if (m.method === "tools/call") setTimeout(() => reply({ content: [{ type: "text", text: "waited" }] }), HOLD * 1000);
      else reply({});
    }
  }
}

/* ---- the measurement ---- */

function sh(argv: string[]): string {
  return Bun.spawnSync(argv, { stdout: "pipe", stderr: "pipe" }).stdout.toString();
}
const capture = () => sh(["tmux", "capture-pane", "-p", "-t", `=${SESSION}:`]);

async function measure(name: string, home: string): Promise<boolean> {
  const { what, idle, later } = CASES[name]!;
  const work = `${home}/work`;
  const env = { ANTHROPIC_API_KEY: KEY, ANTHROPIC_BASE_URL: API, ANTHROPIC_MODEL: "claude-sonnet-4-5", DISABLE_AUTOUPDATER: "1", BASH_MAX_TIMEOUT_MS: "7200000", MCP_TOOL_TIMEOUT: "7200000" };
  const claude = ["claude", "--dangerously-skip-permissions", "--mcp-config", `${home}/mcp.json`];
  sh(["tmux", "new-session", "-d", "-s", SESSION, ...Object.entries(env).flatMap(([k, v]) => ["-e", `${k}=${v}`]), "-c", work, ...claude]);
  for (let i = 0; i < 60 && !/bypass permissions on/.test(capture()); i++) await sleep(500);
  await sleep(3000);
  const type = async (text: string) => {
    sh(["tmux", "send-keys", "-t", `=${SESSION}:`, "-l", text]);
    await sleep(500);
    sh(["tmux", "send-keys", "-t", `=${SESSION}:`, "Enter"]);
  };
  if (name === "COMPACT") {
    // Something to compact first.
    for (const text of ["hello", "hello again"]) {
      await type(text);
      await sleep(5000);
    }
  }
  await type(name === "COMPACT" ? "/compact" : `RUN_${name}`);
  // A turn that ends in the background case first has to end; the others are on screen after a moment.
  await sleep(idle ? 15_000 : 300);
  const started = Date.now();
  let previous = capture();
  let since = started;
  let longest = 0;
  let screen = previous;
  let at = 0;
  let ended = "";
  for (let i = 1; i < HOLD - 5; i++) {
    await sleep(Math.max(0, started + i * 1000 - Date.now()));
    const now = capture();
    // The turn is over once Claude says so: the case's answer, or its giving up on the provider.
    if (!idle && !later && ((name !== "COMPACT" && /Finished\./.test(now)) || (/API Error/.test(now) && !/retry/i.test(now)))) {
      ended = `; the turn ended after ${i} s`;
      break;
    }
    if (now !== previous) since = Date.now();
    else if (Date.now() - since > longest) {
      longest = Date.now() - since;
      screen = now;
      at = i;
    }
    previous = now;
  }
  const requests = await (await fetch(`${API}/requests`)).text();
  if (name === "COMPACT" && (await (await fetch(`${API}/compactions`)).json()) === 0) {
    console.log("LONG COMPACT: no compaction was seen, so nothing was measured");
    sh(["tmux", "kill-server"]);
    return false;
  }
  const ok = idle === true || longest * 2 <= QUIET_MS;
  console.log(`${ok ? "ok  " : "LONG"} ${name} (${what}): unchanged for at most ${(longest / 1000).toFixed(1)} s, at second ${at}${ended}; model requests so far ${requests}`);
  for (const line of screen.split("\n").filter((l) => l.trim() !== "").slice(-9)) console.log(`     | ${line.slice(0, 110)}`);
  sh(["tmux", "kill-server"]);
  await sleep(2000);
  return ok;
}

const KEY = "sk-ant-api03-fake-key-for-a-rig-0123456789abcdef";

if (import.meta.main) {
  if (process.argv[2] === "--api") serveApi();
  else if (process.argv[2] === "--mcp") await serveMcp();
  else {
    const home = process.env.HOME ?? "";
    if (process.platform !== "linux" || home === "" || existsSync(`${home}/.claude.json`) || existsSync(`${home}/.claude`)) {
      console.error("run this only in a throwaway Linux container, as a user whose home has no Claude config");
      process.exit(2);
    }
    const names = process.argv.length > 2 ? process.argv.slice(2) : Object.keys(CASES);
    const unknown = names.filter((n) => CASES[n] === undefined);
    if (unknown.length > 0) {
      console.error(`no such case: ${unknown.join(", ")}; there are ${Object.keys(CASES).join(", ")}`);
      process.exit(2);
    }
    mkdirSync(`${home}/.claude`, { recursive: true });
    mkdirSync(`${home}/work`, { recursive: true });
    writeFileSync(
      `${home}/.claude.json`,
      JSON.stringify({
        hasCompletedOnboarding: true,
        bypassPermissionsModeAccepted: true,
        customApiKeyResponses: { approved: [KEY.slice(-20)], rejected: [] },
        projects: { [`${home}/work`]: { hasTrustDialogAccepted: true, hasCompletedProjectOnboarding: true } },
      }),
    );
    writeFileSync(`${home}/.claude/settings.json`, JSON.stringify({ skipDangerousModePermissionPrompt: true, prefersReducedMotion: REDUCED }));
    const self = [process.execPath, import.meta.path];
    writeFileSync(`${home}/mcp.json`, JSON.stringify({ mcpServers: { slow: { command: self[0], args: [self[1], "--mcp"], env: { HOLD: String(HOLD) } } } }));
    const api = Bun.spawn([...self, "--api"], { stdout: "inherit", stderr: "inherit" });
    await sleep(1000);
    console.log(`${sh(["claude", "--version"]).trim()}, reduced motion ${REDUCED ? "on" : "off"}, ${HOLD} s a case, QUIET_MS ${QUIET_MS}`);
    let ok = true;
    for (const name of names) ok = (await measure(name, home)) && ok;
    api.kill();
    process.exit(ok ? 0 : 1);
  }
}
