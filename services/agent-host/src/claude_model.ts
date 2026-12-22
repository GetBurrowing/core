/**
 * Which model a hosted Claude Code agent starts on (core task 01a29a85).
 *
 * WHY A LAUNCH ARGUMENT. burrow-cli launches with `--continue`, and a resumed
 * session keeps the model it was on: measured on Claude Code 2.1.354, a
 * session begun on 2.1.295 with no model set still asked for claude-opus-5-5
 * after the upgrade. `--model default` moves it to the current default, and
 * also OVERRIDES a model the person saved with `/model`. So it is passed only
 * when nobody chose one. A saved choice is the `model` key of a Claude Code
 * settings file (`/model default` removes that key), or ANTHROPIC_MODEL in
 * such a file's `env` block. A saved ALIAS (`opus`)
 * resumed with no argument also stays on the old model, and is passed on as
 * itself.
 *
 * A FULL MODEL ID IS PASSED TOO. A conversation resumes on the model of its
 * last turn, so a choice nobody has used yet (`/model X` and then a restart,
 * or a project file written after the conversation began) is ignored without
 * the argument. Measured on 2.1.354 (2.1.295 does the same): with `--model X`
 * the next request names X, and no settings file changes. Only an id in
 * {@link KNOWN_MODELS} is passed: with an unknown or retired one a resumed
 * agent that was answering on its last model fails every turn instead.
 *
 * Read at every start, so the next change of default reaches agents too.
 * Nothing here writes a settings file.
 *
 * KNOWN LIMIT. A model picked for one session only, without saving it, leaves
 * nothing to read: the agent is back on the default at its next restart.
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";

/** One settings file, as found. `name` is what the log calls it. */
export interface SettingsFile {
  name: string;
  /** The file's text, null when there is no such file. */
  text: string | null;
  /** True when the file is there but could not be read. */
  unreadable?: boolean;
}

export interface ModelInputs {
  env: Record<string, string | undefined>;
  /** In Claude Code's precedence order, highest first ({@link readSettingsFiles}). */
  files: SettingsFile[];
}

export interface ModelChoice {
  /** Appended to the launch, after `--remote-terminal`. */
  args: string[];
  /** The one line logged: the rule, the file, and a model name; never other file content. */
  log: string;
}

/** Model names that follow a family (or the plan) instead of naming one release. */
const ALIAS = /^(?:opus|sonnet|haiku|fable|opusplan)(?:\[1m\])?$/;

/**
 * A plain Claude model id. Strict, because it decides what may be LOGGED: a
 * value that is not one of these is never printed. It decides nothing else.
 */
const MODEL_ID = /^claude-(?:\d{1,2}-){0,2}(?:opus|sonnet|haiku|fable)(?:-\d{1,2}){0,2}(?:-\d{8})?(?:\[1m\])?$/;

/** The Claude Code version {@link KNOWN_MODELS} was read from. A test fails when versions.env moves on. */
export const KNOWN_MODELS_VERSION = "2.1.354";

/**
 * The model ids that version knows and does not call retired, retiring or
 * renamed. Each was started with `--model` on the real CLI, which asked for
 * exactly that id and left settings.json as it was. Left out: Opus 4 and 4.1
 * (Claude Code rewrites the saved id to `opus`), Sonnet 4.5 and older
 * (retired) and Opus 4.5 (retires on 22 January 2027).
 */
export const KNOWN_MODELS: ReadonlySet<string> = new Set([
  "claude-opus-4-6",
  "claude-opus-4-7",
  "claude-opus-4-8",
  "claude-opus-5",
  "claude-opus-5-5",
  "claude-opus-5-6",
  "claude-sonnet-4-6",
  "claude-sonnet-5",
  "claude-sonnet-5-5",
  "claude-sonnet-5-6",
  "claude-haiku-4-5",
  "claude-haiku-4-5-20251001",
  "claude-haiku-5-5",
  "claude-fable-5",
  "claude-fable-5-1",
  "claude-fable-5-2",
]);

/** May this saved value go on the command line? Exact names only, so no other text from a file ever does. */
function passable(value: string): boolean {
  return ALIAS.test(value) || KNOWN_MODELS.has(value.replace(/\[1m\]$/, ""));
}

/** A saved value, as the log may show it. */
export function loggable(value: unknown): string {
  return typeof value === "string" && (ALIAS.test(value) || MODEL_ID.test(value)) ? value : "unrecognised value";
}

