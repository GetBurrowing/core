"""Native agents' packaging for the ``single-host`` target (core task 01a10322 stage 3).

The capability profile is install config (``[agents] profile``), realised here
and in the registry. Core never branches on it; the agent host reports it.

``full_machine``: the agent host is a ROOT systemd service on the HOST, not a
container, so an agent's ``sudo apt-get install`` and ``sudo systemctl`` act on
the real machine. This module renders, into cloud-init user-data:

- ``/etc/sudoers.d/burrow-agents``: passwordless sudo for group burrow-agents;
- ``burrow-agent-host.service`` and the agent host's ``burrow-agent@.service`` template;
- ``burrow-agent-host-setup.service`` + ``bin/burrow-agent-host-setup``, which at
  boot copy the daemon out of the agent-host image (the same artefact
  ``contained`` runs) and install the tools pinned in ``versions.env``, through
  ``bin/burrow-agent-host-install``, the copy routine core's updater also runs
  (its text lives in updater/burrow_update.py);
- ``burrow-agent-host-setup.timer``, which retries a failed setup every 15
  minutes with no give-up; a setup that succeeds late starts the agent host
  (core task 01a27d6c);
- ``/etc/burrow-agent-host.env`` (0600 root): AGENT_HOST_TOKEN, the profile and
  the install's public URL. Agents reach core there, through Caddy, exactly as a
  federated agent does; an internal root CA is put in the system trust store.

ISOLATION LIMIT (option A). An install is one trust group. Per-agent users
stop accidental crossing, not malicious crossing. On full_machine an agent
with sudo is root over the WHOLE install: other agents' homes, env and tokens,
and core-platform's secrets.env and Postgres through docker.

``contained`` is a registry service (``registry.AGENT_HOST``); the only thing
it needs from this module is :func:`systemd_init_compose`.

The packaged texts below are byte-for-byte copies of files under
services/agent-host/ (the image ships the originals);
tests/test_agents_render.py fails on any drift.
"""

INSTALL_ROOT = "/opt/burrow"

# services/agent-host/packaging/sudoers-burrow-agents, verbatim.
SUDOERS = """\
# Installed by Burrow's agent host packaging (core task 01a10322 stage 3).
# Native agents do anything that needs root themselves, with this grant.
# An install is ONE trust group: an agent with this grant can read every other
# agent's home, env file and tokens. Per-agent users are not a security boundary.
%burrow-agents ALL=(ALL) NOPASSWD:ALL
"""

# services/agent-host/packaging/burrow-agent-host.service, verbatim.
HOST_UNIT = """\
# Burrow's agent host (core task 01a10322). The same unit in both capability
# profiles: on full_machine it is a host service, on contained it runs under
# the agent-host container's systemd.
#
# Configuration comes from /etc/burrow-agent-host.env (full_machine: written by
# burrow_install, 0600 root) or, on contained, from the container's environment,
# which PassEnvironment hands through from systemd. The image sets
# AGENT_HOST_PROFILE=contained; Environment/EnvironmentFile win over it.
[Unit]
Description=Burrow agent host
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
PassEnvironment=BURROW_CORE_URL AGENT_HOST_TOKEN AGENT_HOST_PROFILE AGENT_HOST_FULL_ROOT
EnvironmentFile=-/etc/burrow-agent-host.env
# Node and bun read only their bundled roots without this; the system bundle
# carries an install's internal root CA once update-ca-certificates has run.
Environment=NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt
ExecStart=/usr/local/bin/bun run /opt/burrow/agent-host/src/main.ts
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
"""

# services/agent-host/packaging/burrow-agent@.service, verbatim. The agent host
# writes the same text on every start (src/units.ts templateUnit), so shipping
# it here only means the unit exists before the first agent does.
AGENT_TEMPLATE_UNIT = """\
# Managed by Burrow's agent host. One instance per native agent; %i is the agent id.
# The per-agent drop-in in burrow-agent@<id>.service.d/ sets User, Group and paths.
[Unit]
Description=Burrow native agent %i
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=5

[Service]
Type=simple
EnvironmentFile=/etc/burrow-agents/%i.env
Environment=BURROW_AGENT_ID=%i
Environment=BURROW_AGENT_SESSION=suite-agent
Environment=BURROW_UNATTENDED=1
Environment=DISABLE_AUTOUPDATER=1
Environment=NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt
ExecStart=/usr/local/bin/bun run /opt/burrow/agent-host/src/runner.ts
Restart=on-failure
RestartSec=5
KillMode=control-group
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
"""

