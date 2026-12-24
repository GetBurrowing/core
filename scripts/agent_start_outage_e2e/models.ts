// The stand-in models of scripts/agent-start-outage-e2e.sh (task 01a29e5b):
// Anthropic, OpenAI's Responses (Codex), chat completions and Google's API (pi).
// All four do the same with a message that carries an order `E2E-<KIND>-<seconds>-n<number>`:
//
//   CHILD only: run `sleep <seconds>` in the agent's shell, a quiet child process
//   find the Burrow tools, through the engine's own tool search where it hides
//     them (Claude Code and Codex always, pi on Google's wire), and count them
//   call one, so that the call has to arrive at core
//   answer `pong n<number> tools=<count>`, with burrow_reply where the engine
//     has it (Claude Code, Codex), else as its last words, which pi's bridge posts
//
// A model that is not offered the tools still answers, with tools=0.
import { readFileSync } from "node:fs";

export type Call = { name: string; input: Record<string, unknown>; namespace?: string; wire?: string };
/** A tool to call, or the turn's last words. */
type Next = Call | string;
const DONE = "Done.";

const ORDER = /E2E-([A-Z]+)-(\d+)-(n\d+)/g;
const BURROW = /\bmcp__burrow__[a-z][a-z0-9_]*/g;
const SPACE = /space_id="([^"]+)"|space_id: ?([0-9a-f-]{36})|"space_id": ?"([0-9a-f-]{36})"/g;
const PROBE_TOOL = "space_list"; // reads only, and every agent may call it

/** What the conversation says since the newest order: the calls made and the results that came back. */
interface Talk {
  /** Text up to and with the order. */
  before: string;
  /** Names of the tools called since. */
  calls: string[];
  /** Everything since, as JSON. */
  since: string;
  /** Tools the request offers, by the name the model would use. */
  offered: Call[];
}

const unique = (text: string): string[] => [...new Set(text.match(BURROW) ?? [])];
const find = (t: Talk, re: RegExp): Call | undefined => t.offered.find((c) => re.test(c.name));

/** The next step, the same for every wire. */
export function next(t: Talk): Next {
  const order = [...t.before.matchAll(ORDER)].at(-1);
  const spaceMatch = [...t.before.matchAll(SPACE)].at(-1);
  if (order === undefined) return DONE;
  const [, kind, seconds, nonce] = order as unknown as [string, string, string, string];
  const space = spaceMatch?.[1] ?? spaceMatch?.[2] ?? spaceMatch?.[3] ?? "";
  const called = (re: RegExp) => t.calls.some((n) => re.test(n));
  if (called(/(burrow|suite)_reply$/)) return DONE;

  const shell = find(t, /^(Bash|bash|shell|exec_command|shell_command|local_shell)$/);
  if (kind === "CHILD" && shell !== undefined && !called(new RegExp(`^${shell.name}$`))) {
    const command = `sleep ${seconds}`;
    const ms = Number(seconds) * 1000 + 30_000;
    const input: Record<string, Record<string, unknown>> = {
      Bash: { command, description: "wait", timeout: ms },
      bash: { command, timeout: Number(seconds) + 30 },
      exec_command: { cmd: command, yield_time_ms: 1000 },
      shell_command: { command, timeout_ms: ms },
      shell: { command: ["bash", "-c", command], timeout_ms: ms },
    };
    return { ...shell, input: input[shell.name] ?? { command } };
  }

  const search = find(t, /^(ToolSearch|tool_search)$/);
  const direct = t.offered.map((c) => c.name).filter((n) => /^mcp__burrow__/.test(n));
  if (direct.length === 0 && search !== undefined && !called(/^(ToolSearch|tool_search)$/)) {
    return { ...search, input: { query: search.name === "ToolSearch" ? "mcp__burrow__" : "burrow", max_results: 1000, limit: 1000 } };
  }
  const found = unique(t.since);
  const count = direct.length > 0 ? direct.length : found.length;
  const probe = find(t, new RegExp(`^mcp__burrow__${PROBE_TOOL}$`));
  if (!called(new RegExp(`${PROBE_TOOL}$`))) {
    if (probe !== undefined) return { ...probe, input: {} };
    if (count > 0 && search !== undefined && !t.since.includes(`select:mcp__burrow__${PROBE_TOOL}`)) {
      return { ...search, input: { query: `select:mcp__burrow__${PROBE_TOOL}`, max_results: 5, limit: 5 } };
    }
  }
  const reply = find(t, /(^|_)(burrow|suite)_reply$/);
  const pong = `pong ${nonce} tools=${count}`;
  if (reply !== undefined) return { ...reply, input: { space_id: space, content: pong } };
  const load = "select:mcp__burrow-channel__burrow_reply";
  if (search?.name === "ToolSearch" && !t.since.includes(load)) return { ...search, input: { query: load, max_results: 5 } };
  return pong;
}

