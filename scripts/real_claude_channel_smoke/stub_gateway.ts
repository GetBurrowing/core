/**
 * A stand-in for Burrow Cloud, for scripts/real-claude-channel-smoke.sh (core
 * task 01a290c5 stage 3). TEST RIG ONLY: it listens on 127.0.0.1 and never
 * calls out. Two faces:
 *
 *   Burrow Cloud's install link (Platform.Hosting.CloudLink's contract):
 *     GET  /api/installs/v1/link       -> credits on, gateway {base_url, token}
 *     POST /api/installs/v1/link/ack   -> 200
 *   The usage gateway core's LLM relay forwards to:
 *     GET  /api/gateway/v1/models
 *     POST /api/gateway/v1/anthropic/v1/messages/count_tokens
 *     POST /api/gateway/v1/anthropic/v1/messages   (streamed or not)
 *
 * The "model" is scripted, so the smoke needs no Anthropic key: when the last
 * user message carries a `<channel ...>` tag (a Burrow DM delivered over the
 * channel) and the request offers a `*burrow_reply` (or legacy `*suite_reply`)
 * tool, it answers with ONE tool_use of that tool, replying into the tag's
 * space with "smoke pong <nonce>". When the reply tool is DEFERRED (Claude
 * Code under ENABLE_TOOL_SEARCH, task 01a2951d: not in `tools`, its name only
 * in the request text) and `ToolSearch` is offered, it first calls ToolSearch
 * (`select:<name>` when the deferred name is in the request text, else the
 * keyword `burrow_reply`; 2.1.295 needed the keyword), then, on that search's
 * tool_result, calls
 * the now-loaded reply tool for the same tag. Any other request whose last user
 * message carries a tool_result ends the turn with text. Anything else (Claude Code's background
 * calls) gets a short text answer. Every answer carries usage, including
 * cache_read_input_tokens.
 *
 * LEDGER: one JSON line per gateway call in $STUB_LEDGER: path, status, model,
 * token counts, the request's anthropic-beta values, anthropic-version,
 * user-agent, which auth it carried (never the value), tool types and names,
 * how many tools are deferred (`defer_loading: true`), the body size in
 * bytes, the request's max_tokens, and the channel message ids the request carried. Never a key, never message
 * text. The smoke's `ledger.redacted.jsonl` is this, minus timestamps and ids.
 *
 * Env: STUB_PORT, STUB_LEDGER, STUB_LINK_TOKEN (the bearer the link must
 * present), STUB_GATEWAY_TOKEN (a per-run placeholder bgw_ the link hands
 * core), STUB_MODEL.
 */
import { appendFileSync } from "node:fs";

const port = Number(process.env.STUB_PORT ?? "0");
const ledger = process.env.STUB_LEDGER ?? "";
const linkToken = process.env.STUB_LINK_TOKEN ?? "";
const gatewayToken = process.env.STUB_GATEWAY_TOKEN ?? "";
const model = process.env.STUB_MODEL ?? "claude-sonnet-4-5";
if (!port || !ledger || !linkToken || !gatewayToken) {
  console.error("stub_gateway: STUB_PORT, STUB_LEDGER, STUB_LINK_TOKEN and STUB_GATEWAY_TOKEN are required");
  process.exit(2);
}

const base = `http://127.0.0.1:${port}`;
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

function authKind(req: Request): string {
  const auth = req.headers.get("authorization");
  if (auth === null) return "missing";
  if (auth === `Bearer ${gatewayToken}`) return "gateway_bearer";
  return "other";
}

function record(line: Record<string, unknown>): void {
  appendFileSync(ledger, `${JSON.stringify({ ts: new Date().toISOString(), ...line })}\n`);
}

type Block = { type?: string; text?: string; content?: unknown; tool_use_id?: string };
type Msg = { role?: string; content?: string | Block[] };
type Tool = { name?: string; type?: string; defer_loading?: boolean };

