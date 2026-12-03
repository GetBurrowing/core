// The `claude` stand-in check-channel-entry.sh puts first on PATH (core task
// 01a2398a stage 2). The real Claude Code never runs during the image build.
//
// Models the `claude mcp` subcommands burrow-cli's claude verb uses, storing
// entries where Claude Code keeps them (`projects[<cwd>].mcpServers` of
// ~/.claude.json at local scope, top-level `mcpServers` at user scope, 0600):
//   claude mcp --help | add-json NAME JSON [-s S] | add NAME [opts] -- CMD ARGS... |
//   add NAME -t http URL [-H "K: V"] | list | remove NAME [-s S]
// An add for a name already present fails "already exists", exit 1, as the
// real CLI does. Any other invocation (the session itself) exits 0.
// Each argv is appended to $STUB_LOG; nothing is printed but what claude prints.
import { appendFileSync, chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const argv = process.argv.slice(2);
if (process.env.STUB_LOG) appendFileSync(process.env.STUB_LOG, `${["claude", ...argv.slice(0, 3)].join("\t")}\n`);
if (argv[0] !== "mcp") process.exit(0);

const file = join(process.env.CLAUDE_CONFIG_DIR || process.env.HOME || "", ".claude.json");
const cwd = process.cwd();

function load() {
  return existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : {};
}
function save(data) {
  writeFileSync(file, JSON.stringify(data, null, 2), { mode: 0o600 });
  chmodSync(file, 0o600);
}
function fail(message) {
  process.stderr.write(`${message}\n`);
  process.exit(1);
}
function servers(data, scope) {
  if (scope === "user") return (data.mcpServers ??= {});
  if (scope !== "local") fail(`check stub: only -s local|user is modelled, got ${scope}`);
  data.projects ??= {};
  data.projects[cwd] ??= {};
  return (data.projects[cwd].mcpServers ??= {});
}
function takeScope(args) {
  const at = args.findIndex((a) => a === "-s" || a === "--scope");
  if (at < 0) return "local";
  return args.splice(at, 2)[1] ?? "local";
}

const sub = argv[1];
if (sub === undefined || sub === "--help" || sub === "-h") {
  process.stdout.write(
    "Usage: claude mcp [options] [command]\n\nCommands:\n  add [options] <name> <commandOrUrl> [args...]\n  add-json [options] <name> <json>\n  list\n  remove [options] <name>\n",
  );
  process.exit(0);
}

if (sub === "add-json") {
  const rest = argv.slice(2);
  const scope = takeScope(rest);
  const [name, json] = rest;
  if (name === undefined || json === undefined) fail("add-json: need <name> <json>");
  let entry;
  try {
    entry = JSON.parse(json);
  } catch {
    fail("add-json: invalid JSON");
  }
  const data = load();
  const map = servers(data, scope);
  if (name in map) fail(`MCP server ${name} already exists in ${scope} config`);
  map[name] = entry;
  save(data);
  process.stdout.write(`Added ${String(entry.type ?? "stdio")} MCP server ${name} to ${scope} config\n`);
  process.exit(0);
}

if (sub === "list") {
  const data = load();
  const local = Object.keys(data.projects?.[cwd]?.mcpServers ?? {});
  const user = Object.keys(data.mcpServers ?? {}).filter((n) => !local.includes(n));
  for (const name of [...local, ...user]) process.stdout.write(`${name}: stub - ✔ Connected\n`);
  process.exit(0);
}

if (sub === "remove") {
  const rest = argv.slice(2);
  const scope = takeScope(rest);
  const name = rest[0] ?? fail("remove: no name");
  const data = load();
  const map = servers(data, scope);
  if (!(name in map)) fail(`No MCP server found with name: ${name}`);
  delete map[name];
  save(data);
  process.exit(0);
}

if (sub === "add") {
  const rest = argv.slice(2);
  const name = rest.shift() ?? fail("add: no name");
  let scope = "local";
  let transport = null;
  const env = {};
  const headers = {};
  const positional = [];
  let command = null;
  for (let i = 0; i < rest.length; i++) {
    const a = rest[i];
    const next = rest[i + 1];
    if (a === "--") {
      command = rest.slice(i + 1);
      break;
    } else if ((a === "-s" || a === "--scope") && next !== undefined) {
      scope = next;
      i++;
    } else if ((a === "-t" || a === "--transport") && next !== undefined) {
      transport = next;
      i++;
    } else if ((a === "-e" || a === "--env") && next !== undefined) {
      const eq = next.indexOf("=");
      env[next.slice(0, eq)] = next.slice(eq + 1);
      i++;
    } else if ((a === "-H" || a === "--header") && next !== undefined) {
      const colon = next.indexOf(":");
      headers[next.slice(0, colon).trim()] = next.slice(colon + 1).trim();
      i++;
    } else {
      positional.push(a);
    }
  }
  const data = load();
  const map = servers(data, scope);
  if (name in map) fail(`MCP server ${name} already exists in ${scope} config`);
  if (transport === "http") {
    map[name] = { type: "http", url: positional[0] ?? "", headers };
  } else {
    const [cmd, ...args] = command ?? positional;
    map[name] = { type: "stdio", command: cmd ?? "", args, env };
  }
  save(data);
  process.stdout.write(`Added ${transport === "http" ? "HTTP" : "stdio"} MCP server ${name} to ${scope} config\n`);
  process.exit(0);
}

process.exit(0);