const FOLLOW: ModelChoice = { args: ["--model", "default"], log: "model: following the default" };

/** A file's settings object, or null when its text is not one. The parse error is dropped: it quotes the file. */
function parse(text: string): Record<string, unknown> | null {
  try {
    const doc: unknown = JSON.parse(text);
    return isObject(doc) ? doc : null;
  } catch {
    return null;
  }
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/**
 * What a file's `env` block says about the model: null for nothing, else the
 * value (undefined when the block itself is not an object). No other key of
 * the block is looked at: it can hold secrets.
 */
function envModel(doc: Record<string, unknown>): { value: unknown } | null {
  if (!Object.hasOwn(doc, "env")) return null;
  if (!isObject(doc.env)) return { value: undefined };
  if (!Object.hasOwn(doc.env, "ANTHROPIC_MODEL") || doc.env.ANTHROPIC_MODEL === "") return null;
  return { value: doc.env.ANTHROPIC_MODEL };
}

/**
 * The launch's model arguments. Pure. The rules, in order:
 *   a. ANTHROPIC_MODEL is set: none (a credits agent runs on the model it is sold);
 *   b. ANTHROPIC_MODEL is set in the `env` block of ANY settings file: none.
 *      Measured on 2.1.354, new and resumed: it beats a saved `model` in every
 *      file, higher ones included, and `--model` beats it, so an alias saved
 *      beside it must not be passed. An `env` that is not an object, or a value
 *      that is not a string, is unknown and treated as a choice;
 *   c. the first settings file that has a `model` decides: an alias or a known
 *      model id is passed as itself, `default` is rule e, anything else is
 *      not passed;
 *   d. a file that cannot be read or parsed: none, whichever file it is, since
 *      it could hold either choice. Unknown is never overridden;
 *   e. otherwise `--model default`.
 */
export function modelArgs({ env, files }: ModelInputs): ModelChoice {
  if ((env.ANTHROPIC_MODEL ?? "") !== "") return { args: [], log: "model: set by ANTHROPIC_MODEL, left alone" };
  const docs: { name: string; doc: Record<string, unknown> }[] = [];
  let unknown: ModelChoice | null = null;
  for (const { name, text, unreadable } of files) {
    if (unreadable === true) {
      unknown ??= { args: [], log: `model: ${name} cannot be read, left alone` };
    } else if (text !== null) {
      const doc = parse(text);
      if (doc !== null) docs.push({ name, doc });
      else unknown ??= { args: [], log: `model: ${name} cannot be parsed, left alone` };
    }
  }
  for (const { name, doc } of docs) {
    const set = envModel(doc);
    if (set !== null) return { args: [], log: `model: set in the env block of ${name}, left alone (${loggable(set.value)})` };
  }
  const saved = docs.find(({ doc }) => Object.hasOwn(doc, "model"));
  const model = saved?.doc.model;
  if (saved === undefined || model === "default") return unknown ?? FOLLOW;
  // Not passed: Claude Code decides, and a resumed conversation may stay on its last model.
  if (typeof model !== "string" || !passable(model)) {
    return { args: [], log: `model: set in ${saved.name}, not one this host passes, left alone (${loggable(model)})` };
  }
  const how = ALIAS.test(model) ? `alias set in ${saved.name}, passed at launch` : `set in ${saved.name} and passed at launch, left alone`;
  return unknown ?? { args: ["--model", model], log: `model: ${how} (${loggable(model)})` };
}

export const MANAGED_SETTINGS = "/etc/claude-code/managed-settings.json";

/** Claude Code's settings files for this agent, highest precedence first. Never throws. */
export function readSettingsFiles(home: string, workDir: string, read: (path: string) => string = (p) => readFileSync(p, "utf8")): SettingsFile[] {
  const paths: [name: string, path: string][] = [
    [MANAGED_SETTINGS, MANAGED_SETTINGS],
    ["<work dir>/.claude/settings.local.json", join(workDir, ".claude", "settings.local.json")],
    ["<work dir>/.claude/settings.json", join(workDir, ".claude", "settings.json")],
    ["~/.claude/settings.json", join(home, ".claude", "settings.json")],
  ];
  return paths.map(([name, path]) => {
    try {
      return { name, text: read(path) };
    } catch (error) {
      const code = (error as { code?: string }).code;
      // ENOENT, or a parent that is not a folder: there is no such file.
      if (code === "ENOENT" || code === "ENOTDIR") return { name, text: null };
      return { name, text: null, unreadable: true };
    }
  });
}
