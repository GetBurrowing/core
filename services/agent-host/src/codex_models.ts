/**
 * Codex's description of the models Burrow sells on credits (core task
 * 01a2ac68).
 *
 * THE DEFECT. Codex has a built-in list of models. For a model that is not in
 * it, it falls back to a general description: among other things it then sends
 * every tool with every request instead of loading them on demand. The pinned
 * 0.162.0 knows GPT-6 Luna, and not Sol, Terra and Astra below.
 *
 * THE FIX. The image carries a list with OpenAI's OWN entries for our models,
 * taken from Codex's source ({@link SOURCES}) and unchanged but for three
 * names of tools ({@link WITHOUT}), and an agent on
 * credits gets `model_catalog_json`, a documented key, in its `config.toml`.
 * It is never a `[model_providers.openai]` entry and never a retry key.
 *
 * ONLY ON CREDITS. The file REPLACES the built-in list, so an agent with its
 * own OpenAI login must not have it: the runner takes Burrow's lines out before
 * that agent's login.
 *
 * NEVER IN THE WAY. Codex refuses to start at all with a missing, broken or
 * empty file, `codex login` included, which would read as "the relay key was
 * not accepted". So {@link modelsFileProblem} looks at it before the login, and
 * without a good file the agent runs as it did before, with one log line.
 *
 * WEB SEARCH is off on credits, with or without the list: Codex sends a search to
 * `<openai_base_url>/alpha/search`, which core's relay does not have, and
 * describes the tool to the model all the same, in every request. When credits
 * can search, that line goes.
 *
 * THE BUILD. `bun run src/codex_models.ts --build <dir>` fetches the two source
 * files by commit, checks them and writes the list with OpenAI's licence and
 * notice (Dockerfile). full_machine copies the agent host's directory out of
 * the image, so it has them too and fetches nothing.
 */
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/** Where the image has the list, in both capability profiles. */
export const MODELS_FILE = "/opt/burrow/agent-host/codex-models/codex-models.json";

/**
 * openai/codex, Apache License 2.0. Both releases have the same LICENSE and
 * NOTICE, checked below.
 */
export const SOURCES = {
  "rust-v0.162.0": { commit: "c1382380de69521303b416720a52f42d51af6248", models: "943ca7fe1d19ed019054158303f0dbbd80b3bef43b3aa425a71aa7cb3fb52c2b" },
  "rust-v0.180.0": { commit: "cc8ab2ea5654c15673ca3095fee461c88429a0c3", models: "46a084eb29fd60c0c70794695f30cf0a427f02622e5c5888001bd010de64d8cb" },
} as const;
const LICENSE_SHA = "d17f227e4df5da1600391338865ce0f3055211760a36688f816941d58232d8dc";
const NOTICE_SHA = "9d71575ecfd9a843fc1677b0efb08053c6ba9fd686a0de1a6f5382fd3c220915";
/** The list the build must arrive at. */
const MODELS_FILE_SHA = "e9e6471fe8ed867706f10336bb565086c27fb3f0c66648f672cf99dfb261075e";

/**
 * Every GPT model on sale on credits, and the Codex release its entry is from.
 * A model added to the offer is added here, or its agents run without an entry
 * and their log says so at every start.
 */
export const MODELS: Record<string, keyof typeof SOURCES> = {
  "gpt-6-luna": "rust-v0.162.0",
  "gpt-6.2-sol": "rust-v0.180.0",
  "gpt-6.1-terra": "rust-v0.180.0",
  "gpt-6.3-astra": "rust-v0.180.0",
};

/**
 * The Codex release whose built-in list {@link MODELS} was compared with. A
 * test holds it against CODEX_VERSION: a newer Codex may know a model itself,
 * with better values than the entry here, which would replace them unseen.
 */
export const COMPARED_WITH = "0.162.0";

/**
 * What the entries would change and Burrow does not want changed.
 *
 * Effort: Codex takes the entry's (`low` for Sol, Terra and Astra) when none is
 * configured. Without an entry it sent none, and then OpenAI's API uses
 * `medium` (its reasoning guide: "When you omit effort in either API, the model
 * defaults to `medium`"; Terra's page says the same). Luna's entry has `medium`.
 *
 * Window: 272,000 tokens, what Codex assumes for a model it doesn't know. This
 * is DELIBERATELY not OpenAI's entry (500,000 for Sol and Terra): above 272,000
 * input tokens OpenAI charges double for input and one and a half times for
 * output, for the whole request. Codex shortens a conversation at 90% of it. A
 * later, lower limit for shortening the history belongs here too.
 */
export const EFFORT = "medium";
export const CONTEXT_WINDOW = 272_000;

