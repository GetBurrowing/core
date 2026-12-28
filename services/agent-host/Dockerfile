# Burrow's agent host, `contained` capability profile (core task 01a10322 stage 3).
#
# A SYSTEMD-INIT image: systemd is PID 1 (podman runs it in systemd mode), so
# agents use the same `sudo systemctl`, `systemctl --user` and `crontab` as on
# full_machine, and stage 2's burrow-agent@ units run unchanged.
#
# An openai_compatible agent is the exception (core task 01a2337d): group
# burrow-sandboxed, no sudo, and its engine runs under bubblewrap (src/sandbox.ts)
# with only its own work dir and no network but two bridge sockets. bwrap
# needs nested user namespaces; the runner's self-test refuses to start the
# agent (sandbox_unavailable) when this container cannot create them.
#
# Agents get passwordless sudo INSIDE this container. Under rootless podman
# container root is not host root: an agent is root over this container (every
# agent's home) and not over the host or Postgres. An install is one trust
# group; per-agent users stop accidental crossing, not malicious crossing.
#
# Built by .github/workflows/ci.yml (build-and-push-agent-host) only when no
# image of this services/agent-host tree exists, because every push restarts
# every agent on an AutoUpdate host. Context: services/agent-host.
FROM ghcr.io/getburrowing/debian:bookworm-slim@sha256:7ff6ba31527b9e336162fa061746c366c4b2032f4d2cff2078bea43f78efe3f8

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
       systemd systemd-sysv dbus libpam-systemd sudo passwd procps cron \
       tmux git curl ca-certificates xz-utils unzip less chromium bubblewrap poppler-utils \
    && rm -rf /var/lib/apt/lists/* \
    && systemctl mask getty.target console-getty.service systemd-firstboot.service \
       systemd-udevd.service systemd-udevd-control.socket systemd-udevd-kernel.socket

WORKDIR /opt/burrow/agent-host

# Tools first: the slowest layer changes only with versions.env.
COPY versions.env ./versions.env
COPY packaging/install-tools.sh packaging/third-party-notices.mjs ./packaging/
RUN sh ./packaging/install-tools.sh ./versions.env
# Claude Code reads a long PDF with pdftoppm, and falls back on pdftotext when a
# PDF is refused (poppler-utils, core task 01a2ad90).
RUN command -v pdftoppm && command -v pdftotext

COPY package.json bun.lock tsconfig.json ./
RUN bun install --frozen-lockfile --production
COPY src ./src
COPY packaging ./packaging
# OpenAI's own description of the models on credits, for the pinned Codex, with
# its licence and notice (src/codex_models.ts). Fetched by commit and checked;
# the build fails if the result is not the one expected.
RUN bun run src/codex_models.ts --build /opt/burrow/agent-host/codex-models \
    && bun run packaging/check-codex-models.ts /opt/burrow/agent-host/codex-models/codex-models.json
# Every agent's ~/.claude/CLAUDE.md carries suite-cli's own conventions
# (src/conventions.ts); fail here if the pinned suite-cli no longer exports them.
RUN bun run src/conventions.ts --check
# The pinned burrow-cli must write a Claude channel entry an agent can spawn
# (core task 01a2398a): 0.26.0 named a ~/.local/bin/burrow no agent home has.
# Fails the build, so CI never pushes an image whose agents cannot hear Burrow.
RUN sh packaging/check-channel-entry.sh

RUN groupadd --system burrow-agents \
    && install -m 0440 packaging/sudoers-burrow-agents /etc/sudoers.d/burrow-agents \
    && visudo -cf /etc/sudoers.d/burrow-agents \
    && install -m 0644 packaging/burrow-agent-host.service /etc/systemd/system/burrow-agent-host.service \
    && install -m 0644 "packaging/burrow-agent@.service" "/etc/systemd/system/burrow-agent@.service" \
    && systemctl enable burrow-agent-host.service

# Build identity: the git TREE id of services/agent-host this image was built
# from (`git rev-parse HEAD:services/agent-host`, passed by CI). The daemon
# reports it in its hello (src/build.ts); full_machine copies this whole
# directory out of the image, so the file travels with the code it names.
# Outside the git tree, so writing it changes no tree id. Built without the
# arg it says `unknown`; anything else that is not 40 hex fails the build.
# Last, so a new tree id rebuilds only this layer.
ARG AGENT_HOST_TREE
RUN tree="${AGENT_HOST_TREE:-unknown}" \
    && { [ "$tree" = unknown ] || printf '%s' "$tree" | grep -Eqx '[0-9a-f]{40}'; } \
    && printf '%s\n' "$tree" > /opt/burrow/agent-host/BUILD_TREE

# Read through the unit's PassEnvironment; an EnvironmentFile entry wins.
ENV AGENT_HOST_PROFILE=contained

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