const J = (v: unknown): string => JSON.stringify(v) ?? "";
/** Splits a conversation at the last entry `isUser` that carries an order. */
function talk(entries: unknown[], isUser: (e: any) => boolean, names: (e: any) => string[], offered: Call[]): Talk {
  const at = entries.findLastIndex((e) => isUser(e) && J(e).match(ORDER) !== null);
  // Quotes inside JSON strings are escaped; the order's tag is read as text.
  const before = at < 0 ? "" : J(entries[at]).replaceAll('\\"', '"');
  const after = entries.slice(at + 1);
  return { before, calls: after.flatMap(names), since: J(after), offered };
}

const id = (p: string) => `${p}_${crypto.randomUUID().replaceAll("-", "")}`;
const events = (list: { type?: string; [k: string]: unknown }[], named = true): Response =>
  new Response(list.map((e) => `${named ? `event: ${e.type}\n` : ""}data: ${J(e)}\n\n`).join("") + (named ? "" : "data: [DONE]\n\n"), { headers: { "content-type": "text/event-stream" } });

/* ---- Anthropic ---- */
function anthropic(body: any): Response {
  const offered = (body.tools ?? []).map((t: any) => ({ name: t.name ?? "", input: {} }));
  const calls = (m: any) => (m.role === "assistant" && Array.isArray(m.content) ? m.content.filter((b: any) => b.type === "tool_use").map((b: any) => b.name) : []);
  const isOrder = (m: any) => m.role === "user" && !J(m).includes('"tool_result"');
  const said = body.stream === true ? next(talk(body.messages ?? [], isOrder, calls, offered)) : DONE;
  const step = typeof said === "string" ? null : said;
  const message = { id: id("msg"), type: "message", role: "assistant", model: body.model, content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 5, output_tokens: 1 } };
  if (body.stream !== true) return Response.json({ ...message, content: [{ type: "text", text: "ok" }], stop_reason: "end_turn" });
  const block = step ? { type: "tool_use", id: id("toolu"), name: step.name, input: {} } : { type: "text", text: "" };
  const delta = step ? { type: "input_json_delta", partial_json: J(step.input) } : { type: "text_delta", text: said };
  return events([
    { type: "message_start", message },
    { type: "content_block_start", index: 0, content_block: block },
    { type: "content_block_delta", index: 0, delta },
    { type: "content_block_stop", index: 0 },
    { type: "message_delta", delta: { stop_reason: step ? "tool_use" : "end_turn", stop_sequence: null }, usage: { output_tokens: 9 } },
    { type: "message_stop" },
  ]);
}

/* ---- OpenAI Responses: Codex ---- */
function responses(body: any): Response {
  const items = body.input ?? [];
  // What tool_search found is not among `tools`: it stays in the conversation as the search's output.
  const found = items.filter((e: any) => e.type === "tool_search_output").flatMap((e: any) => e.tools ?? []);
  const offered: Call[] = [...(body.tools ?? []), ...found].flatMap((t: any) =>
    Array.isArray(t.tools)
      ? t.tools.map((x: any) => ({ name: `${t.name}${t.name.endsWith("__") ? "" : "__"}${x.name}`, namespace: t.name, wire: x.name, input: {} }))
      : [{ name: t.name ?? t.type ?? "", input: {} }],
  );
  const calls = (e: any) => (/_call$/.test(e.type ?? "") ? [e.namespace ? `${e.namespace}__${e.name}` : (e.name ?? e.type.replace(/_call$/, ""))] : []);
  const said = next(talk(items, (e) => e.role === "user", calls, offered));
  const step = typeof said === "string" ? null : said;
  const n = id("resp");
  const usage = { input_tokens: 1, output_tokens: 1, total_tokens: 2 };
  const item = step?.name === "tool_search"
    ? { type: "tool_search_call", id: id("ts"), call_id: id("call"), execution: "client", arguments: { query: step.input.query, limit: 1000 }, status: "completed" }
    : step
    ? { type: "function_call", id: id("fc"), call_id: id("call"), name: step.wire ?? step.name, ...(step.namespace ? { namespace: step.namespace } : {}), arguments: J(step.input), status: "completed" }
    : { type: "message", id: id("msg"), role: "assistant", status: "completed", content: [{ type: "output_text", text: said, annotations: [] }] };
  return events([
    { type: "response.created", response: { id: n } },
    { type: "response.output_item.done", output_index: 0, item },
    { type: "response.completed", response: { id: n, usage } },
  ]);
}

/* ---- OpenAI chat completions: pi ---- */
function chat(body: any): Response {
  const offered = (body.tools ?? []).map((t: any) => ({ name: t.function?.name ?? "", input: {} }));
  const words = next(talk(body.messages ?? [], (m) => m.role === "user", (m) => (m.tool_calls ?? []).map((c: any) => c.function?.name ?? ""), offered));
  const step = typeof words === "string" ? null : words;
  const chunk = (delta: object, finish: string | null) => ({ id: id("chatcmpl"), object: "chat.completion.chunk", created: 1, model: body.model, choices: [{ index: 0, delta, finish_reason: finish }] });
  const said = step ? { role: "assistant", tool_calls: [{ index: 0, id: id("call"), type: "function", function: { name: step.name, arguments: J(step.input) } }] } : { role: "assistant", content: words };
  if (body.stream !== true) return Response.json({ id: "x", object: "chat.completion", created: 1, model: body.model, choices: [{ index: 0, message: said, finish_reason: "stop" }] });
  return events([chunk(said, null), chunk({}, step ? "tool_calls" : "stop")], false);
}

