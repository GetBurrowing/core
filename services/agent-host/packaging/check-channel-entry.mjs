// The agent-user half of check-channel-entry.sh (core task 01a2398a stage 2).
// Runs under bun AS THE THROWAWAY AGENT USER, with the agent unit's env plus
// CHECK_STUBS, CHECK_LAUNCHER and CHECK_LIB. Read check-channel-entry.sh first.
//
// Prints command paths and state words only. Every value seeded here is
// invented; the token below is a canary, not a credential, and is never printed.
import { spawn, spawnSync } from "node:child_process";
import { accessSync, constants, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

import { connectionKey } from "../src/ids.ts";
import { burrowAgentsDir, CHANNEL_SERVER, renderAgentRecord } from "../src/agents.ts";

const HOME = process.env.HOME ?? "";
const STUBS = process.env.CHECK_STUBS ?? "";
const LAUNCHER = process.env.CHECK_LAUNCHER ?? "";
const LIB = process.env.CHECK_LIB ?? "";
const UNIT_PATH = process.env.PATH ?? "";

const BURROW_URL = "https://burrow.example.invalid";
const RUNTIME_ID = "rt-image-channel-entry-check";
const TOKEN = "canary-image-channel-entry-check-0000";
/** Where the spawned channel is told to connect: a refused loopback port. */
const REFUSED_URL = "ws://127.0.0.1:9/runtime/ws";

function fail(message) {
  process.stderr.write(`check-channel-entry: FAIL: ${message.split(TOKEN).join("<token>")}\n`);
  process.exit(1);
}

function say(message) {
  process.stdout.write(`check-channel-entry: ${message}\n`);
}

function isExecutable(path) {
  try {
    accessSync(path, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function write0600(path, text) {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  writeFileSync(path, text, { mode: 0o600 });
}

for (const [name, value] of Object.entries({ HOME, CHECK_STUBS: STUBS, CHECK_LAUNCHER: LAUNCHER, CHECK_LIB: LIB })) {
  if (value === "") fail(`${name} is not set`);
}
if (existsSync(join(HOME, ".local", "bin"))) fail(`${HOME}/.local/bin exists; the check would not test the image layout`);

// 1. The agent folder, exactly as src/agents.ts writeConnection leaves it.
const work = join(HOME, "work");
mkdirSync(work, { recursive: true, mode: 0o700 });
const agentsDir = burrowAgentsDir({ home: HOME });
const key = connectionKey(work);
write0600(join(agentsDir, `${key}.json`), renderAgentRecord(null, work, BURROW_URL, RUNTIME_ID));
write0600(join(agentsDir, `${key}.credentials.json`), `${JSON.stringify({ token: TOKEN, headers: {} }, null, 2)}\n`);

// The channel plugin checkout, seeded so the claude verb clones nothing (the
// git stub keeps it). Its path is burrow-cli's own definition.
const { defaultCheckout } = await import(join(LIB, "src", "commands", "init.ts"));
const checkout = defaultCheckout({ HOME });
for (const d of [".git", "src", "node_modules"]) mkdirSync(join(checkout, d), { recursive: true });
const index = join(checkout, "src", "index.ts");
writeFileSync(index, "");

// 2. `burrow claude`, as the agent unit runs it, behind the claude stub. No terminal.
const stubLog = join(HOME, "claude-stub.log");
writeFileSync(stubLog, "");
const started = spawnSync(LAUNCHER, ["claude", "-p", "hello"], {
  cwd: work,
  env: { HOME, USER: process.env.USER ?? "", TERM: "dumb", PATH: `${STUBS}:${UNIT_PATH}`, STUB_LOG: stubLog },
  stdio: ["ignore", "pipe", "pipe"],
  encoding: "utf8",
  timeout: 90_000,
});

// 3. The channel entry it registered.
let entry;
try {
  const data = JSON.parse(readFileSync(join(HOME, ".claude.json"), "utf8"));
  entry = data?.projects?.[work]?.mcpServers?.[CHANNEL_SERVER];
} catch {
  entry = undefined;
}
if (entry === undefined || typeof entry.command !== "string") {
  fail(`${LAUNCHER} claude (exit ${started.status}) registered no ${CHANNEL_SERVER} entry\n${(started.stderr ?? "").slice(-1500)}`);
}
const command = entry.command;
const args = Array.isArray(entry.args) ? entry.args : [];
say(`${CHANNEL_SERVER} command: ${command}`);

// (1) The command exists and is executable.
if (!existsSync(command)) fail(`the ${CHANNEL_SERVER} entry's command ${command} does not exist (Claude Code cannot spawn the channel)`);
if (!isExecutable(command)) fail(`the ${CHANNEL_SERVER} entry's command ${command} is not executable`);
if (started.status !== 0) fail(`${LAUNCHER} claude exited ${started.status}\n${(started.stderr ?? "").slice(-1500)}`);

// (2) It is the CLI this image installed: `--version` prints the pinned CLI's version.
const pinned = JSON.parse(readFileSync(join(LIB, "package.json"), "utf8")).version;
const version = spawnSync(command, ["--version"], { env: { HOME, PATH: UNIT_PATH }, encoding: "utf8", timeout: 30_000 });
const printed = (version.stdout ?? "").trim();
if (version.status !== 0 || printed !== pinned) fail(`${command} --version printed "${printed}" (exit ${version.status}); the installed CLI is ${pinned}`);
say(`${command} --version: ${printed}`);

// (3) Spawn the entry exactly as Claude Code would: command + args, the entry's
// env over the agent's, the channel pointed at a refused port, stdin closed.
// `channel-run` writes its state file from its child's spawn callback, so the
// file existing means the channel server process started.
if (args[0] !== "channel-run") fail(`the ${CHANNEL_SERVER} entry's args do not start with channel-run`);
const { channelKey, channelRecordPath } = await import(join(LIB, "src", "channel_state.ts"));
const channelEnv = { HOME, USER: process.env.USER ?? "", PATH: UNIT_PATH, ...(entry.env ?? {}), BURROW_URL: REFUSED_URL };
const statePath = channelRecordPath(channelEnv, channelKey(undefined, RUNTIME_ID));
const child = spawn(command, args, { cwd: work, env: channelEnv, stdio: ["ignore", "ignore", "ignore"] });
const spawned = await new Promise((resolve) => {
  const timer = setTimeout(() => {
    child.kill("SIGKILL");
    resolve({ error: null, code: "timeout" });
  }, 20_000);
  child.on("error", (e) => {
    clearTimeout(timer);
    resolve({ error: e, code: null });
  });
  child.on("exit", (code, signal) => {
    clearTimeout(timer);
    resolve({ error: null, code: code ?? signal });
  });
});
if (spawned.error !== null) fail(`spawning ${command} ${args.join(" ")} failed: ${spawned.error.code ?? spawned.error.message}`);
if (!existsSync(statePath)) fail(`${command} channel-run ran (exit ${spawned.code}) but wrote no channel state file at ${statePath}: the channel server never spawned`);
let state;
try {
  state = JSON.parse(readFileSync(statePath, "utf8"));
} catch {
  fail(`the channel state file ${statePath} is not JSON`);
}
if (typeof state?.state !== "string" || typeof state?.channel_pid !== "number") fail(`the channel state file ${statePath} has no state word or channel pid`);
say(`channel server spawned: state file ${statePath}, state ${state.state}`);