function textOf(content: Msg["content"]): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((b) => {
      if (typeof b?.text === "string") return b.text;
      if (b?.type === "tool_result") return textOf(b.content as Msg["content"]);
      return "";
    })
    .join("\n");
}

const CHANNEL_TAG = /<channel\b([^>]*\bsource="[^"]*"[^>]*)>([\s\S]*?)<\/channel>/g; // a real tag, not the system prompt naming `<channel>`
const attr = (attrs: string, name: string): string | null =>
  new RegExp(`\\b${name}="([^"]*)"`).exec(attrs)?.[1] ?? null;

interface Plan {
  kind: "tool_use" | "text";
  text?: string;
  tool?: { id: string; name: string; input: Record<string, unknown> };
  stop: "tool_use" | "end_turn";
}

const REPLY_NAME = [/burrow_reply$/, /suite_reply$/];
const SEARCH_ID = "toolu_smoke_search_";
const newId = (prefix: string) => `${prefix}${crypto.randomUUID().replace(/-/g, "")}`;

function replyPlan(tag: RegExpMatchArray, name: string): Plan {
  const spaceId = attr(tag[1], "space_id") ?? "";
  // The LAST nonce: after a restart the tag body can quote earlier messages first.
  const nonce = [...tag[2].matchAll(/SMOKE-[A-Za-z0-9]+/g)].pop()?.[0] ?? "no-nonce";
  return { kind: "tool_use", tool: { id: newId("toolu_smoke_"), name, input: { space_id: spaceId, content: `smoke pong ${nonce}` } }, stop: "tool_use" };
}

function plan(body: { messages?: Msg[]; tools?: Tool[] }): { plan: Plan; channelIds: string[]; toolResult?: { is_error: boolean; text: string } } {
  const messages = Array.isArray(body.messages) ? body.messages : [];
  const last = [...messages].reverse().find((m) => m?.role === "user");
  const lastText = textOf(last?.content);
  let channelIds = [...lastText.matchAll(CHANNEL_TAG)].map((m) => attr(m[1], "message_id")).filter((x): x is string => x !== null);
  const tools = Array.isArray(body.tools) ? body.tools : [];
  const findTool = (res: RegExp[]) => res.map((re) => tools.find((t) => typeof t?.name === "string" && re.test(t.name))).find((t) => t !== undefined);
  const reply = findTool(REPLY_NAME);

  const hasToolResult = Array.isArray(last?.content) && last!.content.some((b) => b?.type === "tool_result");
  if (hasToolResult) {
    const tr = (last!.content as (Block & { is_error?: boolean })[]).find((b) => b?.type === "tool_result")!;
    const toolResult = { is_error: tr.is_error === true, text: textOf(tr.content as Msg["content"]).slice(0, 300) };
    // Task 01a2951d: the answer to OUR ToolSearch call. With ENABLE_TOOL_SEARCH
    // the reply tool is deferred, so a real model first searches for it; once
    // Claude Code has loaded it, reply to the channel tag the search was for.
    if (typeof tr.tool_use_id === "string" && tr.tool_use_id.startsWith(SEARCH_ID) && reply?.name) {
      const earlier = messages.filter((m) => m?.role === "user").map((m) => textOf(m.content)).reverse().find((t) => [...t.matchAll(CHANNEL_TAG)].length > 0);
      const tags = earlier ? [...earlier.matchAll(CHANNEL_TAG)] : [];
      if (tags.length > 0) {
        const tag = tags[tags.length - 1];
        channelIds = [attr(tag[1], "message_id")].filter((x): x is string => x !== null);
        return { plan: replyPlan(tag, reply.name), channelIds, toolResult };
      }
    }
    return { plan: { kind: "text", text: "Replied over the channel.", stop: "end_turn" }, channelIds, toolResult };
  }

  const tags = [...lastText.matchAll(CHANNEL_TAG)];
  if (tags.length > 0 && reply?.name) {
    if (process.env.STUB_DEBUG === "1") for (const m of lastText.matchAll(/<channel[^\n]{0,200}/g)) console.error(`stub_gateway: debug ${m[0].replace(/[0-9a-f-]{36}/g, "<id>")}`);
    return { plan: replyPlan(tags[tags.length - 1], reply.name), channelIds };
  }
  // Task 01a2951d: the reply tool is deferred (not in `tools`), but Claude
  // Code's ToolSearch is: search for it by exact name, as a model would. The
  // deferred names reach the model as text in the request, so read it there.
  const search = tools.find((t) => t?.name === "ToolSearch");
  if (tags.length > 0 && search) {
    const text = JSON.stringify(body.messages ?? []) + JSON.stringify((body as { system?: unknown }).system ?? "");
    const name = /\b(mcp__[A-Za-z0-9_-]+__(?:burrow|suite)_reply)\b/.exec(text)?.[1];
    const query = name ? `select:${name}` : "burrow_reply";
    return { plan: { kind: "tool_use", tool: { id: newId(SEARCH_ID), name: "ToolSearch", input: { query, max_results: 5 } }, stop: "tool_use" }, channelIds };
  }
  return { plan: { kind: "text", text: "ok", stop: "end_turn" }, channelIds };
}