HOST_UNIT_NAME = "burrow-agent-host.service"
SETUP_UNIT_NAME = "burrow-agent-host-setup.service"
# Retries a failed setup (core task 01a27d6c); enabled --now by runcmd.
SETUP_TIMER_NAME = "burrow-agent-host-setup.timer"
FULL_MACHINE_UNITS = (SETUP_UNIT_NAME, HOST_UNIT_NAME)
AGENT_TEMPLATE_UNIT_NAME = "burrow-agent@.service"
SETUP_SCRIPT = "burrow-agent-host-setup"
# The copy routine the setup script and core's updater both run.
INSTALL_SCRIPT = "burrow-agent-host-install"
# The OS group of native agents (services/agent-host/src/ids.ts AGENTS_GROUP).
AGENTS_GROUP = "burrow-agents"
# templates.py's stack unit; named here too because templates imports this module.
STACK_UNIT_NAME = "burrow-stack.service"

# The tool pins install-tools.sh reads. Not rendered: the copy routine
# installs the image's own services/agent-host/versions.env here first.
VERSIONS_PATH = "/etc/burrow-agent-host/versions.env"
HOST_ENV_PATH = "/etc/burrow-agent-host.env"
SUDOERS_PATH = "/etc/sudoers.d/burrow-agents"
SUDOERS_MODE = 0o440
SECRET_MODE = 0o600
FILE_MODE = 0o644
EXEC_MODE = 0o755

# apt packages a full_machine host needs on top of docker. node is NOT here:
# Claude Code 2.x needs node >= 22 and Ubuntu noble ships 18, so
# install-tools.sh installs the pinned node from nodejs.org. Chromium is a
# snap on noble (its apt package is a transitional wrapper), installed by the
# setup script. bubblewrap is the sandbox an openai_compatible agent's engine
# runs in (core task 01a2337d; services/agent-host/src/sandbox.ts).
FULL_MACHINE_PACKAGES = [
    "tmux",
    "git",
    "curl",
    "ca-certificates",
    "xz-utils",
    "unzip",
    "cron",
    "bubblewrap",
]

# The bwrap AppArmor profile (Ubuntu's restriction on unprivileged user
# namespaces) is NOT written here: it grants every local user user namespaces
# through /usr/bin/bwrap, so the agent host writes it only while an
# openai_compatible agent is enabled and removes it after (core task
# 01a2337d stage 4, services/agent-host/src/apparmor.ts).


def _header(plan):
    from .templates import HEADER

    return HEADER.format(name=plan.name)


def host_env(plan, token):
    """/etc/burrow-agent-host.env: read by burrow-agent-host.service only."""
    return (
        f"# {_header(plan)}\n"
        f"# SECRET. Mode 0600, root. Read by {HOST_UNIT_NAME} only.\n"
        "AGENT_HOST_PROFILE=full_machine\n"
        f"AGENT_HOST_TOKEN={token}\n"
        f"BURROW_CORE_URL=https://{plan.primary}\n"
        + ("AGENT_HOST_FULL_ROOT=true\n" if plan.full_root else "")
    )


def host_unit_dropin(plan):
    lines = [
        f"# {_header(plan)}",
        "# full_machine: the daemon and its tools are installed at first boot.",
        "[Unit]",
        f"Requires={SETUP_UNIT_NAME}",
        f"After={SETUP_UNIT_NAME} {STACK_UNIT_NAME}",
    ]
    return "\n".join(lines) + "\n"


def setup_unit(plan):
    lines = [
        f"# {_header(plan)}",
        "[Unit]",
        "Description=Install Burrow's agent host and its pinned tools",
        "Requires=docker.service",
        "After=docker.service network-online.target",
        "Wants=network-online.target",
        # SETUP_TIMER_NAME retries a failed run; never start-limit it.
        "StartLimitIntervalSec=0",
    ]
    if plan.images_preloaded:
        # The daemon is copied out of the agent-host image: wait for it.
        lines.append(f"ConditionPathExists={INSTALL_ROOT}/.images-loaded")
    lines += [
        "",
        "[Service]",
        "Type=oneshot",
        "RemainAfterExit=yes",
        f"ExecStart={INSTALL_ROOT}/bin/{SETUP_SCRIPT}",
        # A failed setup fails the host's boot start job and nothing re-queues
        # it, so a late success starts the host. --no-block: the host is
        # After= this unit, so a blocking start here would deadlock.
        f"ExecStartPost=/usr/bin/systemctl --no-block start {HOST_UNIT_NAME}",
        "TimeoutStartSec=30min",
        "",
        "[Install]",
        "WantedBy=multi-user.target",
    ]
    return "\n".join(lines) + "\n"


def setup_timer(plan):
    """Retry a failed setup every 15 minutes with no give-up (core task 01a27d6c).

    A timer, not Restart= on the oneshot: a oneshot in auto-restart holds its
    start job open across every retry, which keeps multi-user.target and the
    updater's blocking restart of the agent host waiting. Each timer start is a
    finite job, and starting the active RemainAfterExit unit is a no-op.
    """
    lines = [
        f"# {_header(plan)}",
        "[Unit]",
        "Description=Retry Burrow's agent host install until it succeeds",
        "",
        "[Timer]",
        "OnBootSec=15min",
        "OnCalendar=*:0/15",
        "AccuracySec=1min",
        f"Unit={SETUP_UNIT_NAME}",
        "",
        "[Install]",
        "WantedBy=timers.target",
    ]
    return "\n".join(lines) + "\n"


