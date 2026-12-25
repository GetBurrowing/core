/**
 * The `--sandbox-exec` script of an `openai_compatible` agent: where it lives,
 * who writes it, and what is wrong when it cannot run (core task 01a29ad3).
 *
 * WHERE. `/etc/burrow-agents/<id>.sandbox-exec`, beside the agent's env file.
 * It is EXECUTED, and it used to be in the agent's runtime dir under /run,
 * which Ubuntu 24.04 mounts `noexec`: no agent on this harness could start
 * there. /etc is on the root file system, next to the unit files, so a host
 * that cannot execute from it could not run this daemon either. Nothing else
 * is executed from /run: what stays there is read (the generated passwd and
 * group) or connected to (the bridge's sockets, tmux's).
 *
 * WHO. The daemon, as root: on every start, and at boot for an agent that is
 * up, because systemd may restart its unit without a start. Owner root, group
 * `burrow-sandboxed`, mode 0550, in a root-owned directory: the agent's own
 * user can run it and cannot change or replace it. The engine cannot even see
 * the directory (the self-test checks that). It holds paths only, no secret.
 * A stop, and a start on another harness, remove it.
 */
import { chmodSync, chownSync, lstatSync, readlinkSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homeDir, piSocketDir, piStatusFile, runDir, sandboxExecFile, workDir } from "./ids.ts";
import { sandboxArgv, sandboxScript, type PathKind } from "./sandbox.ts";

export const SANDBOX_EXEC_MODE = 0o550;

/** The generated /etc/passwd and /etc/group the script binds; the runner writes them at each start. */
export function sandboxPasswdFile(agentId: string): string {
  return `${runDir(agentId)}/sandbox-passwd`;
}
export function sandboxGroupFile(agentId: string): string {
  return `${runDir(agentId)}/sandbox-group`;
}

/** How a system path looks on this host. */
export function probePath(path: string): PathKind {
  try {
    const st = lstatSync(path);
    if (st.isSymbolicLink()) return { kind: "symlink", target: readlinkSync(path) };
    if (st.isDirectory()) return { kind: "dir" };
    if (st.isFile()) return { kind: "file" };
    return { kind: "absent" };
  } catch {
    return { kind: "absent" };
  }
}

export function renderSandboxExec(agentId: string, probe: (path: string) => PathKind = probePath): string {
  return sandboxScript(
    sandboxArgv(
      {
        workDir: workDir(agentId),
        home: homeDir(agentId),
        socketDir: piSocketDir(agentId),
        passwd: sandboxPasswdFile(agentId),
        group: sandboxGroupFile(agentId),
        statusFile: piStatusFile(agentId),
      },
      probe,
    ),
  );
}

/** What the writes go through; injectable for tests. */
export interface ExecFs {
  /** Write a whole file with this mode and owner, then rename it into place. */
  install(path: string, content: string, mode: number, uid: number, gid: number): void;
  remove(path: string): void;
}

export const liveExecFs: ExecFs = {
  install(path, content, mode, uid, gid) {
    const tmp = `${path}.tmp.${process.pid}`;
    rmSync(tmp, { force: true });
    writeFileSync(tmp, content, { mode: 0o600, flag: "wx" });
    chownSync(tmp, uid, gid);
    chmodSync(tmp, mode);
    renameSync(tmp, path);
  },
  remove: (path) => rmSync(path, { force: true }),
};

/** Write the agent's script. `gid` is its user's primary group, `burrow-sandboxed`. */
export function installSandboxExec(agentId: string, gid: number, fs: ExecFs = liveExecFs, probe: (path: string) => PathKind = probePath): void {
  fs.install(sandboxExecFile(agentId), renderSandboxExec(agentId, probe), SANDBOX_EXEC_MODE, 0, gid);
}

export function removeSandboxExec(agentId: string, fs: ExecFs = liveExecFs): void {
  fs.remove(sandboxExecFile(agentId));
}

/** What the runner checks before it runs the script. `missing` may heal: the daemon writes it. */
export type ExecProblem = { kind: "missing" | "not_ours"; reason: string };

export interface ExecStat {
  file: boolean;
  uid: number;
  mode: number;
}

export function liveExecStat(path: string): ExecStat | null {
  try {
    const st = lstatSync(path);
    return { file: st.isFile(), uid: st.uid, mode: st.mode & 0o7777 };
  } catch {
    return null;
  }
}

export function sandboxExecProblem(path: string, stat: ExecStat | null): ExecProblem | null {
  if (stat === null) return { kind: "missing", reason: `${path} is missing: the agent host writes it when the agent is started` };
  if (!stat.file || stat.uid !== 0 || (stat.mode & 0o022) !== 0)
    return { kind: "not_ours", reason: `${path} is not a file that only root can change` };
  return null;
}

/** The mount `path` is on, when that mount is `noexec`; else null. `mounts` is /proc/self/mounts. Pure. */
export function noexecMount(path: string, mounts: string): string | null {
  let best: { point: string; noexec: boolean } | null = null;
  for (const line of mounts.split("\n")) {
    const [, raw, , options] = line.split(" ");
    if (raw === undefined || options === undefined) continue;
    const point = raw.replace(/\\([0-7]{3})/g, (_, o: string) => String.fromCharCode(Number.parseInt(o, 8)));
    const covers = point === "/" || path === point || path.startsWith(`${point}/`);
    // A later mount on the same point hides an earlier one.
    if (covers && (best === null || point.length >= best.point.length)) best = { point, noexec: options.split(",").includes("noexec") };
  }
  return best !== null && best.noexec ? best.point : null;
}

/** Why `path` could not be executed, in words a person can act on. `real` is it with every symlink resolved. Pure. */
export function cannotExecute(path: string, code: string, mounts: string, real: string = path): string {
  const mount = noexecMount(real, mounts);
  return mount !== null ? `cannot execute ${path}: ${mount} is mounted noexec` : `cannot execute ${path} (${code})`;
}