function usageFor(raw: string, out: number) {
  const total = Math.max(1, Math.ceil(raw.length / 4));
  const cacheRead = Math.floor(total / 2);
  return { input_tokens: total - cacheRead, output_tokens: out, cache_read_input_tokens: cacheRead, cache_creation_input_tokens: 0 };
}

function contentOf(p: Plan): Record<string, unknown>[] {
  if (p.kind === "tool_use") return [{ type: "tool_use", id: p.tool!.id, name: p.tool!.name, input: p.tool!.input }];
  return [{ type: "text", text: p.text }];
}

function sse(p: Plan, usage: ReturnType<typeof usageFor>, msgModel: string): string {
  const id = `msg_smoke_${crypto.randomUUID().replace(/-/g, "")}`;
  const ev = (name: string, data: unknown) => `event: ${name}\ndata: ${JSON.stringify(data)}\n\n`;
  let out = ev("message_start", {
    type: "message_start",
    message: { id, type: "message", role: "assistant", model: msgModel, content: [], stop_reason: null, stop_sequence: null, usage: { ...usage, output_tokens: 1 } },
  });
  if (p.kind === "tool_use") {
    out += ev("content_block_start", { type: "content_block_start", index: 0, content_block: { type: "tool_use", id: p.tool!.id, name: p.tool!.name, input: {} } });
    out += ev("content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "input_json_delta", partial_json: JSON.stringify(p.tool!.input) } });
  } else {
    out += ev("content_block_start", { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } });
    out += ev("content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: p.text } });
  }
  out += ev("content_block_stop", { type: "content_block_stop", index: 0 });
  out += ev("message_delta", { type: "message_delta", delta: { stop_reason: p.stop, stop_sequence: null }, usage: { output_tokens: usage.output_tokens } });
  out += ev("message_stop", { type: "message_stop" });
  return out;
}

// STUB_SHAPES=1 (diagnostic for the gateway allowlist): one line per
// /v1/messages body in <ledger>.shapes.jsonl with SHAPES ONLY: key names,
// thinking's keys and type, each distinct cache_control (values of type, ttl
// and scope only; other keys by name), context_management's key tree, and
// output_config's keys; thinking.display and output_config.effort as enums.
// Never content, text or keys.
const STANDARD_KEYS = new Set(["model", "messages", "max_tokens", "system", "tools", "tool_choice", "stream", "temperature", "top_p", "top_k", "stop_sequences", "metadata", "thinking", "service_tier"]);
function keyTree(v: unknown): unknown {
  if (Array.isArray(v)) return v.length === 0 ? [] : [keyTree(v[0])];
  if (v !== null && typeof v === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, x] of Object.entries(v as Record<string, unknown>)) out[k] = k === "type" && typeof x === "string" ? x : keyTree(x);
    return out;
  }
  return typeof v;
}
const enumOrNull = (v: unknown): string | null => (typeof v === "string" && /^[a-z_]{1,24}$/.test(v) ? v : null);
function shapes(body: Record<string, unknown>): Record<string, unknown> {
  const cache = new Map<string, Record<string, unknown>>();
  const walk = (v: unknown, where: string): void => {
    if (Array.isArray(v)) return v.forEach((x) => walk(x, where));
    if (v === null || typeof v !== "object") return;
    for (const [k, x] of Object.entries(v as Record<string, unknown>)) {
      if (k === "cache_control" && x !== null && typeof x === "object") {
        const o = x as Record<string, unknown>;
        const shape: Record<string, unknown> = { keys: Object.keys(o).sort() };
        for (const f of ["type", "ttl", "scope"]) if (f in o) shape[f] = o[f];
        const other = Object.keys(o).filter((f) => !["type", "ttl", "scope"].includes(f));
        if (other.length > 0) shape.other_keys = other;
        const id = JSON.stringify(shape);
        const seen = cache.get(id) ?? { ...shape, where: [] as string[] };
        if (!(seen.where as string[]).includes(where)) (seen.where as string[]).push(where);
        cache.set(id, seen);
      } else walk(x, where);
    }
  };
  for (const [k, v] of Object.entries(body)) walk(v, k);
  const thinking = body.thinking as Record<string, unknown> | undefined;
  return {
    top_level_keys: Object.keys(body).sort(),
    non_standard_top_level_keys: Object.keys(body).filter((k) => !STANDARD_KEYS.has(k)).sort(),
    // thinking.display and output_config.effort are short config enums (e.g. "summarized", "high"), kept as values; anything else non-string is dropped.
    thinking: thinking && typeof thinking === "object" ? { keys: Object.keys(thinking).sort(), type: thinking.type ?? null, display: enumOrNull(thinking.display) } : null,
    cache_control: [...cache.values()],
    context_management: "context_management" in body ? keyTree(body.context_management) : null,
    output_config: body.output_config && typeof body.output_config === "object" ? { keys: Object.keys(body.output_config as object).sort(), effort: enumOrNull((body.output_config as Record<string, unknown>).effort) } : null,
    metadata_keys: body.metadata && typeof body.metadata === "object" ? Object.keys(body.metadata as object).sort() : null,
    tools_count: Array.isArray(body.tools) ? body.tools.length : 0,
  };
}

