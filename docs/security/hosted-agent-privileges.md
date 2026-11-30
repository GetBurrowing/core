# Hosted agent privileges (full_machine droplets)

Task 01a22e44. Stage 1: measurement and inventory. Stage 2: options, a
recommendation and a follow-up build ticket draft.

Every citation below is to core `origin/main` at `549fdf0f` unless it names
another repository. Nothing in this document prints, quotes or summarises a
secret value; it records file names, owners, modes, group lists and exit codes
only. The executor did not SSH to any hosted droplet, customer install or operator
production host. The executor's own probing ran on a throwaway VM on the test
rig, which was then torn down. The live read-only checks ran on the operator's
non-customer canary install, done by the infra operator (section 3).

## Summary

- Hosted droplets render the `full_machine` agents profile
  (burrow-cloud `lib/burrow_cloud/installs/render.ex:170`; core fixture
  `deployment/installer/tests/render_fixtures/do-droplet.toml:53-54`).
- `full_machine` writes `/etc/sudoers.d/burrow-agents`, mode 0440, granting
  every member of group `burrow-agents` passwordless sudo for every command.
  Every native agent's OS user has `burrow-agents` as its primary group.
- So every native agent on a hosted droplet is root on that droplet, and can
  read `/opt/burrow/secrets.env` (core-platform's secrets, including the
  Postgres password and the Vault master key) and `/etc/burrow-agent-host.env`
  (`AGENT_HOST_TOKEN`). Both files are 0600 root, so the ONLY path to them is
  the sudo grant. Measured on a booted render: `sudo -n test -r
  /opt/burrow/secrets.env` exits 0 for an agent user, and a plain `test -r`
  exits 1.
- Agent users are NOT in the `docker` group, so the docker socket is not a
  second, independent path to root today.
- The only things that rely on agents having sudo are the agents' own work
  (`sudo apt-get install`, `sudo systemctl`) and the identity text that tells
  them they may. No Burrow component, installer step or harness self-update
  needs the agent user to have sudo. See the inventory.

## Rendered sudoers grant

The single grant line, byte-for-byte as rendered into cloud-init user-data for
`do-droplet.toml` (`deployment/installer/burrow_install/agents.py:64`, copied
from `services/agent-host/packaging/sudoers-burrow-agents:5`; golden
`deployment/installer/tests/golden/do-droplet/user-data:76`).
`deployment/installer/tests/test_hosted_agent_privileges.py` fails if this line
and the render disagree.

```sudoers
%burrow-agents ALL=(ALL) NOPASSWD:ALL
```

## Measurement

### 1. Render (dev workstation, 2026-11-30)

Command, from the repository root at `549fdf0f`:

```sh
out=$(mktemp -d)
PYTHONPATH=deployment/installer python3 -m burrow_install render \
  deployment/installer/tests/render_fixtures/do-droplet.toml \
  --registry-auth deployment/installer/tests/render_fixtures/do-droplet-registry-auth.json \
  --out "$out"
```

(`images.source = "registry"` in that fixture refuses to render without a pull
credential; the fixture directory carries a fake one, the same file the golden
test uses.)

Result:

- The redacted render (`build(...).redacted()`, the form the golden test
  compares) is byte-identical to `tests/golden/do-droplet/` for all eight files.
- The unredacted CLI render differs from the golden `user-data` in 39 lines.
  Classified by key name only (values never printed): every differing line is a
  generated secret value (`AGENT_HOST_TOKEN` twice, `SECRET_KEY_BASE`,
  `POSTGRES_PASSWORD`, `VAULT_MASTER_KEY`, and the other `secrets.env` keys) or
  the registry-auth placeholder. No structural difference.

write_files entries in the rendered `user-data` with a restrictive mode
(path, owner, mode):

| Path | Owner | Mode | Golden user-data line | Holds |
| --- | --- | --- | --- | --- |
| `/etc/burrow-agent-host.env` | root:root | 0600 | 20-22 | `AGENT_HOST_TOKEN`, profile, core URL |
| `/etc/sudoers.d/burrow-agents` | root:root | 0440 | 68-76 | the grant above |
| `/opt/burrow/secrets.env` | root:root | 0600 | 578-580 | core-platform's secrets (DB, Vault, signing keys) |
| `/root/.docker/config.json` | root:root | 0600 | 612-614 | the registry pull credential |

Every other write_files entry is 0644 or 0755.

### 2. Throwaway VM (test rig, 2026-11-30)

