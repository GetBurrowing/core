/**
 * Burrow's conventions, loaded for every native agent whatever its owner
 * writes in CLAUDE.md (task 01a10322 stage 7, round 2).
 *
 * THE DEFECT. The owner edits an agent's work-dir CLAUDE.md in Agent files,
 * and that file is the agent's own. burrow-cli never overwrites an existing
 * CLAUDE.md: it writes its conventions to BURROW_CONVENTIONS.md instead, which
 * loads only if CLAUDE.md says `@BURROW_CONVENTIONS.md`. Core's seeded identity
 * file does not, and an owner who replaces it will not, so the agent never
 * read "Always respond in channel": it heard the mention and answered in its
 * own terminal (gate case 7008, measured: the same agent with the import line
 * replied in 10 s).
 *
 * THE FIX. The host writes the agent's USER memory, `~/.claude/CLAUDE.md`, on
 * every start. Claude Code loads it in every session in addition to the
 * project's CLAUDE.md, and the owner's editor cannot reach it: file keys are
 * relative to the work dir (files.ts), and `~` is refused. No import line is
 * involved, so nothing the owner deletes can unload it.
 *
 * CODEX (task 01a29f4c). Codex never reads `~/.claude/CLAUDE.md`. It reads the
 * `AGENTS.md` in its CODEX_HOME, which is `<work dir>/.codex` here
 * (codex_login.ts), and then the work dir's own `AGENTS.md`, the owner's.
 * Measured with codex-cli 0.162.0: the first is not subject to the 32 KiB at
 * which Codex cuts the second, `~/.codex/AGENTS.md` is not read, and a
 * conversation resumed after a restart gets the new text. So a Codex agent's
 * conventions go to {@link CODEX_CONVENTIONS}. That path is INSIDE the work dir,
 * where an owner can keep a file, so {@link writeCodexConventions} replaces only
 * a file the host wrote itself.
 *
 * ONE COPY OF THE PROSE. The text is burrow-cli's own `BURROW_CONVENTIONS`, read
 * from the pinned install (install-tools.sh puts burrow-cli's sources under
 * /usr/local/share/burrow/cli), not a second copy kept here. The image build
 * fails if that export cannot be loaded (Dockerfile). If it still cannot be
 * read at start, {@link FALLBACK} carries the one rule whose absence makes an
 * agent silent, and the host says so in its log.
 */
import { join } from "node:path";
import { codexHomeFor } from "./codex_login.ts";
import type { Runner } from "./exec.ts";
import type { AgentUser } from "./users.ts";

/** Where install-tools.sh installs burrow-cli's library (XDG_DATA_HOME=/usr/local/share; <data>/burrow/cli since 0.9.0). */
export const BURROW_CLI_LIB = "/usr/local/share/burrow/cli";

/** The agent's user-level memory file, relative to its home. */
export const USER_MEMORY = ".claude/CLAUDE.md";

/** The Codex agent's conventions, as a file key: relative to its work dir. */
export const CODEX_CONVENTIONS = ".codex/AGENTS.md";

/**
 * How every file of the host's begins. {@link writeCodexConventions} knows its
 * own file by these lines: with other words, the files agents have today would
 * be taken for their owners' and never be replaced again.
 */
export const OURS = [
  "# Burrow conventions",
  "",
  "Written by Burrow's agent host every time this agent starts; edits here do not last.",
].join("\n");

const header = (ownersFile: string): string =>
  [
    OURS,
    `Your owner's instructions for you are in ~/work/${ownersFile}, managed from Agent`,
    "Resources. These conventions apply whatever that file says.",
    "",
  ].join("\n");

export const HEADER = header("CLAUDE.md");
export const CODEX_HEADER = header("AGENTS.md");

/**
 * Used only when burrow-cli's text cannot be loaded. The one convention without
 * which a native agent fails silently: an answer that never reaches Burrow.
 */
export const FALLBACK = [
  "## Always respond in channel",
  "",
  "Every reply to a Burrow message goes into the Burrow channel with the `burrow_reply`",
  "tool (named `suite_reply` on a channel plugin older than 0.5.0), using the `space_id`",
  "from the inbound `<channel>` tag. A terminal-only answer is an answer nobody received.",
  "",
].join("\n");

/**
 * burrow-cli's `BURROW_CONVENTIONS`, or null when `lib` has no loadable
 * `src/claude_md.ts` exporting a non-empty string.
 */
export async function loadBurrowConventions(lib: string = BURROW_CLI_LIB): Promise<string | null> {
  try {
    const mod = (await import(join(lib, "src", "claude_md.ts"))) as { BURROW_CONVENTIONS?: unknown };
    const text = mod.BURROW_CONVENTIONS;
    return typeof text === "string" && text.trim() !== "" ? text : null;
  } catch {
    return null;
  }
}

