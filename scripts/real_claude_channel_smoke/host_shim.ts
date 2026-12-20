/**
 * The agent host's start, on a Mac, for scripts/real-claude-channel-smoke.sh
 * (core task 01a290c5 stage 3). TEST RIG ONLY.
 *
 * It does what services/agent-host does with an `agent.start`, using the agent
 * host's OWN functions (imported read-only from services/agent-host/src, so a
 * change there changes the smoke): the env file (`renderEnvFile`), burrow-cli's
 * connection record and credentials (`renderAgentRecord`, `connectionKey`,
 * `burrowAgentsDir`), the runtime-token refresh in ~/.claude.json
 * (`refreshedClaudeJson`), and then the unit's process: the agent host's real
 * runner (`src/runner.ts`) with the unit's environment (units.ts) plus the
 * env file, in the work dir. Not systemd and not a separate uid: on the Mac
 * the agent is this user with a scratch HOME.
 *
 *   bun host_shim.ts prepare <start.json> <home> <work> <envfile> [<seed 0|1>]
 *       writes the files above and DELETES <start.json> (it holds the key and
 *       the runtime token). Prints nothing secret.
 *   bun host_shim.ts launch <envfile> <home> <work> <tmux_tmpdir> <path> <log> <pidfile>
 *       starts the runner detached, its output in <log>, its pid in <pidfile>.
 *   bun host_shim.ts names <envfile>
 *       prints the env file's variable NAMES, one per line. Never a value.
 *   bun host_shim.ts redact <file>
 *       prints <file> through the agent host's pane redactor (src/pane.ts).
 */
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";

const HOST = resolve(import.meta.dir, "../../services/agent-host/src");
const { renderEnvFile, renderAgentRecord, burrowAgentsDir, refreshedClaudeJson } = await import(`${HOST}/agents.ts`);
const { connectionKey } = await import(`${HOST}/ids.ts`);
const { redactPane } = await import(`${HOST}/pane.ts`);

const SESSION = "suite-agent";

function write0600(path: string, text: string): void {
  writeFileSync(path, text, { mode: 0o600 });
}

/** systemd EnvironmentFile, as renderEnvFile writes it: K=v or K='v' with \\ and \' escaped. */
function parseEnvFile(text: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const line of text.split("\n")) {
    if (line === "" || line.startsWith("#")) continue;
    const eq = line.indexOf("=");
    if (eq <= 0) continue;
    const k = line.slice(0, eq);
    let v = line.slice(eq + 1);
    if (v.startsWith("'") && v.endsWith("'") && v.length >= 2) v = v.slice(1, -1).replace(/\\(['\\])/g, "$1");
    out[k] = v;
  }
  return out;
}

const [cmd, ...rest] = process.argv.slice(2);

switch (cmd) {
  case "prepare": {
    const [startPath, home, work, envFile] = rest;
    const start = JSON.parse(readFileSync(startPath, "utf8"));
    rmSync(startPath, { force: true });
    const agentsDir = burrowAgentsDir({ home });
    mkdirSync(agentsDir, { recursive: true, mode: 0o700 });
    mkdirSync(work, { recursive: true, mode: 0o700 });
    const key = connectionKey(work);
    const recordPath = `${agentsDir}/${key}.json`;
    const existing = existsSync(recordPath) ? readFileSync(recordPath, "utf8") : null;
    write0600(recordPath, renderAgentRecord(existing, work, start.core_url, start.runtime_id));
    write0600(`${agentsDir}/${key}.credentials.json`, `${JSON.stringify({ token: start.runtime_token, headers: {} }, null, 2)}\n`);
    const claudeJson = `${home}/.claude.json`;
    if (existsSync(claudeJson)) {
      const next = refreshedClaudeJson(readFileSync(claudeJson, "utf8"), work, start.runtime_token);
      if (next !== null) write0600(claudeJson, next);
    }
    write0600(envFile, renderEnvFile(start.agent_id, start.env, start.harness));
    // --seed-key-approval (diagnostic): what the proposed burrow-cli fix
    // would do before launch. `customApiKeyResponses` is UNDOCUMENTED by
    // Anthropic; Claude Code keys it by the key's last 20 characters.
    const apiKey = start.env.ANTHROPIC_API_KEY;
    if (rest[4] === "1" && typeof apiKey === "string") {
      const cfg = existsSync(claudeJson) ? JSON.parse(readFileSync(claudeJson, "utf8")) : {};
      const prior = cfg.customApiKeyResponses ?? {};
      const approved: string[] = Array.isArray(prior.approved) ? prior.approved : [];
      cfg.customApiKeyResponses = { approved: [...new Set([...approved, apiKey.slice(-20)])], rejected: Array.isArray(prior.rejected) ? prior.rejected : [] };
      write0600(claudeJson, `${JSON.stringify(cfg, null, 2)}\n`);
    }
    console.log(`prepared agent ${start.agent_id} (${Object.keys(start.env).length} env names)`);
    break;
  }
  case "launch": {
    const [envFile, home, work, tmuxTmp, path, log, pidFile] = rest;
    const file = parseEnvFile(readFileSync(envFile, "utf8"));
    // units.ts renderTemplateUnit + the per-agent drop-in, then EnvironmentFile.
    const env: Record<string, string> = {
      BURROW_AGENT_SESSION: SESSION,
      BURROW_UNATTENDED: "1",
      DISABLE_AUTOUPDATER: "1",
      NODE_EXTRA_CA_CERTS: "/etc/ssl/cert.pem",
      HOME: home,
      USER: process.env.USER ?? "agent",
      TMUX_TMPDIR: tmuxTmp,
      PATH: path,
      LANG: "en_US.UTF-8",
      TERM: "xterm-256color",
      ...file,
    };
    const fd = openSync(log, "a", 0o600);
    const child = spawn("bun", ["run", `${HOST}/runner.ts`], { cwd: work, env, detached: true, stdio: ["ignore", fd, fd] });
    writeFileSync(pidFile, `${child.pid}\n`);
    child.unref();
    console.log(`runner started (pid ${child.pid})`);
    break;
  }
  case "names": {
    const [envFile] = rest;
    for (const k of Object.keys(parseEnvFile(readFileSync(envFile, "utf8"))).sort()) console.log(k);
    break;
  }
  case "redact": {
    const [file] = rest;
    const out = redactPane(readFileSync(file, "utf8"), false);
    if (out.hidden !== null) console.log(`[pane hidden: ${out.hidden}]`);
    for (const l of out.lines) console.log(l);
    break;
  }
  default:
    console.error("usage: host_shim.ts prepare|launch|names|redact ...");
    process.exit(2);
}