The render above was booted with `deployment/installer/proof/vm-up.sh` (QEMU/KVM
inside rootless podman, Ubuntu 24.04 cloud image, 8 GB, 4 vCPU). cloud-init
wrote every file. The agent-host setup unit failed as expected (the fixture's
registry credential is fake, so the agent-host image cannot be pulled), so no
real agent started. Instead, the group and an agent user were created by the
same path the setup script and the agent host use
(`agents.py` `setup_script`: `groupadd --system burrow-agents`;
`services/agent-host/src/users.ts:73`: `useradd --create-home --home-dir ...
--shell /bin/bash --gid burrow-agents ...`), with user name `agent-probe01`.

As `agent-probe01`:

| Command | Result |
| --- | --- |
| `id` | `uid=1001(agent-probe01) gid=988(burrow-agents) groups=988(burrow-agents)` |
| `sudo -n true; echo rc=$?` | `rc=0` |
| `ls -l /opt/burrow/secrets.env /etc/burrow-agent-host.env` | both `-rw------- root root` |
| `ls -l /etc/sudoers.d/` | `Permission denied` (directory is 0750 root) |
| `sudo -n test -r /opt/burrow/secrets.env; echo rc=$?` | `rc=0` (readable through sudo) |
| `test -r /opt/burrow/secrets.env; echo rc=$?` | `rc=1` (not readable without sudo) |
| `id -nG` | `burrow-agents` (no `docker`) |
| `test -w /var/run/docker.sock; echo rc=$?` | `rc=1` (socket is `srw-rw---- root docker`) |

As the rig's `ubuntu` user (root via the rig, not the agent):

| Command | Result |
| --- | --- |
| `getent group burrow-agents` | `burrow-agents:x:988:` (agents are members by primary gid) |
| `stat -c '%n %U:%G %a' ...` | `secrets.env root:root 600`, `burrow-agent-host.env root:root 600`, `sudoers.d/burrow-agents root:root 440` |
| `sudo -l -U agent-probe01` | `(ALL) NOPASSWD: ALL` |
| `visudo -cf /etc/sudoers.d/burrow-agents` | `parsed OK` |
| control: a user NOT in `burrow-agents`, `sudo -n true` | `rc=1` |

The control shows the rc=0 comes from the group grant, not from a default
Ubuntu rule. The VM was torn down with `vm-down.sh` (0 resources left) and the
scratch render, which held throwaway generated secrets, was deleted.

What this proves: what a NEW hosted droplet gets. On its own it does not prove
what an EXISTING hosted droplet has, because core's updater cannot rewrite host
files and a droplet keeps whatever its first-boot render wrote. Sections 3 and
4 cover existing droplets.

### 3. Live measurement on the non-customer canary install (infra operator)

Run by the infra operator (Dalton) on a non-customer hosted install only. The
executor did not run these and did not connect to any hosted droplet. Every command is read-only, and none prints a file's contents or an
environment: the output is names, owners, modes, group lists and exit codes.
Replace `<agent user>` with one native agent's OS user (`agent-<short id>`,
from `getent group burrow-agents` or `ls /home`).

```sh
getent group burrow-agents
stat -c '%n %U:%G %a' /opt/burrow/secrets.env /etc/burrow-agent-host.env /etc/sudoers.d/burrow-agents
sudo -l -U <agent user>
# then as the agent user (e.g. sudo -u <agent user> -H bash):
id
sudo -n true; echo rc=$?
ls -l /etc/sudoers.d/ /opt/burrow/secrets.env /etc/burrow-agent-host.env
sudo -n test -r /opt/burrow/secrets.env; echo rc=$?
id -nG
```

Live results. The infra operator (Dalton) ran these on the operator's own canary hosted
install `zz-export-canary-1124` (provisioned 2026-11-24, not a customer
install), as root over SSH, read-only, on 2026-11-30 at 21:12 UTC. The executor
did not connect to it.

