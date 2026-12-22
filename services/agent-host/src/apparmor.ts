/**
 * The AppArmor profile that lets bwrap create user namespaces, there only
 * while an `openai_compatible` agent is up on this host (core task
 * 01a2337d stage 4).
 *
 * Ubuntu (23.10 and later, `kernel.apparmor_restrict_unprivileged_userns=1`)
 * lets an unconfined program create a user namespace but gives it no
 * capabilities inside unless an AppArmor profile grants `userns`, so bwrap
 * cannot set up its uid map. The profile grants `userns` to /usr/bin/bwrap
 * only, unconfined otherwise. Because ANY local user can run /usr/bin/bwrap,
 * that is a machine-wide grant: every local user may then create user
 * namespaces through bwrap. So it exists only while it is needed:
 *
 *   - needed: an agent on the sandboxed harness is being started, is up, or
 *     is about to be restarted by systemd: the profile is written and loaded;
 *   - otherwise the profile is unloaded and removed, and a host that never had
 *     one is left exactly as it was. A stopped, crashed or deleted agent does
 *     not need it: only an `agent.start` brings one back, and a start loads
 *     the profile first. So nothing here depends on the agent's env file going
 *     away, which core never asks for.
 *
 * Only on a `full_machine` host, and only where the sysctl restricts user
 * namespaces; a contained host's container has no AppArmor of its own to
 * change. The sandbox's own self-test still decides whether an agent starts.
 *
 * {@link BwrapProfile} runs {@link reconcileBwrapProfile} at boot, around every
 * start, after every stop, and when an agent is seen to have gone down.
 * The installer's setup script no longer writes the profile.
 */
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import type { Runner } from "./exec.ts";

export const BWRAP_APPARMOR_PATH = "/etc/apparmor.d/burrow-bwrap";
export const USERNS_SYSCTL = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns";

export const BWRAP_APPARMOR = `abi <abi/4.0>,
include <tunables/global>

profile burrow-bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,

  include if exists <local/burrow-bwrap>
}
`;

/** The file system the reconcile touches; injectable for tests. */
export interface ProfileFs {
  exists(path: string): boolean;
  read(path: string): string | null;
  write(path: string, text: string): void;
  remove(path: string): void;
}

export const liveProfileFs: ProfileFs = {
  exists: (path) => existsSync(path),
  read: (path) => {
    try {
      return readFileSync(path, "utf8");
    } catch {
      return null;
    }
  },
  write: (path, text) => writeFileSync(path, text, { mode: 0o644 }),
  remove: (path) => rmSync(path, { force: true }),
};

export interface ProfileDeps {
  runner: Runner;
  log(line: string): void;
  fs?: ProfileFs;
}

export type ProfileOutcome = "written" | "kept" | "removed" | "absent" | "not_restricted";

/** Whether the kernel restricts unprivileged user namespaces (the sysctl reads 1). */
export function usernsRestricted(fs: ProfileFs): boolean {
  return (fs.read(USERNS_SYSCTL) ?? "0").trim() === "1";
}

/**
 * Make the profile match `enabled`: written and loaded while a sandboxed
 * agent needs it (and the sysctl restricts user namespaces), unloaded and
 * removed otherwise. Idempotent; a failure is logged and reported, never
 * thrown, so it cannot stop a start (the self-test then fails closed).
 */
export async function reconcileBwrapProfile(deps: ProfileDeps, enabled: boolean): Promise<ProfileOutcome> {
  const fs = deps.fs ?? liveProfileFs;
  const present = fs.exists(BWRAP_APPARMOR_PATH);

  if (!enabled) {
    if (!present) return "absent";
    const r = await deps.runner.run(["apparmor_parser", "-R", BWRAP_APPARMOR_PATH]);
    if (r.exitCode !== 0) deps.log(`apparmor: unloading burrow-bwrap failed (exit ${r.exitCode})`);
    fs.remove(BWRAP_APPARMOR_PATH);
    deps.log("apparmor: no sandboxed agent is up; removed the burrow-bwrap profile");
    return "removed";
  }

  if (!usernsRestricted(fs)) return "not_restricted";
  if (present && fs.read(BWRAP_APPARMOR_PATH) === BWRAP_APPARMOR) return "kept";
  fs.write(BWRAP_APPARMOR_PATH, BWRAP_APPARMOR);
  const r = await deps.runner.run(["apparmor_parser", "-r", BWRAP_APPARMOR_PATH]);
  if (r.exitCode !== 0) deps.log(`apparmor: loading burrow-bwrap failed (exit ${r.exitCode})`);
  else deps.log("apparmor: a sandboxed agent needs it; loaded the burrow-bwrap profile");
  return "written";
}

/**
 * Keeps the profile in line with the agents, one reconcile at a time. Commands
 * for different agents run at once, so an agent being started is held here:
 * its unit is not up yet, and another agent's stop must not take the profile
 * away from under it.
 */
export class BwrapProfile {
  private readonly starting = new Map<string, number>();
  private tail: Promise<unknown> = Promise.resolve();

  constructor(
    private readonly deps: ProfileDeps,
    /** Whether some sandboxed agent is up now (agents.ts `sandboxedAgentsUp`). */
    private readonly someoneUp: () => Promise<boolean>,
  ) {}

  /** Never throws: a failure is logged, and the sandbox's self-test decides. */
  reconcile(): Promise<void> {
    const run = async (): Promise<void> => {
      try {
        const up = await this.someoneUp();
        // Read after the wait: a start may have begun meanwhile.
        await reconcileBwrapProfile(this.deps, up || this.starting.size > 0);
      } catch (e) {
        this.deps.log(`apparmor reconcile failed: ${String(e)}`);
      }
    };
    const next = this.tail.then(run);
    this.tail = next;
    return next;
  }

  /** Run `start` for a sandboxed agent with the profile loaded, and kept until `start` returns. */
  async whileStarting<T>(agentId: string, start: () => Promise<T>): Promise<T> {
    this.starting.set(agentId, (this.starting.get(agentId) ?? 0) + 1);
    try {
      await this.reconcile();
      return await start();
    } finally {
      const left = (this.starting.get(agentId) ?? 1) - 1;
      if (left > 0) this.starting.set(agentId, left);
      else this.starting.delete(agentId);
    }
  }
}
