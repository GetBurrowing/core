/**
 * Which model a hosted Claude Code agent starts on (core task 01a29a85).
 *
 * WHY A LAUNCH ARGUMENT. burrow-cli launches with `--continue`, and a resumed
 * session keeps the model it was on: measured on Claude Code 2.1.354, a
 * session begun on 2.1.295 with no model set still asked for claude-opus-5-5
 * after the upgrade. `--model default` moves it to the current default, and
 * also OVERRIDES a model the person saved with `/model`. So it is passed only
 * when nobody chose one. A saved choice is the `model` key of a Claude Code
 * settings file; `/model default` removes that key. A saved ALIAS (`opus`)
 * resumed with no argument also stays on the old model, and is passed on as
 * itself.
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

/** A saved value, as the log may show it. */
export function loggable(value: unknown): string {
  return typeof value === "string" && (ALIAS.test(value) || MODEL_ID.test(value)) ? value : "unrecognised value";
}

const FOLLOW: ModelChoice = { args: ["--model", "default"], log: "model: following the default" };

/**
 * The launch's model arguments. Pure. The rules, in order:
 *   a. ANTHROPIC_MODEL is set: none (a credits agent runs on the model it is sold);
 *   b. the first settings file that has a `model` decides: an alias is passed
 *      as itself, `default` is rule d, anything else is left alone;
 *   c. a file met on the way that cannot be read or parsed, or whose `model`
 *      is not a string: none. Unknown is treated as a choice, never overridden;
 *   d. otherwise `--model default`.
 */
export function modelArgs({ env, files }: ModelInputs): ModelChoice {
  if ((env.ANTHROPIC_MODEL ?? "") !== "") return { args: [], log: "model: set by ANTHROPIC_MODEL, left alone" };
  for (const file of files) {
    if (file.unreadable === true) return { args: [], log: `model: ${file.name} cannot be read, left alone` };
    if (file.text === null) continue;
    let doc: unknown;
    try {
      doc = JSON.parse(file.text);
    } catch {
      doc = null;
    }
    // The parse error is not logged: its message quotes the file.
    if (typeof doc !== "object" || doc === null || Array.isArray(doc)) return { args: [], log: `model: ${file.name} cannot be parsed, left alone` };
    if (!Object.hasOwn(doc, "model")) continue;
    const model = (doc as { model: unknown }).model;
    if (model === "default") return FOLLOW;
    if (typeof model === "string" && ALIAS.test(model)) {
      return { args: ["--model", model], log: `model: alias set in ${file.name}, passed at launch (${loggable(model)})` };
    }
    return { args: [], log: `model: set in ${file.name}, left alone (${loggable(model)})` };
  }
  return FOLLOW;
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