| Command | Result | Run by / when |
| --- | --- | --- |
| `getent group burrow-agents` | `burrow-agents:x:987:` (no members) | infra operator (Dalton), 2026-11-30 21:12 UTC |
| `stat -c ... secrets.env` | `/opt/burrow/secrets.env root:root 600` | infra operator (Dalton), 2026-11-30 21:12 UTC |
| `stat -c ... burrow-agent-host.env` | `/etc/burrow-agent-host.env root:root 600` | infra operator (Dalton), 2026-11-30 21:12 UTC |
| `stat -c ... sudoers.d/burrow-agents` | `root:root 440`, mtime 2026-11-24 17:04:50 (written at first boot) | infra operator (Dalton), 2026-11-30 21:12 UTC |
| grant line in `/etc/sudoers.d/burrow-agents` | `%burrow-agents ALL=(ALL) NOPASSWD:ALL` (byte-identical to the render) | infra operator (Dalton), 2026-11-30 21:12 UTC |
| `visudo -cf /etc/sudoers.d/burrow-agents` | passes | infra operator (Dalton), 2026-11-30 21:12 UTC |
| `getent group docker` | `docker:x:112:` (no members) | infra operator (Dalton), 2026-11-30 21:12 UTC |
| `sudo -l -U <agent user>` | not run live: the canary has no native agent. Proven on the fresh VM with a byte-identical grant line; no probe user was added to the live droplet, because that would be a write and would add nothing. | |
| `id` (agent) | not run live: the canary has no native agent. Proven on the fresh VM with a byte-identical grant line; no probe user was added to the live droplet, because that would be a write and would add nothing. | |
| `sudo -n true` rc (agent) | not run live: the canary has no native agent. Proven on the fresh VM with a byte-identical grant line; no probe user was added to the live droplet, because that would be a write and would add nothing. | |
| `ls -l ...` (agent) | not run live: the canary has no native agent. Proven on the fresh VM with a byte-identical grant line; no probe user was added to the live droplet, because that would be a write and would add nothing. | |
| `sudo -n test -r /opt/burrow/secrets.env` rc (agent) | not run live: the canary has no native agent. Proven on the fresh VM with a byte-identical grant line; no probe user was added to the live droplet, because that would be a write and would add nothing. | |
| `id -nG` (agent; is `docker` listed?) | not run live: the canary has no native agent. Proven on the fresh VM with a byte-identical grant line; no probe user was added to the live droplet, because that would be a write and would add nothing. | |

The agent-user rows are proven by group membership. The grant is to the group
`burrow-agents`, and every native agent's OS user has that group as its
primary group (`services/agent-host/src/users.ts:73`). The canary's grant line,
its mode (0440) and its `visudo` result all match the throwaway VM in section
2. On that VM, a member of the group got `sudo -n true` rc=0 and
`sudo -n test -r /opt/burrow/secrets.env` rc=0. So the first native agent
created on the canary would get the same results. The canary's `docker` group
has no members, which matches the render: agent users are not added to it.

### 4. Age of the grant: every hosted droplet carries it

- **bb6cd1f78 (2026-10-14), "Native agents at parity with federated:
  install-managed runtimes (Hetzner single-host first)":** brought the
  passwordless grant in with native agents. At that commit the group was named
  `suite-agents` (`%suite-agents ALL=(ALL) NOPASSWD:ALL`, in
  `services/agent-host/packaging/sudoers-suite-agents`). The Burrow rename
  changed it to `burrow-agents` later.
- **dd3dd0efa (2026-10-30), "One-click Burrow install on DigitalOcean":**
  shipped the hosted droplet path, whose first `do-droplet` golden already
  contains `%burrow-agents ALL=(ALL) NOPASSWD:ALL` and which rendered
  `profile = "full_machine"`.

Both commits are ancestors of `origin/main`; I checked them with
`git show --no-patch`. No hosted droplet predates the grant or the
`burrow-agents` name, so the whole hosted fleet carries the same line, and the
canary confirms it on a live droplet.

## What root on the droplet reaches

Beyond the two secrets files, an agent that is root reaches:

- the docker socket (`/var/run/docker.sock`, root:docker 0660) and so every
  container, including core-platform's environment and core-postgres;
- core-postgres directly: it publishes no host port (golden
  `compose.yaml` publishes only Caddy's 80/443), but a root process reaches
  container addresses on the compose bridge, and the password is in
  `secrets.env`;
- the registry pull credential (`/root/.docker/config.json`, 0600);
- every other agent's home and env file (`/etc/burrow-agents/<id>.env`, 0600,
  owned by that agent: `services/agent-host/src/agents.ts:12`);
- the install's internal TLS root key under `/opt/burrow/tls` when
  `tls = internal`.

Without sudo, an agent reaches none of these: it is not in `docker` (measured
above), the secrets files are 0600 root, and per-agent env files are owned by
their own agent.

## Inventory: what relies on the agent user having sudo

