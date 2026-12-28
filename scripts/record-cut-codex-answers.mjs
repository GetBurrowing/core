#!/usr/bin/env node
// record-cut-codex-answers.mjs: how the real provider ends an answer that is cut at
// the output limit, and what it accepts afterwards (task 01a2ad97-697c). Manual, never
// in CI. IT COSTS MONEY: 9 small calls, see the estimate it prints first.
//
//   OPENAI_API_KEY=... node scripts/record-cut-codex-answers.mjs --yes [--model M]
//       [--base-url URL] [--out DIR] [--prices INPUT,OUTPUT]
//
//   --yes        make the calls; without it only the estimate is printed
//   --model      default gpt-6-luna
//   --base-url   default https://api.openai.com/v1
//   --prices     dollars per million tokens, for the estimate; default 0.1,0.5
//   --out        where the recordings go; default ./cut-codex-answers
//
// THE CALLS. A small limit cuts an answer in a text, in a tool call and in the
// thinking. After each, one ordinary message is sent twice: with the conversation as
// core leaves it (`core`), and with the reasoning core takes out (`lost`). The API
// keeps nothing (`store: false`), as for Codex.
//
// WHAT TO READ in the summary:
//   * does a cut item get `output_item.done`, and with which status? Core knows a half
//     tool call by a status other than `completed` or by arguments that are no whole
//     JSON (Platform.Hosting.CodexAnswer). "TAKEN FOR WHOLE" is a stop;
//   * every `core` message must be answered with 200. A 400 there is a stop;
//   * a 400 for `lost` shows that taking the reasoning out is needed; a 200, that it
//     does no harm.
//
// The key goes into the authorization header and nowhere else. The recordings hold no
// ids of the account; ids of answers are numbered and encrypted reasoning is cut short.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const args = process.argv.slice(2);
const option = (name, fallback) => (args.includes(name) ? args[args.indexOf(name) + 1] : fallback);
const model = option("--model", "gpt-6-luna");
const base = option("--base-url", "https://api.openai.com/v1").replace(/\/+$/, "");
const out = option("--out", "cut-codex-answers");
const [priceIn, priceOut] = option("--prices", "0.1,0.5").split(",").map(Number);

const NOTE =
  "My last answer was cut off at the output limit, so I stopped here. I will not send the same long call again. " +
  "Long content goes in several smaller parts, one call each.";
const TOOL = {
  type: "function",
  name: "exec_command",
  description: "Runs a command in a shell.",
  parameters: { type: "object", properties: { cmd: { type: "string" } }, required: ["cmd"], additionalProperties: false },
  strict: false,
};
const user = (text) => ({ type: "message", role: "user", content: [{ type: "input_text", text }] });
const note = { type: "message", role: "assistant", content: [{ type: "output_text", text: NOTE, annotations: [] }] };
const CUTS = {
  text: { limit: 200, effort: "low", ask: "Write 600 words about the history of bridges. Start at once." },
  tool: { limit: 200, effort: "low", choice: "required", ask: "Call exec_command once, with one echo command that prints a 600 word text about bridges." },
  thinking: { limit: 64, effort: "high", ask: "How many primes below 2000 are the sum of two squares and also of three cubes? Work it out carefully." },
};
const AFTER_LIMIT = 1_000;

const calls = Object.keys(CUTS).length;
const most = Object.values(CUTS).reduce((sum, c) => sum + c.limit, 0) + calls * 2 * AFTER_LIMIT;
const input = calls * 3 * 600;
const cost = (input * priceIn + most * priceOut) / 1e6;
console.log(`${calls * 3} calls of ${model}: at most ${input} tokens in and ${most} out, about $${cost.toFixed(4)} at $${priceIn} and $${priceOut} per million`);
if (!args.includes("--yes")) process.exit(0);
const key = process.env.OPENAI_API_KEY;
if (!key) {
  console.error("OPENAI_API_KEY is not set");
  process.exit(2);
}
mkdirSync(out, { recursive: true });

// Numbered ids, and only the start of what is encrypted.
const names = new Map();
const clean = (text) =>
  text
    .replace(/\b(resp|rs|msg|fc|call|req)_[A-Za-z0-9_-]{8,}/g, (id, kind) => names.get(id) ?? names.set(id, `${kind}_${names.size + 1}`).get(id))
    .replace(/("encrypted_content":\s*")([^"]{12})[^"]*"/g, '$1$2..."')
    .replace(/("(?:safety_identifier|prompt_cache_key|organization|user)":\s*)"[^"]*"/g, '$1"removed"');