function requestFacts(req: Request, body: Record<string, unknown>, raw: string) {
  const tools = Array.isArray(body.tools) ? (body.tools as Tool[]) : [];
  return {
    anthropic_beta: (req.headers.get("anthropic-beta") ?? "")
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s !== ""),
    anthropic_version: req.headers.get("anthropic-version"),
    user_agent: req.headers.get("user-agent"),
    auth: authKind(req),
    x_api_key_present: req.headers.get("x-api-key") !== null,
    tool_count: tools.length,
    // Task 01a2951d: tools Claude Code sends with `defer_loading: true` under
    // ENABLE_TOOL_SEARCH, and the request body's size in bytes.
    deferred_tool_count: tools.filter((t) => t?.defer_loading === true).length,
    body_bytes: Buffer.byteLength(raw),
    // Task 01a29bbf: what the usage gateway sizes a request's hold from.
    max_tokens: typeof body.max_tokens === "number" ? body.max_tokens : null,
    tool_types: [...new Set(tools.map((t) => (typeof t?.type === "string" ? t.type : "custom")))].sort(),
    tool_names: tools.map((t) => t?.name).filter((n): n is string => typeof n === "string").sort(),
    stream: body.stream === true,
    thinking: typeof body.thinking === "object" && body.thinking !== null ? (body.thinking as { type?: string }).type ?? "set" : null,
  };
}

