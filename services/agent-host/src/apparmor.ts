/**
 * The AppArmor profile that lets bwrap create user namespaces, written only
 * while an `openai_compatible` agent is enabled on this host (core task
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
 *   - enabled: some agent on this host runs the sandboxed harness (its env
 *     file names `openai_compatible`): the profile is written and loaded;
 *   - otherwise (none ever, or the last one switched to another harness or
 *     its env file is gone): the profile is unloaded and removed, and a host
 *     that never had one is left exactly as it was.
 *
 * Only on a `full_machine` host, and only where the sysctl restricts user
 * namespaces; a contained host's container has no AppArmor of its own to
 * change. The sandbox's own self-test still decides whether an agent starts.
 *
 * {@link reconcileBwrapProfile} runs at boot and after every agent start (a
 * start is the only command that changes which harness an agent runs).
 * The installer's setup script no longer writes the profile.
 */
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import type { Runner } from "./exec.ts";
import { SANDBOXED_HARNESS } from "./ids.ts";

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

/** True when some known agent's env names the sandboxed harness. Pure over its inputs. */
export function sandboxedAgentEnabled(agentIds: string[], readEnv: (id: string) => Record<string, string> | null): boolean {
  return agentIds.some((id) => readEnv(id)?.BURROW_AGENT_HARNESS === SANDBOXED_HARNESS);
}

/** Whether the kernel restricts unprivileged user namespaces (the sysctl reads 1). */
export function usernsRestricted(fs: ProfileFs): boolean {
  return (fs.read(USERNS_SYSCTL) ?? "0").trim() === "1";
}

/**
 * Make the profile match `enabled`: written and loaded while a sandboxed
 * agent is enabled (and the sysctl restricts user namespaces), unloaded and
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
    deps.log("apparmor: no sandboxed agent is enabled; removed the burrow-bwrap profile");
    return "removed";
  }

  if (!usernsRestricted(fs)) return "not_restricted";
  if (present && fs.read(BWRAP_APPARMOR_PATH) === BWRAP_APPARMOR) return "kept";
  fs.write(BWRAP_APPARMOR_PATH, BWRAP_APPARMOR);
  const r = await deps.runner.run(["apparmor_parser", "-r", BWRAP_APPARMOR_PATH]);
  if (r.exitCode !== 0) deps.log(`apparmor: loading burrow-bwrap failed (exit ${r.exitCode})`);
  else deps.log("apparmor: a sandboxed agent is enabled; loaded the burrow-bwrap profile");
  return "written";
}