/* ---- Google: pi ---- */
function google(body: any): Response {
  const offered = (body.tools ?? []).flatMap((t: any) => (t.functionDeclarations ?? []).map((f: any) => ({ name: f.name, input: {} })));
  const names = (c: any) => (c.parts ?? []).flatMap((p: any) => (p.functionCall ? [p.functionCall.name] : []));
  const words = next(talk(body.contents ?? [], (c) => c.role === "user" && !J(c).includes('"functionResponse"'), names, offered));
  const step = typeof words === "string" ? null : words;
  const part = step ? { functionCall: { name: step.name, args: step.input }, thoughtSignature: "c2ln" } : { text: words };
  const out = { candidates: [{ content: { role: "model", parts: [part] }, finishReason: "STOP", index: 0 }], usageMetadata: { promptTokenCount: 1, candidatesTokenCount: 1, totalTokenCount: 2 } };
  return new Response(`data: ${J(out)}\n\n`, { headers: { "content-type": "text/event-stream" } });
}

/** Codex compresses its requests. A body that cannot be read must never count as "no tools". */
async function read(req: Request): Promise<any> {
  const raw = new Uint8Array(await req.arrayBuffer());
  const how = req.headers.get("content-encoding") ?? "";
  const bytes = how === "zstd" ? Bun.zstdDecompressSync(raw) : how === "gzip" ? Bun.gunzipSync(raw) : raw;
  return JSON.parse(new TextDecoder().decode(bytes));
}

export interface Seen {
  at: number;
  path: string;
  encoding: string;
  offered: string[];
}
export const requests: Seen[] = [];

const CATALOGUE = {
  default_model: "gpt-5.5",
  models: [
    {
      provider: "openai",
      provider_label: "OpenAI",
      wire: "openai_responses",
      model: "gpt-5.5",
      label: "Stub",
      good_for: "Tests",
      is_default: true,
      price_per_million_micros: { input_token: "1000000", output_token: "1000000" },
    },
  ],
};

export async function answer(req: Request): Promise<Response> {
  const path = new URL(req.url).pathname;
  // Claude Code listens to a channel only when Anthropic's flags say so and its
  // organisation's policy has loaded: here one without any restriction, and no
  // managed settings.
  if (path === "/api/claude_code/policy_limits") return Response.json({ restrictions: {} });
  if (path.startsWith("/api/claude_code/")) return Response.json({ error: { type: "not_found_error" } }, { status: 404 });
  if (path.startsWith("/api/eval/")) return Response.json({ features: { tengu_harbor: { defaultValue: true }, tengu_harbor_permissions: { defaultValue: true } } });
  if (path.endsWith("/responses") && req.method !== "POST") return new Response("", { status: 404 }); // Codex tries a socket first
  // What the gateway tells core, for an agent on Burrow credits.
  if (path.startsWith("/api/gateway/") && path.endsWith("/models")) return Response.json(CATALOGUE);
  if (path.startsWith("/api/gateway/") && path.endsWith("/balance")) return Response.json({ used_pct: 0, monthly_limit_millicredits: 50_000 });
  if (req.method !== "POST") return Response.json({ object: "list", data: [] });
  let body: any;
  try {
    body = await read(req);
  } catch (e) {
    console.error(`UNREADABLE model request ${path} ${req.headers.get("content-encoding")}: ${String(e)}`);
    return new Response("unreadable", { status: 400 });
  }
  const names = J(body.tools ?? []).match(/"name":"[^"]+"/g)?.map((n) => n.slice(8, -1)) ?? [];
  requests.push({ at: Date.now(), path, encoding: req.headers.get("content-encoding") ?? "", offered: names });
  if (path.endsWith("/messages")) return anthropic(body);
  if (path.endsWith("/responses")) return responses(body);
  if (path.endsWith("/chat/completions")) return chat(body);
  if (path.includes("GenerateContent") || path.includes("generateContent")) return google(body);
  if (path.endsWith("/count_tokens")) return Response.json({ input_tokens: 5 });
  return Response.json({});
}

export function serveModels(tls: { key: string; cert: string }): void {
  Bun.serve({ port: 443, hostname: "127.0.0.1", idleTimeout: 255, tls: { key: readFileSync(tls.key), cert: readFileSync(tls.cert) }, fetch: answer });
  for (const port of [4912, 4913]) Bun.serve({ port, hostname: "0.0.0.0", idleTimeout: 255, fetch: answer });
}
