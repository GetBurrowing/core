/**
 * The per-agent sandbox an `openai_compatible` agent's engine runs in (core
 * task 01a2337d stage 3).
 *
 * WHY. Every other native agent is a member of `burrow-agents`, whose sudoers
 * grant makes the install one trust group (users.ts). This harness runs an
 * engine with shell and file tools against a model the owner chose, so it gets
 * its own boundary, enforced outside the model:
 *
 *   USER     `agent-<short id>` in `burrow-sandboxed`: no sudoers entry, never in
 *            `burrow-agents` (users.ts, units.ts).
 *   PROCESS  bwrap with --unshare-all and --unshare-user (user, pid, ipc, uts, cgroup, net),
 *            --disable-userns (no nested namespaces from inside), --die-with-parent,
 *            --new-session, --cap-drop ALL; bwrap sets no_new_privs, so sudo
 *            cannot work even where it exists.
 *   MOUNTS   read-only /usr, /lib*, /bin, /sbin (as the host lays them out: a
 *            merged-/usr symlink stays a symlink), /etc/alternatives and
 *            /etc/ld.so.cache (so /usr's binaries resolve), the CA bundle, and a
 *            generated /etc/passwd + /etc/group naming only this agent; fresh
 *            /proc, minimal /dev; tmpfs /tmp and $HOME; the agent's own work dir
 *            read-write at /workspace; the bridge's socket dir at /run/burrow-pi.
 *            Nothing else: not /etc/burrow-agents, /home, the host's /run or
 *            /proc, nor any other agent.
 *   NETWORK  only `lo`. The way out is the bridge's model.sock and mcp.sock,
 *            which burrow-cli's in-sandbox shim relays to 127.0.0.1 ports.
 *
 * The bridge (`burrow pi --no-session`, OUTSIDE) holds the runtime token and
 * the endpoint key and runs the engine through `--sandbox-exec <script>`. The
 * script is generated per start by the daemon, as root, into a directory the
 * sandbox never sees and the agent's user cannot write (sandbox_exec.ts).
 *
 * FAIL CLOSED. Before the bridge starts, the runner runs {@link SELF_TEST} in
 * the same sandbox; if bwrap cannot start, or /etc/burrow-agents is visible,
 * or there is any interface but lo, or no_new_privs is unset, or a TCP connect
 * out succeeds, the agent is not started and reports `sandbox_unavailable`.
 */
import { SANDBOX_SOCKET_DIR, SANDBOX_WORKSPACE } from "./ids.ts";

export const BWRAP = "/usr/bin/bwrap";

/** How a top-level path looks on this host: a directory, a symlink (with its target), or absent. */
export type PathKind = { kind: "dir" } | { kind: "file" } | { kind: "symlink"; target: string } | { kind: "absent" };

/** Top-level system paths mirrored read-only into the sandbox, as the host lays them out. */
export const SYSTEM_PATHS = ["/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32"] as const;

/** System files with no secret that /usr's binaries need to run, bound read-only when present. */
export const SYSTEM_FILES = ["/etc/alternatives", "/etc/ld.so.cache", "/etc/ssl/certs/ca-certificates.crt"] as const;

export interface SandboxSpec {
  /** The agent's work dir on the host: /workspace inside, read-write. */
  workDir: string;
  /** The agent's HOME as the engine sees it: a tmpfs at the same path. */
  home: string;
  /** The bridge's socket dir on the host: {@link SANDBOX_SOCKET_DIR} inside. */
  socketDir: string;
  /** Generated /etc/passwd and /etc/group (see {@link passwdFor}). */
  passwd: string;
  group: string;
  /** The bridge's status file on the host, read-only inside so the engine cannot forge it. */
  statusFile?: string;
}

/** Options for a mutation test only: never set by the runner. */
export interface SandboxMutation {
  shareNet?: boolean;
  showEnvDir?: boolean;
}

/**
 * The bwrap argv, without the command. Pure: `probe` says how each system
 * path looks on this host.
 */
