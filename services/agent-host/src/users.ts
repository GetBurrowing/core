/**
 * One OS user per agent.
 *
 * On an agent's first start: user `agent-<short id>` (see ids.ts) in group
 * `burrow-agents`, with a 0700 home and a `work` folder; linger enabled, so the
 * agent's own `systemctl --user` services and crontab survive restarts; and a
 * 0700 runtime dir at /run/burrow-agents/<agent id> for its tmux server.
 *
 * WHAT THIS IS NOT. Separate users stop one agent from reading or clobbering
 * another's files BY ACCIDENT. They are not a security boundary: an install is
 * one trust group, and an agent with sudo (which the install provisions) can
 * read every other agent's home, env file and tokens.
 *
 * Idempotent: every start calls {@link ensureAgentUser}, and an existing user
 * is reused, its modes re-asserted.
 *
 * An `openai_compatible` agent (core task 01a2337d stage 3) is the one
 * exception to "not a boundary": its user's group is {@link SANDBOX_GROUP},
 * which has no sudoers entry, and it is taken out of `burrow-agents` if an
 * earlier harness put it there. Its engine runs in a sandbox (sandbox.ts).
 */
import { AGENTS_GROUP, RUN_DIR, SANDBOX_GROUP, homeDir, runDir, userName, workDir } from "./ids.ts";
import type { Runner } from "./exec.ts";

export interface AgentUser {
  name: string;
  uid: number;
  gid: number;
  home: string;
  work: string;
  runDir: string;
}

async function must(runner: Runner, argv: string[], what: string): Promise<string> {
  const r = await runner.run(argv);
  if (r.exitCode !== 0) throw new Error(`${what} failed (exit ${r.exitCode}): ${r.stderr.trim()}`);
  return r.stdout;
}

async function idOf(runner: Runner, flag: "-u" | "-g", name: string): Promise<number> {
  return Number.parseInt((await must(runner, ["id", flag, name], `id ${flag} ${name}`)).trim(), 10);
}

/** The uid owning `home` when it is a real directory (not a symlink), else null. */
async function homeOwner(runner: Runner, home: string): Promise<number | null> {
  const r = await runner.run(["stat", "--format", "%F %u", home]);
  if (r.exitCode !== 0) return null;
  // `stat` without -L describes a symlink as "symbolic link", never its target.
  const m = /^(.+) (\d+)$/.exec(r.stdout.trim());
  if (m === null || m[1] !== "directory") return null;
  const n = Number.parseInt(m[2] ?? "", 10);
  return Number.isInteger(n) && n > 0 ? n : null;
}

export async function ensureGroup(runner: Runner, group: string = AGENTS_GROUP): Promise<void> {
  const r = await runner.run(["getent", "group", group]);
  if (r.exitCode !== 0) await must(runner, ["groupadd", "--system", group], "groupadd");
}

/**
 * A sandboxed agent's user: primary group {@link SANDBOX_GROUP}, and not a
 * member of {@link AGENTS_GROUP} (whose sudoers grant would otherwise apply).
 * Fixes a user an earlier harness created in the trusted group.
 */
async function ensureSandboxedMembership(runner: Runner, name: string): Promise<void> {
  const primary = (await must(runner, ["id", "-gn", name], `id -gn ${name}`)).trim();
  if (primary !== SANDBOX_GROUP) await must(runner, ["usermod", "-g", SANDBOX_GROUP, name], "usermod -g");
  const groups = (await must(runner, ["id", "-Gn", name], `id -Gn ${name}`)).trim().split(/\s+/);
  if (groups.includes(AGENTS_GROUP)) await must(runner, ["gpasswd", "-d", name, AGENTS_GROUP], "gpasswd -d");
}

export async function ensureAgentUser(runner: Runner, agentId: string, group: string = AGENTS_GROUP): Promise<AgentUser> {
  const name = userName(agentId);
  const home = homeDir(agentId);
  const work = workDir(agentId);
  const run = runDir(agentId);

  await ensureGroup(runner, group);
  const exists = (await runner.run(["getent", "passwd", name])).exitCode === 0;
  if (!exists) {
    // A home with no user: on `contained` the homes are a volume and
    // /etc/passwd is the image's, so every image update drops the users and
    // keeps their homes. Re-create the user with the uid that owns its home,
    // when that uid is free, so its files stay its own (stage 3).
    const owner = await homeOwner(runner, home);
    const reuse = owner !== null && (await runner.run(["getent", "passwd", String(owner)])).exitCode !== 0;
    const homeArgs = reuse ? ["--uid", String(owner), "--no-create-home"] : ["--create-home"];
    await must(
      runner,
      ["useradd", ...homeArgs, "--home-dir", home, "--shell", "/bin/bash", "--gid", group, "--comment", `Burrow agent ${agentId}`, name],
      "useradd",
    );
  }
  if (group === SANDBOX_GROUP) await ensureSandboxedMembership(runner, name);
  const uid = await idOf(runner, "-u", name);
  const gid = await idOf(runner, "-g", name);

  // A home some other uid owns (its old uid was taken): hand the tree back.
  // `chown -R` does not follow symlinks inside the tree.
  const owner = await homeOwner(runner, home);
  if (owner !== null && owner !== uid) {
    await must(runner, ["chown", "-R", `${name}:${group}`, home], "chown home");
  }

  // The user exists but its home does not: removed by hand, or the homes
  // volume was lost while the image kept its users. useradd only makes a home
  // for a NEW user, so make it here, seeded from /etc/skel as useradd would.
  if ((await runner.run(["stat", "--format", "%F", home])).exitCode !== 0) {
    await must(runner, ["install", "-d", "-m", "0700", "-o", name, "-g", group, home], "install home");
    await must(runner, ["cp", "-a", "/etc/skel/.", `${home}/`], "seed home from skel");
    await must(runner, ["chown", "-R", `${name}:${group}`, home], "chown home");
    console.error(`agent-host: recreated missing home ${home} for ${name}`);
  }

  // Re-asserted every time: a mode someone loosened by hand comes back.
  await must(runner, ["chmod", "0700", home], "chmod home");
  await must(runner, ["install", "-d", "-m", "0700", "-o", name, "-g", group, work], "install work dir");

  // /run is a tmpfs: the per-agent dir is recreated on every start.
  await must(runner, ["install", "-d", "-m", "0711", "-o", "root", "-g", "root", RUN_DIR], "install run root");
  await must(runner, ["install", "-d", "-m", "0700", "-o", name, "-g", group, run], "install run dir");

  // A sandboxed agent gets no linger: its engine never sees systemd, and
  // nothing of its own should run outside the sandbox beside the bridge.
  if (group === SANDBOX_GROUP) return { name, uid, gid, home, work, runDir: run };

  // Linger: the agent's own user services and timers outlive its sessions.
  // Best effort where logind is absent (a container without systemd): the
  // agent still runs, only its user services would not survive.
  const linger = await runner.run(["loginctl", "enable-linger", name]);
  if (linger.exitCode !== 0) {
    console.error(`agent-host: loginctl enable-linger ${name} failed: ${linger.stderr.trim()}`);
  }

  return { name, uid, gid, home, work, runDir: run };
}