/** Why the list at `path` can't be used for `model`, or null when it can. */
export function modelsFileProblem(model: string, path: string = MODELS_FILE): string | null {
  let models: unknown;
  try {
    models = (JSON.parse(readFileSync(path, "utf8")) as { models?: unknown } | null)?.models;
  } catch (e) {
    return (e as NodeJS.ErrnoException).code === undefined ? "it is not JSON" : `it can't be read (${(e as NodeJS.ErrnoException).code})`;
  }
  if (!Array.isArray(models) || models.length === 0) return "it lists no models";
  if (!models.some((m) => (m as { slug?: unknown } | null)?.slug === model)) return `it has no entry for ${model}`;
  return null;
}

/**
 * What is taken out of the entries: Codex's own tools for a message or a question
 * to its user. They name no chat, so what is sent that way reaches nobody in Burrow
 * while the agent believes it has spoken. No setting of 0.162.0 switches them off:
 * the feature flag for the second only adds it for models without it. The third is
 * an older name, which Luna's and Terra's entries have; Codex offers the first for it.
 *
 * `request_user_input` stays. It is not from the entries, and it sends nothing: it
 * works in Plan mode only, which Burrow never uses, and tells the model so.
 */
export const WITHOUT: readonly string[] = ["request_user_input_async", "send_message_to_user_async", "send_user_message_async"];

