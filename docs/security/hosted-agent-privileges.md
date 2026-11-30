# Hosted agent privileges (full_machine droplets)

Task 01a22e44, stage 1: measurement and inventory. Stage 2 adds options, a
recommendation and a follow-up ticket draft.

Every citation below is to core `origin/main` at `549fdf0f` unless it names
another repository. Nothing in this document prints, quotes or summarises a
secret value; it records file names, owners, modes, group lists and exit codes
only. The executor did not SSH to any hosted droplet, customer install or Kobo
production host. All live probing was done on a throwaway VM on the test rig
(moon), which was then torn down.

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

### 1. Render (rock, 2026-11-30)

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

### 2. Throwaway VM (moon, 2026-11-30)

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

What this proves: what a NEW hosted droplet gets. It does not prove what an
EXISTING hosted droplet has; core's updater cannot rewrite host files, so a
droplet keeps whatever its first-boot render wrote. That needs the live
measurement below.

### 3. Live measurement for the non-customer test install (for the infra operator)

To be run by the infra operator (Dalton) on the non-customer hosted test
install only. The executor did not run these and did not connect to any hosted
droplet. Every command is read-only, and none prints a file's contents or an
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

Results (blank until run):

| Command | Result | Run by / when |
| --- | --- | --- |
| `getent group burrow-agents` | | |
| `stat -c ... secrets.env` | | |
| `stat -c ... burrow-agent-host.env` | | |
| `stat -c ... sudoers.d/burrow-agents` | | |
| `sudo -l -U <agent user>` | | |
| `id` (agent) | | |
| `sudo -n true` rc (agent) | | |
| `ls -l ...` (agent) | | |
| `sudo -n test -r /opt/burrow/secrets.env` rc (agent) | | |
| `id -nG` (agent; is `docker` listed?) | | |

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

Interactions for stage 2 to weigh (not inventory items on main): the Kobo
support access work (task 01a1b362, not merged) renders support SSH trust and a
repair shell on the same droplets; the credits step 3 design (task 01a22e24)
accepts that a root agent can read the `bgw_` token.

## Pinned test

`deployment/installer/tests/test_hosted_agent_privileges.py`,
`HostedAgentPrivilegesTodayTest.test_hosted_agents_have_passwordless_sudo_for_all_today`,
asserts today's state on the `do-droplet.toml` render: the sudoers file exists,
is 0440 and its grant is exactly the line above; both secrets files are 0600;
and the line quoted in this document equals the rendered line. A build that
narrows or removes the grant must flip that test and update this document.
