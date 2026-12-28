/**
 * The machine's Codex hook that runs after a shortening (core task 01a2adc3).
 *
 * MEASURED on codex-cli 0.162.0, with core's relay and a stand-in provider: a
 * SessionStart hook with matcher `compact` runs after every shortening, also in
 * the middle of a turn, and what it prints is a `developer` message in the very
 * next model call. In that call the person's messages are all there and none of
 * the agent's own calls, the replies among them; without the hook the same
 * message was answered again after each shortening.
 *
 * Why /etc/codex/hooks.json: Codex runs a hook of the system layer without
 * asking anyone to trust it, which nobody could do for an agent. A file of its
 * own, because /etc/codex/config.toml can be the owner's on a full_machine
 * host. An owner's own hooks.json is left alone: then Codex agents on that host
 * go without, and the log says so.
 *
 * The file is the same for every agent and for every other user of the machine,
 * so it names nobody: compact_hook.ts finds out who runs it, and prints nothing
 * when it isn't an agent. If the agent host is gone, the command does nothing.
 */
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { quoted } from "./compact_hook.ts";

export const CODEX_HOOKS_PATH = "/etc/codex/hooks.json";

/** How we know our own file again. */
const OURS = "Written by the Burrow agent host at every start (codex_hooks.ts). Changes are lost.";

/** The file's text. `script` is compact_hook.ts, `bun` the program that runs it. Pure. */
export function codexHooks(bun: string, script: string): string {
  const command = `[ ! -r ${quoted(script)} ] || exec ${quoted(bun)} run ${quoted(script)} '' '' codex-session-start`;
  // 0: Codex would move a text of more than 2,500 tokens to a file and show a part.
  const hook = { type: "command", command, timeout: 30, additionalContextLimit: 0 };
  return `${JSON.stringify({ description: OURS, hooks: { SessionStart: [{ matcher: "compact", hooks: [hook] }] } }, null, 2)}\n`;
}

export type CodexHooksOutcome = "written" | "kept" | "foreign";

/** Makes the file ours and current, unless it is somebody else's. */
export function reconcileCodexHooks(
  log: (line: string) => void,
  path: string = CODEX_HOOKS_PATH,
  text: string = codexHooks(process.execPath, join(import.meta.dir, "compact_hook.ts")),
): CodexHooksOutcome {
  if (existsSync(path)) {
    const now = readFileSync(path, "utf8");
    if (now === text) return "kept";
    if (!now.includes(OURS)) {
      log(`codex hooks: ${path} is not ours and stays as it is; a Codex agent whose history is shortened is not told what it already answered`);
      return "foreign";
    }
  }
  mkdirSync(dirname(path), { recursive: true, mode: 0o755 });
  writeFileSync(`${path}.tmp`, text, { mode: 0o644 });
  // Every agent's own user reads it, whatever the umask was.
  chmodSync(`${path}.tmp`, 0o644);
  renameSync(`${path}.tmp`, path);
  log(`codex hooks: wrote ${path}`);
  return "written";
}