`git grep -n -i sudo origin/main -- deployment/installer services/agent-host
apps/platform/lib/platform/agents apps/platform/lib/platform/agent_host`, plus
burrow-cli `origin/main` at `d3f69bf`. Each hit is classified by WHO runs the
command; "relies on agent sudo" means it breaks if the agent user loses sudo.

| Thing | Relies on agent sudo? | file:line |
| --- | --- | --- |
| The grant itself (sudoers file, rendered for full_machine) | is the grant | `deployment/installer/burrow_install/agents.py:59-65`, `:262`; `services/agent-host/packaging/sudoers-burrow-agents:5` |
| Agents' own `sudo apt-get install` / `sudo systemctl` for their work | YES (the stated reason for the grant) | `deployment/installer/burrow_install/agents.py:6-8`; `services/agent-host/README.md:68-70` |
| Agent identity text: "You may use sudo, install packages, and run your own services" | YES (text promises it; must change with the grant) | `apps/platform/lib/platform/agents/native_agents.ex:594`, `:610` |
| Agent-file edits treated as root-equivalent because the agent has sudo | No (a consequence, not a dependency; the guard stays correct without sudo) | `apps/platform/lib/platform/agents/native_agents.ex:41-43` |
| Agent host daemon (users, units, env files, docker calls) | No: root systemd service | `services/agent-host/packaging/burrow-agent-host.service`; `services/agent-host/src/users.ts:73` |
| First-boot setup and `install-tools.sh` (node, bun, Claude Code, Codex, burrow CLI into `/usr/local`) | No: root oneshot unit | `deployment/installer/burrow_install/agents.py:183-255 (`setup_unit`, `setup_script`)`; `services/agent-host/packaging/install-tools.sh:57-71` |
| Chromium snap install and refresh | No: setup script as root, then snapd | `deployment/installer/burrow_install/agents.py:251-253` |
| Claude Code self-update | No: disabled (`DISABLE_AUTOUPDATER=1`), `/usr/local` not agent-writable | `services/agent-host/packaging/burrow-agent@.service:16`; `services/agent-host/packaging/install-tools.sh:57-58`; `services/agent-host/src/claude_login.ts:142` |
| Codex CLI update | No: pinned by `versions.env`, installed as root into `/usr/local`; agents cannot write it | `services/agent-host/packaging/install-tools.sh:59` |
| burrow CLI (`burrow update`) | No: burrow-cli never uses sudo by design; on a droplet it lives in root-owned `/usr/local/bin`, so an agent's `burrow update` fails rather than escalating | burrow-cli `README.md:48`, `install.sh:386`, `src/commands/update.ts:9`; core `install-tools.sh:68-71` |
| `[agents] full_root` destructive admin tools | No: executed by the root agent-host daemon, gated by the manifest flag | `apps/platform/lib/platform/admin/tools.ex:30-31`; `services/agent-host/src/main.ts:78` |
| Core updater / bootstrap (`sudo docker run ... bootstrap.sh`) | No: an operator command run as root | `deployment/installer/updater/bootstrap.sh:7-8`, `:58`; comment acknowledging agent sudo at `:201` and `updater/burrow_update.py:20` |
| suite-to-burrow migration and rollback (rename sudoers file) | No: operator scripts run as root; they move the grant, they do not use it | `deployment/installer/migrate/suite-to-burrow.sh:192-198`, `:334-344`; `migrate/burrow-to-suite-rollback.sh:110-112` |
| Proof rig `sudo` calls | No: the rig's `ubuntu` user | `deployment/installer/proof/preload.sh:60-100`, `proof/meetings.sh:209-262`, `proof/README.md:40` |
| Mac setup `sudo pmset` (`needs_sudo`) | No: a human step on a Mac install | `deployment/installer/burrow_install/setup/steps.py:799-800` |
| `contained` profile: agents have sudo INSIDE the agent-host container | No (container root; a boundary only under rootless podman, not rootful docker) | `services/agent-host/Dockerfile:7-10`, `:41-42`; `deployment/installer/burrow_install/registry.py:1823`; `burrow_install/agents.py:276-286` |

Pinned by existing tests: `deployment/installer/tests/test_agents_render.py`
`FullMachineTest.test_sudoers_is_0440_and_exactly_the_group_grant` (line 228)
and `ContainedTest.test_no_sudoers_and_no_agent_host_unit_on_the_host`
(line 437).