async function call(name, body) {
  const response = await fetch(`${base}/responses`, {
    method: "POST",
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
    body: JSON.stringify({ model, store: false, stream: true, include: ["reasoning.encrypted_content"], tools: [TOOL], ...body }),
    signal: AbortSignal.timeout(120_000),
  });
  const raw = await response.text();
  writeFileSync(join(out, `${name}.${response.ok ? "sse" : "json"}`), clean(raw));
  const events = raw
    .split(/\r?\n/)
    .filter((line) => line.startsWith("data: {"))
    .map((line) => JSON.parse(line.slice(6)));
  return { status: response.status, raw, events };
}

const valid = (json) => {
  try {
    JSON.parse(json);
    return true;
  } catch {
    return false;
  }
};
let stop = false;
const usage = { in: 0, out: 0 };
const count = (r) => {
  const u = r.events.at(-1)?.response?.usage;
  usage.in += u?.input_tokens ?? 0;
  usage.out += u?.output_tokens ?? 0;
};

for (const [name, cut] of Object.entries(CUTS)) {
  const first = await call(`${name}-cut`, {
    input: [user(cut.ask)],
    max_output_tokens: cut.limit,
    reasoning: { effort: cut.effort },
    ...(cut.choice ? { tool_choice: cut.choice } : {}),
  });
  count(first);
  const last = first.events.at(-1);
  console.log(`\n${name}: HTTP ${first.status}, ends with ${last?.type ?? "nothing"}, reason ${last?.response?.incomplete_details?.reason ?? "none"}`);
  if (first.status !== 200) {
    console.log(`  ${clean(first.raw).slice(0, 300)}`);
    stop = true;
    continue;
  }
  if (last?.type !== "response.incomplete") console.log("  NOT CUT: this one shows nothing; run it again with another model");
  const done = first.events.filter((e) => e.type === "response.output_item.done").map((e) => e.item);
  const added = first.events.filter((e) => e.type === "response.output_item.added").length;
  console.log(`  items begun ${added}, finished ${done.length}: ${done.map((i) => `${i.type} (${i.status ?? "no status"})`).join(", ") || "none"}`);
  console.log(`  the last events: ${first.events.slice(-4).map((e) => e.type).join(", ")}`);
  for (const item of done.filter((i) => i.type === "function_call")) {
    // As core judges it: by the status, and by arguments that are no whole JSON.
    const half = (item.status ?? "completed") !== "completed" || !valid(item.arguments);
    console.log(`  the tool call: status ${item.status ?? "none"}, arguments ${valid(item.arguments) ? "whole" : "half"}`);
    if (!half && item === done.at(-1)) {
      console.log("  TAKEN FOR WHOLE: core would hand this call on. Look at the recording: was it cut?");
      stop = true;
    }
  }
  // As core leaves it: no half call, and no reasoning that only the note follows.
  const lost = done.filter((i) => i.type !== "function_call");
  const core = lost.some((i) => i.type === "message") ? lost : [];
  for (const [form, kept] of [["core", core], ["lost", lost]]) {
    const next = await call(`${name}-next-${form}`, {
      input: [user(cut.ask), ...kept, note, user("Thanks. Just say the word fine.")],
      max_output_tokens: AFTER_LIMIT,
      reasoning: { effort: "low" },
    });
    count(next);
    const why = next.status === 200 ? next.events.at(-1)?.type : clean(next.raw).replace(/\s+/g, " ").slice(0, 300);
    console.log(`  the next message, ${form} (${[...kept.map((i) => i.type), "note"].join(", ")}): HTTP ${next.status}, ${why}`);
    if (form === "core" && next.status !== 200) stop = true;
  }
}
console.log(`\nused ${usage.in} tokens in and ${usage.out} out, about $${((usage.in * priceIn + usage.out * priceOut) / 1e6).toFixed(4)}`);
console.log(`recordings: ${out}`);
console.log(stop ? "RESULT: STOP, see above" : "RESULT: OK");
process.exit(stop ? 1 : 0);