function render(head: string, conventions: string | null): string {
  const body = conventions ?? FALLBACK;
  return `${head}\n${body.endsWith("\n") ? body : `${body}\n`}`;
}

/** The user memory file's content. Pure. */
export function renderUserMemory(conventions: string | null): string {
  return render(HEADER, conventions);
}

/** {@link CODEX_CONVENTIONS}' content. Pure. */
export function renderCodexConventions(conventions: string | null): string {
  return render(CODEX_HEADER, conventions);
}

/** The absolute path of `user`'s user memory file. */
export function userMemoryPath(user: AgentUser): string {
  return `${user.home}/${USER_MEMORY}`;
}

/**
 * Write the user memory file AS THE AGENT, through a temp file and a rename,
 * content on stdin. `~/.claude` is the agent's own directory, so the write is
 * the agent's: a symlink it planted there redirects only its own write.
 */
export async function writeUserMemory(runner: Runner, user: AgentUser, content: string): Promise<void> {
  const script =
    'set -e; umask 022; mkdir -p "$(dirname "$1")"; tmp="$1.tmp.$$"; cat > "$tmp"; chmod 0644 "$tmp"; mv -fT "$tmp" "$1"';
  const path = userMemoryPath(user);
  const r = await runner.run(["runuser", "-u", user.name, "--", "/bin/sh", "-c", script, "sh", path], { stdin: content });
  if (r.exitCode !== 0) throw new Error(`writing ${path} as ${user.name} failed: ${r.stderr.trim()}`);
}

/**
 * Arguments: the Codex home, {@link OURS}. Content on stdin. Prints "override"
 * when an AGENTS.override.md is there, and "kept" when AGENTS.md is not a file
 * of the host's (a symlink never is) and was left alone.
 *
 * The runner makes a missing Codex home 0700 (codex_login.ts), but this comes
 * first, and Codex's login is kept in there: so the same mode.
 */
const CODEX_WRITE = [
  "set -eu; umask 022",
  'home="$1"; ours="$2"; file="$home/AGENTS.md"',
  '[ -e "$home" ] || [ -L "$home" ] || mkdir -m 0700 -- "$home"',
  'if [ -e "$home/AGENTS.override.md" ] || [ -L "$home/AGENTS.override.md" ]; then echo override; fi',
  'if [ -e "$file" ] || [ -L "$file" ]; then',
  '  if [ -L "$file" ] || [ ! -f "$file" ] || [ "$(head -n 3 -- "$file")" != "$ours" ]; then echo kept; exit 0; fi',
  "fi",
  'tmp="$(mktemp -- "$home/.AGENTS.md.XXXXXX")"',
  "trap 'rm -f -- \"$tmp\"' EXIT",
  'cat > "$tmp"; chmod 0644 "$tmp"; mv -fT -- "$tmp" "$file"',
  "trap - EXIT",
].join("\n");

/**
 * Write {@link CODEX_CONVENTIONS} AS THE AGENT, unless the file there is not
 * the host's. An AGENTS.override.md is never touched; Codex reads it INSTEAD of
 * the file written here.
 */
export async function writeCodexConventions(
  runner: Runner,
  user: AgentUser,
  content: string,
): Promise<{ kept: boolean; overridden: boolean }> {
  const home = codexHomeFor(user.work);
  const r = await runner.run(["runuser", "-u", user.name, "--", "/bin/sh", "-c", CODEX_WRITE, "sh", home, OURS], { stdin: content });
  if (r.exitCode !== 0) throw new Error(`writing ${home}/AGENTS.md as ${user.name} failed: ${r.stderr.trim()}`);
  const said = r.stdout.split("\n");
  return { kept: said.includes("kept"), overridden: said.includes("override") };
}

/**
 * The reply tool's names, either of which proves the conventions carry the
 * reply rule: `burrow_reply` since burrow-cli 0.20.0 (channel plugin 0.5.0),
 * and `suite_reply`, its deprecated alias, which every earlier pin names.
 */
export const REPLY_TOOL_NAMES = ["burrow_reply", "suite_reply"] as const;

/** True when `text` names the reply tool under either name. Pure. */
export function carriesReplyRule(text: string): boolean {
  return REPLY_TOOL_NAMES.some((name) => text.includes(name));
}

/**
 * `bun run src/conventions.ts --check`: exit 1 unless burrow-cli's conventions
 * load and carry the reply rule. The image build runs it (Dockerfile), so a
 * burrow-cli re-pin that moves or renames the export fails the build instead
 * of shipping agents that fall back to {@link FALLBACK}.
 */
if (import.meta.main && process.argv.includes("--check")) {
  const text = await loadBurrowConventions();
  if (text === null || !carriesReplyRule(text)) {
    console.error(`conventions: could not load BURROW_CONVENTIONS from ${BURROW_CLI_LIB}/src/claude_md.ts`);
    process.exit(1);
  }
  console.error(`conventions: ${text.length} characters from ${BURROW_CLI_LIB}`);
}