Interactions for stage 2 to weigh (not inventory items on main): the operator
support access work (task 01a1b362, not merged) renders support SSH trust and a
repair shell on the same droplets; the credits step 3 design (task 01a22e24)
accepts that a root agent can read the `bgw_` token.

## Options

The question is what native agents on a hosted (`full_machine`) droplet should
be allowed to do as root. "Inventory row" below means a row of the inventory
table above. Facts that hold for every option:

- Core's updater (`/opt/burrow/bin/burrow-update`) moves core's image only. The
  host files it would need to change are cloud-init `write_files`, and core
  cannot write them (golden `user-data:55-60`, the `updater.env` comment:
  "Core cannot write it"). So a change to `full_machine_files`
  (`agents.py:258-270`) reaches NEW droplets through a re-render and nothing
  else.
- The agent-host setup unit does reach existing droplets. It is a root oneshot
  that runs at every boot. It pulls the agent-host image, copies
  `/opt/burrow/agent-host` out of it and runs that copy's
  `packaging/install-tools.sh` (`agents.py:209-255`). So an agent-host IMAGE
  change can change host files on an existing droplet the next time that unit
  runs: at the next reboot, or after an operator runs
  `systemctl restart burrow-agent-host-setup.service`. The daemon is already
  root on the host, so this channel grants no new privilege.
- Agent users are not in the `docker` group (measured above;
  `services/agent-host/src/users.ts:73` passes only `--gid burrow-agents`).
  Without sudo, the docker socket gives them no path to root. Any option that
  removes sudo must also pin that agents stay out of `docker`, or a later
  `usermod -aG docker` quietly brings root back.
- Agents keep `systemctl --user` and `crontab` without sudo, because the agent
  host enables lingering for each agent user (`users.ts:108`).

### Option A: no sudo

Drop `/etc/sudoers.d/burrow-agents` from `full_machine_files`
(`agents.py:262`).

- **What breaks:** two inventory rows. Agents' own `sudo apt-get install` and
  `sudo systemctl` stop working (`agents.py:6-8`). The identity text
  (`native_agents.ex:594`, `:610`) becomes false and has to change. Nothing in
  Burrow itself breaks: the daemon, setup, tool installs, chromium, the
  `full_root` admin tools and the updater are all root without the agent
  (inventory rows marked "No").
- **What the customer loses:** agents cannot install system packages, write
  `/etc`, or run system services. They still get user-space installs
  (`~/.local`, npm or bun without `-g`, `uv`, `pip --user`), user services
  (`systemctl --user`) and cron. An operator can still install a system
  package for an agent.
- **Migrating existing droplets:** new droplets get it from a re-render
  (`agents.py` plus the goldens). Existing droplets need an agent-host image
  change: a step in `install-tools.sh` (or the daemon at start) that, on
  `full_machine` only, removes `/etc/sudoers.d/burrow-agents`. That step takes
  effect when the setup unit next runs. For each existing droplet, the infra
  operator then either reboots it or restarts `burrow-agent-host-setup.service`,
  and checks it with the read-only command list above. No re-render of an
  existing droplet is needed.
- **One migration path covers the whole fleet.** Every hosted droplet has the
  same sudoers file. The grant predates the DigitalOcean path (section 4), and
  the canary matches the render byte for byte (section 3). So there is no older
  variant to detect or handle separately.
  - Agent identity files are stored rows that core rewrites on every start
    (`native_agents.ex:36-40`). Existing agents keep the old "you may use sudo"
    text until those rows are edited, so the build should rewrite that line
    once.
- **Residual risk:** `secrets.env` and `burrow-agent-host.env` are 0600 root,
  so an agent cannot read them. The only remaining paths are a local kernel or
  setuid privilege escalation, or a compromise of the root agent-host daemon.
  For `bgw_`, the "root agent imitates the relay" gap from the credits step 3
  design (task 01a22e24) closes. An agent can still read a token placed in its
  OWN env file (`/etc/burrow-agents/<id>.env` is 0600 and owned by that agent,
  `agents.ts:12`), and that case is bounded by the spend cap. Other agents'
  homes (0700) and env files also stop being readable, so agents become
  separated from each other as well, not only from the host.
- **Cost on a 4-8 GB droplet:** none. It removes a file.

### Option B: sudo limited to a named command list

Replace `NOPASSWD:ALL` with `NOPASSWD: <commands>`.

