# ── Stage 1: Build ────────────────────────────────────────────
FROM ghcr.io/getburrowing/elixir:1.20.4-otp-28-slim@sha256:a61672ebbafaf93ec6baeee14657fa73407e4f7fe57e92b2e3f063d25d0d3244 AS build

# One failed download must not end a release (task 01a2accc): see the script.
# npm and apt try their own downloads again.
COPY scripts/retry-download.sh /usr/local/bin/

# To a file, not into a pipe: the pipe hid a failed download, and Debian's
# own nodejs went in instead.
RUN apt-get update -y \
 && apt-get install -y build-essential git curl ca-certificates \
 && retry-download.sh "nodesource setup" \
      curl -fsSL -o /tmp/nodesource.sh https://deb.nodesource.com/setup_20.x \
 && bash /tmp/nodesource.sh \
 && rm -f /tmp/nodesource.sh \
 && apt-get install -y nodejs \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN retry-download.sh "hex" mix local.hex --force \
 && retry-download.sh "rebar" mix local.rebar --force

ENV MIX_ENV=prod

# Build identity (task 01a089d5). CI passes the commit it is building from;
# a local `podman build` without the arg gets "unknown". The value ships as a
# FILE inside the release (see below), never as a runtime env var, so it
# cannot be overridden by an EnvironmentFile and does not appear in
# `podman inspect .Config.Env` next to the secrets.
ARG GIT_SHA

# tailwind and the precompiled NIFs (wasmex, vix) are GitHub release
# downloads that OTP 28's httpc fails on (header_too_long, 2026-10-23). The
# script fetches them with curl into the paths the deps check first; see its
# header.
COPY scripts/fetch-github-release-binaries.sh /usr/local/bin/
COPY apps/platform/mix.exs apps/platform/mix.lock ./
RUN retry-download.sh "mix deps" mix deps.get --only $MIX_ENV
RUN sh /usr/local/bin/fetch-github-release-binaries.sh nifs . && mix deps.compile

COPY apps/platform/config config
COPY apps/platform/assets assets
COPY apps/platform/priv priv
COPY apps/platform/lib lib

# The ADR corpus lives at the repo root, outside this app. It is copied into
# the app's `priv/` so it ships inside the release: the running image has no
# `docs/decisions/` to walk to, so without this the ADR index resolves as
# unreachable and the drift check silently reports "no decisions".
#
# This COPY must stay ABOVE `mix release` — the release snapshots `priv/` as
# it runs, so a copy landing afterwards ships nothing. The same holds for the
# `priv/build_commit` write below: it is what `Platform.BuildInfo.commit/0`
# reads and `/health` reports, and it has to be in `priv/` before the release
# snapshots it. `Platform.BuildInfoTest` guards the ordering.
COPY docs/decisions priv/adr_decisions
# The Burrow Docs corpus, same reason and same ordering rule: compiled into
# Platform.Org.BurrowDocs, which fails the build when it resolves no docs.
# `Platform.Regression.BurrowDocsPackagingTest` guards it.
COPY docs/burrow priv/burrow_docs
RUN printf '%s' "${GIT_SHA:-unknown}" > priv/build_commit
# The services/agent-host tree this release was cut with (release_labels.py
# in CI), beside build_commit and above `mix release` for the same reason, so
# the release can compare it with the tree the connected agent host reports.
ARG AGENT_HOST_TREE
RUN printf '%s' "${AGENT_HOST_TREE:-unknown}" > priv/agent_host_tree

RUN cd assets && npm ci
RUN sh /usr/local/bin/fetch-github-release-binaries.sh tailwind . && mix assets.deploy
RUN mix compile
RUN mix release