def _updater():
    from .templates import updater_module

    return updater_module()


def install_script():
    """bin/burrow-agent-host-install: the copy routine, the updater's own text."""
    return _updater().AGENT_HOST_INSTALL_SH


def setup_script(plan, image):
    # The copy itself is bin/burrow-agent-host-install, the routine core's
    # updater runs when it refreshes the daemon (burrow_update.py, one text
    # for both). It pulls first (`always`): with `--pull missing` alone a
    # reboot reinstalled the boot-day daemon, which ignored core's newer
    # commands; a failed pull (an offline boot) keeps the local image. Once
    # the updater has refreshed the daemon it installs the tree the updater
    # wrote to /etc/burrow-agent-host/tree, not the floating tag.
    pull = "never" if plan.images_preloaded else "always"
    trust = ""
    if plan.tls == "internal":
        trust = f"""\
# tls = internal: agents (node, bun, git, curl) must trust this install's root.
install -m 0644 {INSTALL_ROOT}/tls/root.crt /usr/local/share/ca-certificates/burrow-{plan.name}-root.crt
update-ca-certificates >/dev/null
"""
    return f"""\
#!/bin/sh
# {_header(plan)}
# Installs Burrow's agent host on THIS host (full_machine, task 01a10322).
# Idempotent; run by {SETUP_UNIT_NAME} before {HOST_UNIT_NAME}.
set -eu
image='{image}'
dest={INSTALL_ROOT}/agent-host
getent group {AGENTS_GROUP} >/dev/null || groupadd --system {AGENTS_GROUP}
{trust}# Agents reach core at its public URL, through Caddy on this host.
grep -q ' {plan.primary}$' /etc/hosts || printf '127.0.0.1 {plan.primary}\\n' >> /etc/hosts
# The daemon ships in the agent-host image, the artefact `contained` runs.
{_updater().setup_script_tail(pull)}"""


def full_machine_files(plan, host_env_text):
    """{path: (text, mode)} for cloud-init write_files; absolute or install-relative."""
    image = plan.agent_host_image
    files = {
        SUDOERS_PATH: (SUDOERS, SUDOERS_MODE),
        HOST_ENV_PATH: (host_env_text, SECRET_MODE),
        f"/etc/systemd/system/{HOST_UNIT_NAME}": (HOST_UNIT, FILE_MODE),
        f"/etc/systemd/system/{HOST_UNIT_NAME}.d/10-full-machine.conf": (
            host_unit_dropin(plan),
            FILE_MODE,
        ),
        f"/etc/systemd/system/{AGENT_TEMPLATE_UNIT_NAME}": (AGENT_TEMPLATE_UNIT, FILE_MODE),
        f"/etc/systemd/system/{SETUP_UNIT_NAME}": (setup_unit(plan), FILE_MODE),
        # Rendered, not a repo file: inline in fetch mode too.
        f"/etc/systemd/system/{SETUP_TIMER_NAME}": (setup_timer(plan), FILE_MODE),
        f"bin/{SETUP_SCRIPT}": (setup_script(plan, image), EXEC_MODE),
    }
    if getattr(plan, "updater_stub", None) or plan.fetch_host_files is not None:
        # bin/burrow-update in user-data is not the full updater (a stub, or
        # fetched at first boot): ship the routine. With the full updater
        # inline, the setup script has it write the routine
        # (--write-agent-host-install), so user-data carries its text once.
        files[f"bin/{INSTALL_SCRIPT}"] = (install_script(), EXEC_MODE)
    return files


def systemd_init_compose():
    """Compose keys for a systemd-as-PID-1 container under rootful docker.

    systemd needs a writable cgroup tree and tmpfs /run. Docker mounts
    /sys/fs/cgroup read-only for an unprivileged container, so this uses the
    host cgroup namespace with the tree mounted read-write. That is the cost of
    running the agent host's systemd under DOCKER: it is network and filesystem
    containment (no Postgres, no host files, no docker socket), and NOT a
    privilege boundary. Rootless podman (the reference install's quadlet, core-ops) is the
    measured contained profile, where container root is not host root.
    """
    return {
        "cgroup": "host",
        "tmpfs": ["/run", "/run/lock", "/tmp"],
        "stop_signal": "SIGRTMIN+3",
    }


# Appended to a systemd-init service's volumes (see systemd_init_compose).
SYSTEMD_INIT_VOLUME = "/sys/fs/cgroup:/sys/fs/cgroup:rw"