Most likely entries escalate to full root, so a list is safe only if it
contains none of these:
- **`apt-get` / `apt` / `dpkg`:** package maintainer scripts run as root, a
  local `.deb` can be installed, and `-o` options such as
  `APT::Update::Pre-Invoke` run arbitrary commands.
- **`systemctl`:** a unit's `ExecStart` runs as root, and `systemctl edit` or
  `link` installs one.
- **`snap`:** `--dangerous` and classic-confinement snaps install root code.
- **`docker`:** `docker run -v /:/host` is root.
- **Any editor or pager (`vi`, `nano`, `less`, `sudoedit` on a path outside
  the agent's own files):** a shell escape, or an edit of `/etc/sudoers.d`.

Any of these binaries with arguments is listed under GTFOBins.

What is left that is actually safe: root-owned wrapper scripts that take no
free-form arguments. For example, `burrow-agent-apt-install <name>` installs
only names from a fixed allow-list, from the Ubuntu archive, with no options.
Even then, installing an allow-listed package runs its maintainer scripts as
root. So each package added to the list is a security review.

- **What breaks:** the same two inventory rows as Option A, except for what the
  wrapper re-allows.
- **What the customer loses:** nearly as much as under Option A. An agent can
  install only the packages Burrow chose ahead of time.
- **Migrating existing droplets:** as for Option A (image change plus a setup-unit
  run), plus the wrapper and its allow-list in the image.
- **Residual risk:** every allow-list entry and every wrapper bug is a path to
  `secrets.env`, `burrow-agent-host.env` and `bgw_`. Failures are silent: a
  single unsafe entry restores full root.
- **Cost:** no runtime cost. The maintenance cost is ongoing, because every
  package request becomes a review.

### Option C: agents in a sandbox with sudo inside it and no access to `/opt/burrow`

#### C1: the existing `contained` profile under rootful docker (today's droplet runtime)

Hosted droplets run rootful docker: cloud-init installs `docker.io`
(golden `user-data:7`), and the stack is a compose project. Under rootful
docker, `contained` runs the agent host's systemd with the HOST cgroup
namespace mounted read-write. `systemd_init_compose` documents this as
"network and filesystem containment ... and NOT a privilege boundary"
(`agents.py:276-286`). So root inside it is close to root on the host.

- **What breaks:** nothing from the inventory. Agents keep sudo inside the
  container (`services/agent-host/Dockerfile:7-10`).
- **What the customer loses:** host-level work. Agents' services and packages
  live inside the container, and they lose access to the host's chromium snap
  and other host tools.
- **Migrating existing droplets:** a profile change. That means burrow-cloud
  `lib/burrow_cloud/installs/render.ex:170` plus a re-render, which an existing
  droplet cannot pick up. Each droplet needs an operator migration: stop the
  host agent host, move agent homes into the container's volume, and remove the
  host units and the sudoers file.
- **Residual risk:** the secrets files are not mounted into the container. But
  a container root with a writable host cgroup tree is not a boundary, so
  `secrets.env`, `burrow-agent-host.env` and `bgw_` are still reachable by an
  escape. Agents can also read each other's homes and env files inside the
  container.
- **Cost:** one systemd container. Its overhead is small next to the harnesses
  themselves (not measured on a droplet).

C1 alone is not a fix.

#### C2: `contained` under rootless podman, or docker with userns-remap

Rootless podman is the measured `contained` profile on the reference install:
"container root is not host root" (`agents.py:282-283`,
`services/agent-host/Dockerfile:7-10`).
- **Rootless podman on a droplet:** podman would run alongside rootful docker,
  with the agent-host container rootless under a dedicated host user. Agents
  reach core through Caddy at the public URL, as they do today.
- **Docker userns-remap:** this is daemon-wide, so it would remap
  core-postgres's and core-platform's volumes too. That is a much larger
  migration than adding podman.

The rest applies to both:
- **What breaks:** nothing from the inventory; agents keep sudo inside the
  container.
- **What the customer loses:** the same as C1.
- **Migrating existing droplets:** the same as C1 (render.ex profile, a
  re-render for new droplets, a per-droplet operator migration). C2 also needs
  podman installed and a host user with subuid/subgid ranges.
- **Residual risk:** a kernel user-namespace escape is the path to host
  secrets. `secrets.env` and `burrow-agent-host.env` are otherwise out of reach.
  Inside the container agents are root over each other, so one agent can read
  another agent's `bgw_`, though not the host's secrets.
- **Cost:** podman, plus rootless networking (pasta). Memory overhead is
  modest, but it adds a second container runtime to a 4 GB droplet. Not
  measured.

#### C3: a VM or microVM per agent

- **What breaks:** nothing from the inventory; agents keep sudo inside their
  own VM.
- **What the customer loses:** nothing functionally. It is the strongest
  boundary of the options.
- **Migrating existing droplets:** a new runtime in the agent host. Each agent's
  home moves into its VM disk.
- **Residual risk:** hypervisor escape only. Agents are separated from each
  other too.
- **Cost:** each agent needs its own kernel plus its harness (node-based Claude
  Code or Codex), roughly 0.5-1 GB per agent. On a 4 GB droplet that also runs
  core, Postgres, memory and embeddings, that is one agent at most. It also
  needs nested KVM, which we have not measured as available on DigitalOcean
  droplets.

C3 is the right shape only as a separate product tier.

### Interactions

- **Operator support access (task 01a1b362, not merged; its ADR 0059 on that
  branch):** the repair path is an SSH certificate for principal
  `support-<INSTALL_ID>`, admitted by a host principals command that reads
  `/var/lib/burrow-support/state.json`, and "a repair session is root on the
  host". It does not use the `burrow-agents` grant, so Options A, B and C do not
  break it. While agents are root, an agent could rewrite that state file or
  sshd's configuration and admit or forge a session. Option A closes that only
  if the state file and sshd configuration are not writable by agent users; the
  follow-up must check this against that branch.
- **Credits step 3 (task 01a22e24):** see Recommendation.

## Recommendation

Adopt Option A on hosted droplets now: remove the sudoers grant from
`full_machine`, pin that agents are not in `docker`, and migrate existing
droplets with an agent-host image change plus one setup-unit run per droplet.
Offer C2 later only if customers need agents with root-level installs.

Reasoning:
- A is the only option that closes the path from an agent to `secrets.env`
  with no new runtime and no droplet re-provisioning.
- B carries A's loss plus a standing review burden, and it fails open on one
  bad entry.
- C1 is not a boundary on today's rootful-docker droplets.
- C2 is sound but costs a second runtime and a per-droplet migration.
- C3 does not fit a 4-8 GB droplet.

What the `bgw_` acceptance covers, and what it does not:
- **Covers:** the infra operator (Dalton) accepted on 2026-11-30 that an agent
  can read a `bgw_` usage-gateway token, because the token's damage is bounded
  by a spend cap. That covers `bgw_` only.
- **Does not cover:** none of the following has a spend cap, and today every
  one is readable by any agent through sudo. Option A takes them out of an
  agent's reach.

| Secret | Where on the droplet | Who can use it |
| --- | --- | --- |
| `POSTGRES_PASSWORD`, `DATABASE_URL`, `MEMORY_DB_PASSWORD`, `MEMORY_DATABASE_URL` | `secrets.env` | Whoever holds them reads and writes every customer's data and the audit log |
| `VAULT_MASTER_KEY`, `ENCRYPTION_KEY` | `secrets.env` | Whoever holds them decrypts what core stores encrypted: integration and mail-account credentials, and agent logins |
| `SECRET_KEY_BASE`, `ATTACHMENT_SIGNING_KEY`, `MEETING_GUEST_SIGNING_KEY`, `MEETING_CALENDAR_SIGNING_KEY` | `secrets.env` | Whoever holds them forges sessions, signed attachment URLs and meeting links |
| `OIDC_CLIENT_SECRET`, `POCKET_ID_API_KEY` | `secrets.env` | Whoever holds them controls sign-in |
| `VAPID_PRIVATE_KEY` | appended to `secrets.env` by `burrow-vapid` (golden `user-data:346-379`) | Whoever holds it sends push notifications as the install |
| `SYSTEM_SMTP_*`, where set | core's environment (`apps/platform/config/runtime.exs:572-586`) | Whoever holds them sends mail as the install |
| `STATIC_API_KEY`, `MEMORY_API_KEY`, `MEMORY_SERVICE_API_KEY`, `FILES_SERVICE_TOKEN` | `secrets.env` | Whoever holds them calls internal services |
| `AGENT_HOST_TOKEN` | `secrets.env` and `burrow-agent-host.env` | Whoever holds it impersonates the agent host to core |
| registry pull credential | `/root/.docker/config.json` | Whoever holds it pulls images from the registry |

## Follow-up build ticket (DRAFT, not filed)

This is a draft for Brosnan to file as a task. It has not been created.

**Title:** Hosted droplets: native agents get no sudo (remove the
`burrow-agents` sudoers grant from `full_machine`)

### Wrong if

The build is wrong if any of these holds, measured as an agent user (`sudo -u
<agent user> -H bash`) with the read-only command list in this document:

- On a FRESH hosted droplet rendered after the build:
  - `sudo -n true; echo rc=$?` prints `rc=0`;
  - `sudo -n test -r /opt/burrow/secrets.env; echo rc=$?` prints `rc=0`;
  - `test -r /opt/burrow/secrets.env; echo rc=$?` prints `rc=0`;
  - `id -nG` lists `docker`.
- On the non-customer hosted test install, after its migration, any of the
  checks above.
- `deployment/installer/tests/test_hosted_agent_privileges.py`
  `HostedAgentPrivilegesTodayTest.test_hosted_agents_have_passwordless_sudo_for_all_today`
  still passes unchanged. It pins today's grant and must be flipped, not
  deleted.
- An agent on the test install can no longer run `systemctl --user` or
  `crontab -l`. That would mean the build removed more than sudo.

### Prescription

1. Change `deployment/installer/burrow_install/agents.py`:
   - remove `SUDOERS_PATH` from `full_machine_files` (line 262);
   - update the module docstring (lines 6-22) and the `SUDOERS` comment.
   - Keep `services/agent-host/packaging/sudoers-burrow-agents` for the
     `contained` image (`services/agent-host/Dockerfile:41-42`), where sudo is
     inside the container; update its comment to say so.
   - burrow-cloud `lib/burrow_cloud/installs/render.ex:170` does not change,
     because the profile stays `full_machine`. Change it only if the build
     picks C2 instead.
2. Regenerate the goldens that carry the grant: `tests/golden/do-droplet`,
   `do-droplet-8gb`, `do-droplet-meetings` and `single-host-agents-full`
   (`BURROW_INSTALL_UPDATE_GOLDEN=1`), plus
   `tests/fixtures/bootstrap/do-droplet-user-data`. Update
   `tests/test_agents_render.py`
   `FullMachineTest.test_sudoers_is_0440_and_exactly_the_group_grant` to
   assert the file is absent from `full_machine`.
3. Flip `tests/test_hosted_agent_privileges.py`:
   - `test_hosted_agents_have_passwordless_sudo_for_all_today` becomes an
     assertion that the hosted render has no `/etc/sudoers.d/burrow-agents`;
   - update this document's `sudoers` block and measurement sections;
   - add a test that no rendered or agent-host code adds an agent user to
     `docker` (`users.ts:73` keeps `--gid` only, with no `-G`).
4. Change the agent-host image: in `services/agent-host/packaging/install-tools.sh`
   or the daemon's start, on `AGENT_HOST_PROFILE=full_machine` only, remove
   `/etc/sudoers.d/burrow-agents` if present. This is how existing droplets
   migrate, since core's updater cannot write host files.
5. Update the identity text: `apps/platform/lib/platform/agents/native_agents.ex:594`,
   `:610` should say agents install user-space tools and run user services,
   with system packages going through the install's operator. Rewrite the
   stored identity file of existing agents once.
6. Check against the support access branch (task 01a1b362) that
   `/var/lib/burrow-support/state.json` and sshd's configuration are not
   writable by `burrow-agents`.

**Migration of existing droplets:** every hosted droplet has the same grant
line (section 4), so this one path covers the fleet. Release the agent-host
image. Then the
infra operator, first on the non-customer test install, restarts
`burrow-agent-host-setup.service` (or reboots), runs the read-only command
list as root and as an agent user, and records the results in this document.
After that, the same steps run on customer droplets in a scheduled window.

**Constraints:**
- Measure on the non-customer hosted test install first.
- Stay read-only on customer installs until the rollout is approved.
- No SSH to customer or operator production hosts by an executor.
- Never print a secret value: names, owners, modes and exit codes only.
- Do not change the `contained` profile's in-container sudo.

## Pinned test

`deployment/installer/tests/test_hosted_agent_privileges.py`,
`HostedAgentPrivilegesTodayTest.test_hosted_agents_have_passwordless_sudo_for_all_today`,
asserts today's state on the `do-droplet.toml` render: the sudoers file exists,
is 0440 and its grant is exactly the line above; both secrets files are 0600;
and the line quoted in this document equals the rendered line. A build that
narrows or removes the grant must flip that test and update this document.