# ── Stage: ffmpeg (static binaries) ──────────────────────────
# Clip rendering needs ffmpeg + ffprobe with libass. Debian's apt package
# pulled ~417 MB of shared libraries into every image; one pinned static
# build (johnvansickle.com 7.0.2, libass 0.17.3) is two files, ~51-59 MB
# compressed per arch. Fetched and sha256-verified here so curl and xz never
# reach the runtime stage, which only COPYs the two binaries.
#
# Source: a byte-identical mirror on the GetBurrowing/core GitHub release
# vendor-ffmpeg-7.0.2, so a build does not depend on johnvansickle.com being
# up. The repo is private, so the mirror is fetched through the API asset
# endpoint with an optional BuildKit secret `gh_token`
# (`--secret id=gh_token,env=GH_TOKEN`); the token is read from
# /run/secrets only and never reaches a layer, ENV or ARG. With no token, or
# if the mirror download fails, it falls back to FFMPEG_FALLBACK_BASE. The
# sha256 check runs once on whichever file was fetched, and a mismatch fails
# the build: it never falls back after a checksum failure.
#
# To bump: upload the new tarballs to a new vendor-ffmpeg-<version> release,
# then change FFMPEG_VERSION, both checksums (sha256 of each arch's tarball)
# and both asset ids (gh api repos/GetBurrowing/core/releases/tags/<tag>).
FROM ghcr.io/getburrowing/elixir:1.20.4-otp-28-slim@sha256:a61672ebbafaf93ec6baeee14657fa73407e4f7fe57e92b2e3f063d25d0d3244 AS ffmpeg
ARG TARGETARCH
ARG FFMPEG_VERSION=7.0.2
ARG FFMPEG_SHA256_AMD64=abda8d77ce8309141f83ab8edf0596834087c52467f6badf376a6a2a4c87cf67
ARG FFMPEG_SHA256_ARM64=f4149bb2b0784e30e99bdda85471c9b5930d3402014e934a5098b41d0f7201b1
ARG FFMPEG_ASSET_ID_AMD64=679857169
ARG FFMPEG_ASSET_ID_ARM64=679857160
ARG FFMPEG_FALLBACK_BASE=https://johnvansickle.com/ffmpeg/releases
COPY scripts/retry-download.sh /usr/local/bin/
RUN --mount=type=secret,id=gh_token,required=false \
    apt-get update -y \
 && apt-get install -y --no-install-recommends curl ca-certificates xz-utils \
 && rm -rf /var/lib/apt/lists/* \
 && arch="${TARGETARCH:-$(dpkg --print-architecture)}" \
 && case "$arch" in \
      amd64) sha="$FFMPEG_SHA256_AMD64"; asset="$FFMPEG_ASSET_ID_AMD64" ;; \
      arm64) sha="$FFMPEG_SHA256_ARM64"; asset="$FFMPEG_ASSET_ID_ARM64" ;; \
      *) echo "no pinned ffmpeg build for $arch" >&2; exit 1 ;; \
    esac \
 && if [ -s /run/secrets/gh_token ] \
      && retry-download.sh "ffmpeg mirror" curl -fsSL -o /tmp/ffmpeg.tar.xz \
           -H "Authorization: Bearer $(cat /run/secrets/gh_token)" \
           -H 'Accept: application/octet-stream' \
           "https://api.github.com/repos/GetBurrowing/core/releases/assets/${asset}"; then \
      echo 'ffmpeg source: release'; \
    else \
      rm -f /tmp/ffmpeg.tar.xz \
      && retry-download.sh "ffmpeg fallback" curl -fsSL -o /tmp/ffmpeg.tar.xz \
           "${FFMPEG_FALLBACK_BASE}/ffmpeg-${FFMPEG_VERSION}-${arch}-static.tar.xz" \
      && echo 'ffmpeg source: fallback'; \
    fi \
 && echo "${sha}  /tmp/ffmpeg.tar.xz" | sha256sum -c - \
 && mkdir -p /out \
 && tar -xJf /tmp/ffmpeg.tar.xz -C /out --strip-components=1 \
      "ffmpeg-${FFMPEG_VERSION}-${arch}-static/ffmpeg" \
      "ffmpeg-${FFMPEG_VERSION}-${arch}-static/ffprobe" \
 && rm -f /tmp/ffmpeg.tar.xz \
 && chmod 0755 /out/ffmpeg /out/ffprobe \
 && /out/ffmpeg -hide_banner -filters | grep -qE ' subtitles ' \
 && /out/ffmpeg -hide_banner -filters | grep -qE ' ass ' \
 && /out/ffprobe -version

# ── Stage 2: Runtime ──────────────────────────────────────────
FROM ghcr.io/getburrowing/elixir:1.20.4-otp-28-slim@sha256:a61672ebbafaf93ec6baeee14657fa73407e4f7fe57e92b2e3f063d25d0d3244 AS app

# ffmpeg: clip rendering (9:16 crop, burned-in captions, end card) shells
# out to ffmpeg/ffprobe at runtime. The static build from the `ffmpeg` stage
# is built with libass, so the `subtitles` and `ass` filters the captions need
# are present; caption fonts come from the release's priv via `fontsdir`, so
# no system fonts or fontconfig are installed. Every image carries it,
# because image_flavours_test requires the runtime stages to be identical.
COPY --from=ffmpeg /out/ffmpeg /out/ffprobe /usr/local/bin/

# System packages, about 94 MB with the GitHub CLI below. Two releases of one
# week share these layers, so a server that updates doesn't load them again
# (task 01a2adf9). What keeps them shared: nothing above this line changes with
# a commit, and CI takes them from the last release's image.
#
# RUNTIME_PACKAGES is the ISO week (UTC) plus a counter, from
# deployment/release/release_labels.py. A new value installs the packages
# afresh, which is how they get their security updates. An urgent one can't
# wait for Monday: raise the counter in deployment/release/runtime-packages.txt.
ARG RUNTIME_PACKAGES=local
RUN apt-get update -y \
 && apt-get install -y --no-install-recommends \
      git libstdc++6 openssl libncurses6 locales ca-certificates wget curl python3 \
 && rm -rf /var/lib/apt/lists/* \
 && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
 && locale-gen \
 && git config --system safe.directory '*'

# GitHub CLI. NOT optional: the running platform shells out to `gh` to open
# the stack rollup PR (Platform.Tasks.StackDeployer.GitShellRunner), to
# auto-merge task PRs (Platform.Tasks.AutoMerger) and to resolve a PR number
# from a branch (PlatformWeb.GithubWebhookController). The image shipped
# without it, so every one of those paths died with an opaque
# `ErlangError: :enoent` that looked like a git failure — see the
# `System.find_executable("gh")` guards those modules now carry.
#
# Installed from the official apt repo rather than a pinned tarball so the
# arch is derived from the build platform (`dpkg --print-architecture`).
RUN --mount=type=bind,source=scripts/retry-download.sh,target=/tmp/retry-download.sh \
    mkdir -p -m 755 /etc/apt/keyrings \
 && sh /tmp/retry-download.sh "GitHub CLI key" \
      curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
      -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update -y \
 && apt-get install -y --no-install-recommends gh \
 && rm -rf /var/lib/apt/lists/* \
 && gh --version

ENV LANG=en_US.UTF-8 LANGUAGE=en_US:en LC_ALL=en_US.UTF-8

WORKDIR /app

RUN useradd -m -u 1000 app

# Chat attachment storage root (CHAT_ATTACHMENTS_ROOT, default
# /data/platform/chat_uploads) lives under /data/platform. Mount a persistent
# volume at /data/platform (the installer mounts the core-data named volume
# there, which backups snapshot) or at the uploads path itself; otherwise
# attachments are written to the container's ephemeral layer and vanish on
# every redeploy. See Platform.Chat.AttachmentStorage.
#
# The directory is created here, owned by the app user, so a fresh volume
# mounted at /data/platform inherits it writable by uid 1000.
#
# No VOLUME instruction: a VOLUME below a parent mount gives every new
# container a fresh anonymous volume at that path, hiding the files the
# previous container wrote (#195). deployment/installer/tests/
# test_core_uploads_volume.py fails if one comes back.
RUN mkdir -p /data/platform/chat_uploads && chown -R app:app /data/platform

USER app

COPY --from=build --chown=app:app /app/_build/prod/rel/platform ./

# Release-channel metadata (task 01a1b7b6 stage 2): the migrations this
# release's PREVIOUS release cannot run against. The host updater reads it
# from the image to hold an irreversible release for an explicit "Update now"
# and to refuse an automatic rollback past it. Identical in every image.
COPY deployment/release/irreversible-migrations.txt /app/release/irreversible-migrations.txt

# The host updater's bootstrap for an install rendered before it (task
# 01a1b7b6 stage 4): `docker run --rm --entrypoint cat <core image>
# /app/updater/bootstrap.sh | sudo sh`. Core's repository is private and the
# image is public, so the script ships here. Identical in every image.
COPY deployment/installer/updater/bootstrap.sh /app/updater/bootstrap.sh

# The four labels that change with every commit. They stand after every step
# that makes a layer: above one, they would rebuild it with every commit, and
# every server would load it again (task 01a2adf9; test_release_labels.py).
#
# Same build arg re-declared for this stage (ARGs do not cross stages) so the
# image carries its commit as an OCI label:
#   podman inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}'
# answers without dumping the environment.
ARG GIT_SHA
LABEL org.opencontainers.image.revision="${GIT_SHA:-unknown}"
# The release's irreversible-migrations list as a label, "v1:<versions>"
# (deployment/release/release_labels.py in CI). The host updater reads it
# from the image config over the registry API and decides a hold without
# pulling the image. Built without the arg it is empty, which the updater
# treats as absent: it pulls and reads /app/release/irreversible-migrations.txt.
ARG BURROW_IRREVERSIBLE_MIGRATIONS
LABEL burrow.release.irreversible-migrations="${BURROW_IRREVERSIBLE_MIGRATIONS}"
# The sha256 of deployment/installer/updater/burrow_update.py at this commit
# (release_labels.py in CI): the host updater replaces itself only with that
# file, fetched from this image's revision. Empty: no self-update from it.
ARG BURROW_UPDATER_SHA256
LABEL burrow.updater.sha256="${BURROW_UPDATER_SHA256}"
# The git tree id of services/agent-host at this commit (release_labels.py in
# CI): the host updater refreshes a full_machine install's agent-host files
# from the agent-host image tagged tree-<this id>. `unknown` without the arg.
ARG AGENT_HOST_TREE
LABEL burrow.agent-host.tree="${AGENT_HOST_TREE:-unknown}"

EXPOSE 4000

# The app migrates its database itself before it starts anything else
# (Platform.Release.migrate_at_start/3); if that fails, the container ends with status 1.
# RELEASE_MODE: code is loaded when it is first used, not all of it first
# (Platform.CodeLoading).
# `exec`: the app takes the shell's place, so that the signal to stop reaches it and it
# ends by itself (Platform.AppStop). A shell would keep the signal, and every stop would
# end in the kill after the grace period.
CMD ["/bin/sh", "-c", "RELEASE_MODE=interactive exec /app/bin/platform start"]