/** At the end of the lines an owner may also write: this one is Burrow's. */
const MARK = "# set by Burrow while on credits";
const TABLE = /^\s*\[/;
const line = (key: string) => new RegExp(`^\\s*(?:${key}|"${key}"|'${key}')\\s*=\\s*(.*?)\\s*$`);
const CATALOG = line("model_catalog_json");
const EFFORT_LINE = line("model_reasoning_effort");
const WINDOW_LINE = line("model_context_window");
const SEARCH_LINE = line("web_search");

export type OnCredits = { list: string | null } | null;

/**
 * `text`, a config.toml, with Burrow's lines for an agent on credits, and for
 * `list` unless that is null (no good file); with null, without any of them.
 * `burrows` is where the list would be. Only lines before the first table count.
 *
 * An effort of the owner's wins. So does a window of the owner's up to
 * {@link CONTEXT_WINDOW}; a larger one is replaced, as Codex cut it to that
 * before. A `web_search` of the owner's is replaced: it can't work on credits.
 */
export function setCreditsLines(text: string, credits: OnCredits, burrows: string = credits?.list ?? MODELS_FILE): string {
  const path = credits?.list ?? null;
  const lines = text === "" ? [] : text.replace(/\n$/, "").split("\n");
  const table = lines.findIndex((l) => TABLE.test(l));
  const top = table === -1 ? lines : lines.slice(0, table);
  const rest = table === -1 ? [] : lines.slice(table);
  const kept = top.filter((l) => {
    if (l.trimEnd().endsWith(MARK) || (credits !== null && SEARCH_LINE.test(l))) return false;
    const catalog = CATALOG.exec(l);
    if (catalog) return path === null && !catalog[1]!.includes(burrows);
    const window = path === null ? null : WINDOW_LINE.exec(l);
    return !window || Number.parseInt(window[1]!.replaceAll("_", ""), 10) <= CONTEXT_WINDOW;
  });
  if (credits === null && kept.length === top.length) return text;
  const ours: string[] = [];
  if (path !== null) {
    ours.push(`model_catalog_json = ${JSON.stringify(path)}`);
    if (!kept.some((l) => EFFORT_LINE.test(l))) ours.push(`model_reasoning_effort = ${JSON.stringify(EFFORT)} ${MARK}`);
    if (!kept.some((l) => WINDOW_LINE.test(l))) ours.push(`model_context_window = ${CONTEXT_WINDOW} ${MARK}`);
  }
  if (credits !== null) ours.push(`web_search = "disabled" ${MARK}`);
  return [...ours, ...kept, ...rest].map((l) => `${l}\n`).join("");
}

/** Codex sends no analytics to OpenAI (core task 01a2ad90); by itself it does with a person's own login. */
export const NO_ANALYTICS = "analytics.enabled = false # set by Burrow";
const ANALYTICS_TABLE = /^\s*\[\s*(?:analytics|"analytics"|'analytics')\s*[.\]]/;
const ANALYTICS_KEY = /^\s*(?:analytics|"analytics"|'analytics')\s*[.=]/;

/**
 * `text`, a config.toml, with {@link NO_ANALYTICS}, or without it when the owner has an
 * `analytics` entry of any shape: that one counts, and a second one would keep Codex
 * from starting.
 */
export function setNoAnalytics(text: string): string {
  const lines = text.split("\n");
  const table = lines.findIndex((l) => TABLE.test(l));
  const top = table === -1 ? lines : lines.slice(0, table);
  const others = top.filter((l) => l.trimEnd() !== NO_ANALYTICS);
  if (others.some((l) => ANALYTICS_KEY.test(l)) || lines.some((l) => ANALYTICS_TABLE.test(l))) {
    return [...others, ...lines.slice(top.length)].join("\n");
  }
  return others.length < top.length ? text : `${NO_ANALYTICS}\n${text}`;
}

/**
 * {@link setCreditsLines} and {@link setNoAnalytics} on `$CODEX_HOME/config.toml`, before
 * Codex runs, on credits or not; a file that needs no change is not written.
 */
export function writeCreditsLines(codexHome: string, credits: OnCredits, burrows?: string): void {
  const config = join(codexHome, "config.toml");
  const before = existsSync(config) ? readFileSync(config, "utf8") : "";
  const after = setCreditsLines(setNoAnalytics(before), credits, burrows);
  if (after === before) return;
  mkdirSync(codexHome, { recursive: true, mode: 0o700 });
  const tmp = `${config}.tmp.${process.pid}`;
  writeFileSync(tmp, after, { mode: 0o600 });
  renameSync(tmp, config);
}

/**
 * `run` for `burrow codex` on credits, with the configured effort, if there is one, as
 * an argument too. A conversation from before the list has no effort of its own
 * saved, and Codex then takes the ENTRY's (`low`) when it goes on, not config.toml's:
 * measured. burrow-cli sends `--effort` with every conversation it starts or resumes.
 */
export function withEffort<T>(run: (argv: string[]) => T, codexHome: string): (argv: string[]) => T {
  const config = join(codexHome, "config.toml");
  const lines = existsSync(config) ? readFileSync(config, "utf8").split("\n") : [];
  const table = lines.findIndex((l) => TABLE.test(l));
  const top = table === -1 ? lines : lines.slice(0, table);
  const effort = top.map((l) => /^["']([a-z]+)["']/.exec(EFFORT_LINE.exec(l)?.[1] ?? "")?.[1]).find((e) => e !== undefined);
  return effort === undefined ? run : (argv) => run([...argv, "--effort", effort]);
}

type Release = keyof typeof SOURCES;

/** The list from the two source files: the entries, without {@link WITHOUT}, in {@link MODELS}' order. */
export function assembleModels(sources: Record<Release, string>): string {
  const models = Object.entries(MODELS).map(([slug, release]) => {
    const entry = (JSON.parse(sources[release]) as { models: { slug: string; experimental_supported_tools?: string[] }[] }).models.find((m) => m.slug === slug);
    if (entry === undefined) throw new Error(`${release} has no ${slug}`);
    const tools = entry.experimental_supported_tools;
    return tools === undefined ? entry : { ...entry, experimental_supported_tools: tools.filter((t) => !WITHOUT.includes(t)) };
  });
  return JSON.stringify({ models });
}

function checked(what: string, text: string, want: string): string {
  const have = createHash("sha256").update(text).digest("hex");
  if (have !== want) throw new Error(`${what} has sha256 ${have}, not ${want}`);
  return text;
}

async function fetched(commit: string, path: string, want: string): Promise<string> {
  const url = `https://raw.githubusercontent.com/openai/codex/${commit}/${path}`;
  for (let attempt = 1; ; attempt++) {
    try {
      const r = await fetch(url, { signal: AbortSignal.timeout(60_000) });
      if (!r.ok) throw new Error(`${url} answered ${r.status}`);
      return checked(url, await r.text(), want);
    } catch (e) {
      if (attempt === 4) throw e;
      await new Promise((r) => setTimeout(r, attempt * 5_000));
    }
  }
}

async function build(dir: string): Promise<void> {
  const text = {} as Record<Release, string>;
  let licence = "";
  let notice = "";
  for (const [release, { commit, models }] of Object.entries(SOURCES) as [Release, (typeof SOURCES)[Release]][]) {
    text[release] = await fetched(commit, "codex-rs/models-manager/models.json", models);
    licence = await fetched(commit, "LICENSE", LICENSE_SHA);
    notice = await fetched(commit, "NOTICE", NOTICE_SHA);
  }
  const from = Object.entries(MODELS).map(([slug, release]) => `  ${slug}: ${release} (commit ${SOURCES[release].commit})`);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "codex-models.json"), checked("the assembled list", assembleModels(text), MODELS_FILE_SHA));
  writeFileSync(join(dir, "LICENSE"), licence);
  writeFileSync(join(dir, "NOTICE"), notice);
  writeFileSync(
    join(dir, "SOURCE"),
    `codex-models.json: entries of codex-rs/models-manager/models.json of https://github.com/openai/codex,\nCopyright 2025 OpenAI, Apache License 2.0 (LICENSE, NOTICE).\nCHANGED by Burrow: these entries only, and these names are taken out of their\nexperimental_supported_tools: ${WITHOUT.join(", ")}.\nEverything else is as OpenAI published it.\n${from.join("\n")}\n`,
  );
  console.error(`codex-models: ${Object.keys(MODELS).join(", ")} in ${dir}`);
}

if (import.meta.main && process.argv[2] === "--build" && process.argv[3] !== undefined) await build(process.argv[3]);
