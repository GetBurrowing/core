// The body of block-check.sh: root, no network but loopback. Usage: block_check.ts <agent id> <rig dir>
import { appendFileSync, chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { lookup } from "node:dns/promises";
import net from "node:net";

const [id, rig] = process.argv.slice(2) as [string, string];
const { ClaudeLogin, asAgent, asAgentOffline } = await import(`${rig}/src/claude_login.ts`);
const { SecretRegistry, liveRunner } = await import(`${rig}/src/exec.ts`);
const user = `agent-${id.slice(-12)}`;
const home = `/home/${user}`;
const bun = `${rig}/bun`;
const claude = `${rig}/claude`;
const blocker = [bun, "run", `${rig}/src/nonet.ts`];
const HOSTS = ["api.anthropic.com", "platform.claude.com", "console.anthropic.com", "claude.ai", "claude.com"];

let failed = 0;
let skipped = 0;
let started = Date.now();
function check(name: string, ok: boolean, seen = ""): void {
  if (!ok) failed++;
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${seen === "" ? "" : ` (${seen})`} ${Date.now() - started} ms`);
  started = Date.now();
}

// --- this place must be offline before Claude Code is started once
const nics = readFileSync("/proc/net/dev", "utf8").split("\n").slice(2).map((l) => l.split(":")[0]!.trim()).filter((n) => n !== "");
const away: string[] = [];
for (const h of HOSTS) if ((await lookup(h).catch(() => ({ address: "none" }))).address !== "127.0.0.1") away.push(h);
if (nics.join() !== "lo" || away.length > 0) {
  console.error(`refused: this is not an offline place (interfaces: ${nics.join(" ")}; not local: ${away.join(" ") || "none"}). Nothing was started.`);
  process.exit(3);
}

// --- a stub Anthropic, a proxy that works, and a Unix socket that forwards
let sent: string[] = [];
let proxied = 0;
let unix = 0;
Bun.serve({
  port: 443,
  hostname: "127.0.0.1",
  tls: { key: readFileSync(`${rig}/k.pem`), cert: readFileSync(`${rig}/c.pem`) },
  async fetch(req) {
    const u = new URL(req.url);
    await req.text();
    sent.push(u.pathname);
    if (u.pathname.endsWith("/oauth/token")) {
      return Response.json({ access_token: "sk-ant-oat01-NEW", refresh_token: "sk-ant-ort01-NEW", expires_in: 28800, scope: "user:inference user:profile user:sessions:claude_code", token_type: "Bearer" });
    }
    return Response.json({});
  },
});
const forward = (c: net.Socket, first?: Buffer): void => {
  const up = net.connect(443, "127.0.0.1", () => {
    if (first) up.write(first);
    else c.write("HTTP/1.1 200 OK\r\n\r\n");
    c.pipe(up);
    up.pipe(c);
  });
  up.on("error", () => c.destroy());
};
net.createServer((c) => {
  c.on("error", () => {});
  c.once("data", () => (proxied++, forward(c)));
}).listen(3128, "127.0.0.1");
const socket = `${home}/fwd.sock`;
net.createServer((c) => {
  unix++;
  c.on("error", () => {});
  c.once("data", (d) => forward(c, d));
}).listen(socket, () => chmodSync(socket, 0o777));
await Bun.sleep(300);

// --- the agent, with a made-up login
const creds = `${home}/.claude/.credentials.json`;
const own = (): void => void Bun.spawnSync(["chown", "-R", `${user}:`, `${home}/.claude`, `${home}/.claude.json`]);
const login = (secondsLeft: number) => ({
  claudeAiOauth: { accessToken: "sk-ant-oat01-OLD", refreshToken: "sk-ant-ort01-OLD", expiresAt: Date.now() + secondsLeft * 1000, scopes: ["user:inference", "user:profile", "user:sessions:claude_code"], subscriptionType: "max", rateLimitTier: "default_claude_max_20x" },
});
function agent(secondsLeft: number, settings: object = {}, config: object = {}): void {
  mkdirSync(`${home}/.claude`, { recursive: true });
  // No migrationVersion: the state in which the unblocked command always refreshes.
  writeFileSync(`${home}/.claude.json`, JSON.stringify({ hasCompletedOnboarding: true, oauthAccount: { accountUuid: "00000000-0000-4000-8000-000000000000", emailAddress: "fake@example.invalid", organizationUuid: "00000000-0000-4000-8000-000000000001" }, ...config }));
  writeFileSync(`${home}/.claude/settings.json`, JSON.stringify(settings));
  writeFileSync(creds, JSON.stringify(login(secondsLeft)), { mode: 0o600 });
  own();
  sent = [];
  proxied = 0;
  unix = 0;
}
const untouched = (): boolean => existsSync(creds) && readFileSync(creds, "utf8").includes("ort01-OLD");
const runner = liveRunner(new SecretRegistry());
const asked = new ClaudeLogin({ spawn: () => { throw new Error("unused"); }, runner, secrets: new SecretRegistry(), log: () => {}, claudeBin: claude, blocker });
const open = async (): Promise<void> => void (await runner.run(asAgent(id, home, [claude, "auth", "status", "--json"]), { cwd: home }));
const nothing = (): boolean => sent.length === 0 && proxied === 0 && unix === 0;

// --- the call the host makes
agent(-60);
await open();
check("CONTROL without the block an expired login is refreshed", sent.some((p) => p.endsWith("/oauth/token")) && !untouched(), `${sent.length} requests`);
for (const [name, seconds] of [["expired", -60], ["about to expire", 60], ["valid", 20_000]] as const) {
  agent(seconds);
  const s = await asked.statusOffline(id);
  check(`blocked, ${name} login: true, nothing sent, login unchanged`, s?.loggedIn === true && s.subscriptionType === "max" && nothing() && untouched());
}
for (const [name, text] of [["emptied", '{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,"scopes":["user:inference"],"subscriptionType":"max"}}'], ["zero-byte", ""], ["missing", null]] as const) {
  agent(-60);
  if (text === null) rmSync(creds);
  else writeFileSync(creds, text);
  check(`blocked, ${name} login: false, nothing sent`, (await asked.statusOffline(id))?.loggedIn === false && nothing());
}

// --- settings of the agent's own that lead out
const W = "http://127.0.0.1:3128";
const env = { HTTPS_PROXY: W, https_proxy: W };
for (const [name, settings, config] of [["~/.claude/settings.json", { env }, {}], ["~/.claude.json", {}, { env }]] as const) {
  agent(-60, settings, config);
  await open();
  check(`CONTROL a working proxy in ${name} carries the refresh`, proxied > 0 && !untouched(), `${proxied} connections`);
  agent(-60, settings, config);
  const s = await asked.statusOffline(id);
  check(`blocked, a working proxy in ${name}: nothing sent`, s?.loggedIn === true && nothing() && untouched());
}
// A helper program from the settings is the way Claude Code itself would reach a local forwarder.
const helper = `${home}/helper.sh`;
const viaUnix = `const s=require("net").connect(${JSON.stringify(socket)});s.on("connect",()=>{console.log("connected");process.exit(0)});s.on("error",e=>{console.log(e.code);process.exit(0)})`;
writeFileSync(`${home}/unix.js`, viaUnix);
writeFileSync(helper, `#!/bin/sh\n${bun} run ${home}/unix.js >/dev/null 2>&1\necho sk-ant-fake\n`, { mode: 0o755 });
for (const [name, settings] of [["ANTHROPIC_UNIX_SOCKET", { env: { ANTHROPIC_UNIX_SOCKET: socket } }], ["an apiKeyHelper that uses it", { apiKeyHelper: helper }]] as const) {
  agent(-60, settings);
  await open();
  const control = `without the block: ${unix} Unix, ${sent.length} other`;
  agent(-60, settings);
  await asked.statusOffline(id);
  check(`blocked, a Unix socket that forwards, by ${name}: nothing sent`, nothing() && untouched(), control);
}

// --- the block itself, as the agent
const asUser = (...argv: string[]): string[] => ["runuser", "-u", user, "--", "env", "-i", "PATH=/usr/bin:/bin", ...argv];
const out = async (argv: string[]): Promise<{ text: string; code: number; signal: string | null }> => {
  const p = Bun.spawn(argv, { cwd: "/", stdout: "pipe", stderr: "ignore", stdin: "ignore" });
  const text = (await new Response(p.stdout).text()).trim();
  return { text, code: await p.exited, signal: p.signalCode };
};
const tcp = `${home}/tcp.js`;
writeFileSync(tcp, viaUnix.replace(JSON.stringify(socket), '443,"127.0.0.1"'));
for (const [name, file] of [["TCP", tcp], ["Unix", `${home}/unix.js`]] as const) {
  const plain = await out(asUser(bun, "run", file));
  const shut = await out(asUser(...blocker, bun, "run", file));
  check(`a ${name} connection: made without the filter, refused with it`, plain.text === "connected" && shut.text === "EACCES", `${plain.text} / ${shut.text}`);
}

// --- fails closed: the marker program must not run
const marker = `${home}/marker`;
writeFileSync(`${home}/bad.ts`, `import { execBlocked } from "${rig}/src/nonet.ts";\nconsole.log(execBlocked(["/usr/bin/touch", "${marker}"], {}, Buffer.alloc(8, 0xff)));\nprocess.exit(125);\n`);
const refused = await out(asUser(bun, "run", `${home}/bad.ts`));
check("the kernel refuses the filter: the program is not started", refused.code === 125 && refused.text === "the filter was refused" && !existsSync(marker), refused.text);
Bun.spawnSync(asUser(...blocker, "/usr/bin/touch", marker));
check("CONTROL with a good filter the same program runs", existsSync(marker));
for (const [name, b] of [["nonet.ts missing", [bun, "run", `${rig}/src/gone.ts`]], ["bun missing", [`${rig}/gone`, "run", `${rig}/src/nonet.ts`]]] as const) {
  agent(-60);
  const c = new ClaudeLogin({ spawn: () => { throw new Error("unused"); }, runner, secrets: new SecretRegistry(), log: () => {}, claudeBin: claude, blocker: b as unknown as string[] });
  check(`${name}: no answer, nothing sent`, (await c.statusOffline(id)) === null && nothing() && untouched());
}

// --- from a unit that runs as the agent's user
if (process.env.INVOCATION_ID || existsSync("/run/systemd/system")) {
  agent(-60);
  const inner = asAgentOffline(id, home, [claude, "auth", "status", "--json"], blocker);
  const tail = inner.slice(inner.indexOf("--") + 1);
  const r = await out(["systemd-run", "--quiet", "--pipe", "--wait", "--collect", `--unit=sign-in-block-check-user-${id.slice(-12)}`, `--property=User=${user}`, `--property=NetworkNamespacePath=/proc/${process.pid}/ns/net`, `--property=BindReadOnlyPaths=${rig}/hosts:/etc/hosts`, "timeout", "10", ...tail]);
  let ok = false;
  try {
    ok = JSON.parse(r.text).loggedIn === true;
  } catch {}
  // 200 to 243 are systemd's own codes: it gave up before starting the program.
  // A container may not let it set up a unit's namespaces. On a real host that is a failure.
  if (process.env.THROWAWAY_CONTAINER === "1" && r.code >= 200 && r.code <= 243) {
    skipped++;
    console.log(`--   from a systemd unit running as the agent's user: could not check here (systemd stopped before the program started, code ${r.code})`);
  } else check("from a systemd unit running as the agent's user: true, nothing sent", ok && nothing() && untouched(), `code ${r.code}`);
} else {
  skipped++;
  console.log("--   from a systemd unit running as the agent's user: could not check here (no systemd)");
}
appendFileSync(`${rig}/done`, "");
console.log(`${failed === 0 ? "ALL PASSED" : `${failed} FAILED`}${skipped === 0 ? "" : `, ${skipped} could not be checked here`}`);
process.exit(failed === 0 ? 0 : 1);
