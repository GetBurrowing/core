/**
 * The agent host's side of scripts/gemini-credits-e2e.sh (core task 01a29ad3),
 * in the image built from services/agent-host. It does what the host does with
 * an `agent.start`, with the host's OWN functions, then runs `burrow pi` with
 * exactly the env file's values. Not systemd, not a separate uid, NO SANDBOX.
 */
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { burrowAgentsDir, parseStart, renderAgentRecord, renderPiEnvFile } from "/opt/burrow/agent-host/src/agents.ts";
import { parseEnvFile } from "/opt/burrow/agent-host/src/auth.ts";
import { connectionKey } from "/opt/burrow/agent-host/src/ids.ts";

const START = "/rig/start.json";
let running: ReturnType<typeof Bun.spawn> | null = null;

for (let n = 0; ; n++) {
  while (!existsSync(START)) await Bun.sleep(200);
  const cmd = parseStart(JSON.parse(readFileSync(START, "utf8")));
  rmSync(START);
  if (typeof cmd === "string" || cmd.endpoint === null) throw new Error(`start refused: ${String(cmd)}`);
  running?.kill();
  await running?.exited;

  const home = `/tmp/agent-${n}`;
  const work = `${home}/work`;
  const agents = burrowAgentsDir({ home });
  mkdirSync(work, { recursive: true });
  mkdirSync(agents, { recursive: true, mode: 0o700 });
  const key = connectionKey(work);
  writeFileSync(`${agents}/${key}.json`, renderAgentRecord(null, work, cmd.core_url, cmd.runtime_id), { mode: 0o600 });
  writeFileSync(`${agents}/${key}.credentials.json`, JSON.stringify({ token: cmd.runtime_token, headers: {} }), { mode: 0o600 });

  const env = parseEnvFile(renderPiEnvFile({ ...cmd, endpoint: cmd.endpoint }));
  console.log(`agent env names: ${Object.keys(env).join(" ")}; api ${env.OPENAI_COMPATIBLE_API}, model ${env.OPENAI_COMPATIBLE_MODEL}`);
  running = Bun.spawn(["burrow", "pi", "--no-session", "--socket-dir", `${home}/sock`], {
    cwd: work,
    env: { ...env, HOME: home, PATH: "/usr/local/bin:/usr/bin:/bin", LANG: "C.UTF-8" },
    stdin: "ignore",
    stdout: "inherit",
    stderr: "inherit",
  });
}