export function sandboxArgv(spec: SandboxSpec, probe: (path: string) => PathKind, mutation: SandboxMutation = {}): string[] {
  // --unshare-all only TRIES the user namespace; --disable-userns needs it for real.
  const argv = [BWRAP, "--unshare-all", "--unshare-user"];
  if (mutation.shareNet === true) argv.push("--share-net");
  argv.push("--disable-userns", "--die-with-parent", "--new-session", "--cap-drop", "ALL");
  for (const p of SYSTEM_PATHS) {
    const k = probe(p);
    if (k.kind === "symlink") argv.push("--symlink", k.target, p);
    else if (k.kind === "dir") argv.push("--ro-bind", p, p);
  }
  for (const p of SYSTEM_FILES) {
    const k = probe(p);
    if (k.kind === "dir" || k.kind === "file") argv.push("--ro-bind", p, p);
  }
  if (mutation.showEnvDir === true) argv.push("--ro-bind", "/etc/burrow-agents", "/etc/burrow-agents");
  argv.push(
    "--ro-bind",
    spec.passwd,
    "/etc/passwd",
    "--ro-bind",
    spec.group,
    "/etc/group",
    "--proc",
    "/proc",
    "--dev",
    "/dev",
    "--tmpfs",
    "/tmp",
    "--tmpfs",
    spec.home,
    "--bind",
    spec.workDir,
    SANDBOX_WORKSPACE,
  );
  if (spec.statusFile !== undefined) argv.push("--ro-bind-try", spec.statusFile, `${SANDBOX_WORKSPACE}/.burrow-pi/status.json`);
  argv.push("--bind", spec.socketDir, SANDBOX_SOCKET_DIR, "--chdir", SANDBOX_WORKSPACE, "--setenv", "HOME", spec.home, "--setenv", "TMPDIR", "/tmp");
  return argv;
}

const shellQuote = (v: string): string => `'${v.replace(/'/g, `'\\''`)}'`;

/**
 * The `--sandbox-exec` script: bwrap with {@link sandboxArgv}, then the
 * command the bridge passes. Holds no secret: paths only.
 */
export function sandboxScript(argv: string[]): string {
  return ["#!/bin/sh", "# Generated by Burrow's agent host for this agent's start (sandbox.ts). Paths only, no secret.", `exec ${argv.map(shellQuote).join(" ")} -- "$@"`, ""].join("\n");
}

/** A minimal /etc/passwd and /etc/group naming root, nobody and this agent only. Pure. */
export function passwdFor(name: string, uid: number, gid: number, group: string, home: string): { passwd: string; group: string } {
  return {
    passwd: [`root:x:0:0:root:/root:/usr/sbin/nologin`, `${name}:x:${uid}:${gid}:Burrow agent:${home}:/bin/bash`, `nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin`, ""].join("\n"),
    group: [`root:x:0:`, `${group}:x:${gid}:`, `nogroup:x:65534:`, ""].join("\n"),
  };
}

export const SELF_TEST_OK = "SANDBOX_SELFTEST_OK";

/**
 * The self-test, run as `bash -c SELF_TEST selftest <host:port>...` inside
 * the sandbox. Prints {@link SELF_TEST_OK} and exits 0 only when every check
 * holds; otherwise one `SELFTEST_FAIL <reason>` line and exit 1.
 */
export const SELF_TEST = [
  "set -u",
  'fail() { echo "SELFTEST_FAIL $*"; exit 1; }',
  '[ -e /etc/burrow-agents ] && fail "/etc/burrow-agents is visible"',
  "ifaces=$(tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d ' ' | sort | tr '\\n' ' ')",
  '[ "$ifaces" = "lo " ] || fail "network interfaces other than lo: $ifaces"',
  "grep -q '^NoNewPrivs:[[:space:]]*1' /proc/self/status || fail \"no_new_privs is not set\"",
  'for t in "$@"; do',
  '  h="${t%:*}"; p="${t##*:}"',
  '  if timeout 5 bash -c "exec 3<>/dev/tcp/$h/$p" 2>/dev/null; then fail "a TCP connect to $t succeeded"; fi',
  "done",
  `echo ${SELF_TEST_OK}`,
].join("\n");

export function selfTestArgv(script: string, probes: string[]): string[] {
  return [script, "/bin/bash", "-c", SELF_TEST, "selftest", ...probes];
}

/** The self-test's verdict: null when it passed, else the reason (bwrap's own error, or the failed check). */
export function selfTestVerdict(exitCode: number, stdout: string, stderr: string): string | null {
  if (exitCode === 0 && stdout.split("\n").includes(SELF_TEST_OK)) return null;
  const failed = stdout.split("\n").find((l) => l.startsWith("SELFTEST_FAIL "));
  if (failed !== undefined) return failed.slice("SELFTEST_FAIL ".length).trim();
  const err = stderr
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l !== "");
  const last = err[err.length - 1];
  return last !== undefined ? `the sandbox did not start (exit ${exitCode}): ${last}`.slice(0, 300) : `the sandbox did not start (exit ${exitCode})`;
}

/**
 * The addresses the self-test must NOT reach: the endpoint itself (reachable
 * from outside, since the bridge talks to it) and a public address, both by
 * IP so no resolver is needed inside.
 */
export function selfTestProbes(endpointAddress: string | null, endpointPort: number): string[] {
  const probes: string[] = [];
  if (endpointAddress !== null && /^[0-9.]+$/.test(endpointAddress)) probes.push(`${endpointAddress}:${endpointPort}`);
  probes.push("1.1.1.1:443");
  return probes;
}