const server = Bun.serve({
  hostname: "127.0.0.1",
  port,
  idleTimeout: 120,
  async fetch(req) {
    const url = new URL(req.url);
    const path = url.pathname;

    if (path === "/api/installs/v1/link" && req.method === "GET") {
      if (req.headers.get("authorization") !== `Bearer ${linkToken}`) return json({ error: "unauthorized" }, 401);
      console.error("stub_gateway: link polled");
      return json({
        agent_credits: true,
        support_credits: false,
        ai_usage_suspended: false,
        billing_mode: "prepaid",
        gateway: { base_url: `${base}/api/gateway/v1`, token: gatewayToken },
        rollup: null,
        system_mail: null,
      });
    }
    if (path === "/api/installs/v1/link/ack" && req.method === "POST") {
      if (req.headers.get("authorization") !== `Bearer ${linkToken}`) return json({ error: "unauthorized" }, 401);
      return json({ ok: true });
    }

    if (!path.startsWith("/api/gateway/v1/")) return json({ error: "not_found" }, 404);
    const auth = authKind(req);

    if (path === "/api/gateway/v1/models" && req.method === "GET") {
      record({ path, status: auth === "gateway_bearer" ? 200 : 401, auth });
      if (auth !== "gateway_bearer") return json({ error: { code: "invalid_gateway_token" } }, 401);
      return json({
        models: [
          {
            model,
            label: "Smoke model",
            good_for: "the real Claude Code smoke",
            is_default: true,
            wire: "anthropic_messages",
            price_per_million_micros: { input_token: 3_000_000, output_token: 15_000_000, cache_read_token: 300_000, cache_write_token: 3_750_000 },
            short_reply_charged_micros: 1_000,
          },
        ],
      });
    }
    if ((path === "/api/gateway/v1/usage" || path === "/api/gateway/v1/balance") && req.method === "GET") {
      return json({});
    }

    if (req.method !== "POST" || !path.startsWith("/api/gateway/v1/anthropic/v1/messages")) {
      record({ path, status: 404, auth });
      return json({ error: "not_found" }, 404);
    }

    const raw = await req.text();
    let body: Record<string, unknown> = {};
    try {
      body = JSON.parse(raw) as Record<string, unknown>;
    } catch {
      record({ path, status: 400, auth });
      return json({ type: "error", error: { type: "invalid_request_error", message: "bad json" } }, 400);
    }
    const facts = requestFacts(req, body, raw);
    const msgModel = typeof body.model === "string" ? body.model : model;

    if (auth !== "gateway_bearer") {
      record({ path, status: 401, model: msgModel, ...facts });
      return json({ error: { code: "invalid_gateway_token" } }, 401);
    }

    if (path.endsWith("/count_tokens")) {
      const n = Math.max(1, Math.ceil(raw.length / 4));
      record({ path, status: 200, model: msgModel, input_tokens: n, ...facts });
      return json({ input_tokens: n });
    }

    if (process.env.STUB_SHAPES === "1") appendFileSync(`${ledger}.shapes.jsonl`, `${JSON.stringify({ path, ...shapes(body) })}\n`);
    const { plan: p, channelIds, toolResult } = plan(body as { messages?: Msg[]; tools?: Tool[] });
    const usage = usageFor(raw, p.kind === "tool_use" ? 40 : 8);
    record({
      path,
      status: 200,
      model: msgModel,
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      cache_read_input_tokens: usage.cache_read_input_tokens,
      answer: p.kind,
      reply_tool: p.kind === "tool_use" ? p.tool!.name : null,
      reply_input: p.kind === "tool_use" ? p.tool!.input : null,
      channel_message_ids: channelIds,
      tool_result: toolResult ?? null,
      ...facts,
    });

    if (facts.stream) {
      return new Response(sse(p, usage, msgModel), {
        status: 200,
        headers: { "content-type": "text/event-stream", "cache-control": "no-cache" },
      });
    }
    return json({
      id: `msg_smoke_${crypto.randomUUID().replace(/-/g, "")}`,
      type: "message",
      role: "assistant",
      model: msgModel,
      content: contentOf(p),
      stop_reason: p.stop,
      stop_sequence: null,
      usage,
    });
  },
});

console.error(`stub_gateway: listening on ${server.url}`);
