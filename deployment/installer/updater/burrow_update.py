#!/usr/bin/env python3
"""burrow-update: the core updater of a single-host install (stdlib only).

Rendered byte for byte to /opt/burrow/bin/burrow-update (root 0755) by
burrow_install templates.updater_entries (an install that predates it gets
it from updater/bootstrap.sh, stage 4); run by burrow-updater.service from
its .timer (hourly) and .path (core's inbox). Moves core-platform between
digests of `<CORE_REPO>:<FLAVOUR>-<CHANNEL>` (updater.env only), holds while a
meeting is live, records the previous digest before it switches and rolls
back when /health does not come up. Migrations run on container start (the
image's CMD); an update is a recreate, nothing more. On a full_machine
install it also moves the host's agent-host files (THE AGENT HOST, below).

TRUST BOUNDARY. The core CONTAINER gets no root, no docker.sock or
podman.sock, no privileged, no `user: root`, no pid: host, no cap_add. Its
only new mounts are its inbox dir (rw) and this updater's status dir (ro).
Core writes only request.json {action, request_id, requested_at} and
settings.json {auto_update}, staging -> inbox. No request can name an image:
the forward target is updater.env's, the rollback target only
state/previous_digest. Out of scope: on full_machine installs the agent host
runs as root and each native agent has sudo, so a core admin already reaches
the host through an agent; this does not widen that.

THE AGENT HOST (v3). On a full_machine install, after core is on the channel
release (ok, or up_to_date: a retry), refresh_agent_host installs the agent-host
tree the release was built with (label burrow.agent-host.tree) from
<repo>:tree-<tree> (repo: the setup script's image) with
bin/burrow-agent-host-install, the copy routine the boot setup script also
runs, restarts burrow-agent-host.service and writes the tree to
/etc/burrow-agent-host/tree, which that routine installs at boot. Timer runs
restart each active burrow-agent@ unit once per refreshed tree, inside
[AGENT_RESTART_HOUR, +3h) with no live meeting. Since v4 every timer run, whatever
its result, runs heal_agent_host_setup: it restarts a failed
burrow-agent-host-setup.service and starts an enabled host that setup left
inactive, and never waits on either job. TRUST:
so this root updater now also replaces root-run code under /opt/burrow/agent-host
with an image named by a label of the content-addressed release config.

TRUST BOUNDARY, SELF-UPDATE. This updater runs as root and replaces itself
with the updater published with the channel release. It does so only with a
file whose sha256 is the one the release names in its image config
(``burrow.updater.sha256``), and the image config is itself content-addressed:
the channel tag resolves to a digest and every hop down to the config is
checked against its sha256. The file is fetched from the release's own source
commit (``org.opencontainers.image.revision``). So whoever can publish a
release on the install's channel can change the code this root updater runs,
starting with its next run. It runs even while the install is holding a release
(that is what lets a fix reach a holding install) and whether or not automatic
updates are on. It never runs on the pinned channel, and it never downgrades:
it installs only an updater whose UPDATER_VERSION is strictly greater than its
own, so a channel change to an older release cannot move it back.

A HOLD IS DECIDED WITHOUT A PULL when the release carries its
irreversible-migrations list as a label: release_config reads the image
config (a few KB, content-addressed, each hop sha256-verified) over the same
anonymous registry client resolve_digest uses. Without the label, or when that
read fails, the candidate is pulled and its file read, and the verdict is
cached per digest (meta.json "verdict") so the next run does not pull it
again; prune_images deletes the pulled candidate at the end of the run.

THE PROXY'S LOG (v5). refresh_proxy_log adds PROXY_LOG to an older render's
/opt/burrow/Caddyfile. It only adds, and only what the running proxy accepts.
A reload closes open websockets: only right before a switch, or in
[AGENT_RESTART_HOUR, +3h) with no live meeting. Since v6 a LATER run that
switches first replaces the proxy's container, once (replace_proxy), so that
its log is bounded. If that leaves no proxy, every run tries to start it.

A FREE-DISK FLOOR guards every pull: below max(DISK_FLOOR_BYTES, 3 x the
release's compressed layer bytes) of free space under docker's data root and
the containerd image store, the run ends low_disk and pulls nothing (a full
disk once left the updater unable even to write its status). Every run
records status["disk"] = {free_bytes, floor_bytes, low, checked_at}.

updater.env keys (written by the render; core cannot reach the file):
CHANNEL, CORE_REPO, ROLLBACK_REPOS, FLAVOUR, HEALTH_TIMEOUT_S,
MEETING_STALE_HOURS, AUTO_UPDATE_DEFAULT, and the optional DISK_FLOOR_BYTES:
the free-disk floor in bytes, default 4 GiB, accepted from 512 MiB to 1 TiB;
and the optional UPDATER_SOURCE_URL: the https base self_update fetches the
updater from (``<base>/<revision>/<repo path>``). Without it the base is the
public raw-content URL of a ghcr.io core repo; any other repo gets none, and
self-update is off. The optional AGENT_RESTART_HOUR: local hour 0-23, default 4.
DISK_FLOOR_BYTES may be set BELOW the default, for an install whose disk cannot
keep 4 GiB free after the prune (otherwise even "Update now" ends low_disk
there). The render never writes either; an operator adds them by hand.

Test-only env: BURROW_UPDATE_ROOT (prefix of every path), BURROW_UPDATE_DOCKER,
BURROW_UPDATE_SYSTEMCTL, BURROW_UPDATE_REGISTRY_URL (also lets a blob redirect
go to http://127.0.0.1), BURROW_UPDATE_NOW (epoch s), BURROW_UPDATE_FREE_BYTES
(replaces the measured free bytes), BURROW_UPDATE_SOURCE_URL (replaces the
self-update source base; may be http://127.0.0.1),
BURROW_UPDATE_AGENT_HOST_POLL_S (s between is-active polls),
BURROW_UPDATE_PROXY_WAIT_S (s a new proxy container gets to answer).
"""

import argparse
import fcntl
import hashlib
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ENV_FILE = "/etc/burrow-updater/updater.env"
INSTALL_ROOT = "/opt/burrow"
OVERRIDE = INSTALL_ROOT + "/compose.override.yaml"
BASE = "/var/lib/burrow-updater"
STATE = BASE + "/state"
CONSUMED = STATE + "/consumed"
CORE_DIR = BASE + "/core"
STAGING = CORE_DIR + "/staging"
INBOX = CORE_DIR + "/inbox"
OUTBOX = BASE + "/outbox"
STATUS = OUTBOX + "/status.json"
LOCK = "/run/burrow-updater.lock"
DUMP = STATE + "/pre-update.dump"

CORE_MOUNT = CORE_DIR + ":/run/burrow/updater/core:rw"
STATUS_MOUNT = OUTBOX + ":/run/burrow/updater/status:ro"
CORE_SERVICE = "core-platform"
PG_CONTAINER = "core-postgres"
# The database service. This updater never moves it (core task 01a2557e):
# db_safe() below refuses, inside docker(), every argv that could pull,
# recreate, stop or remove it or its image.
DB_SERVICE = "core-postgres"
DB_IMAGE_MARK = "pgvector"
PG_USER = "core_platform"
PG_DB = "core_platform"
CORE_UID = 1000
PATH_UNIT = "burrow-updater.path"
IRREVERSIBLE_LIST = "/app/release/irreversible-migrations.txt"
REVISION_LABEL = "org.opencontainers.image.revision"
# The release's irreversible-migrations list, as an image config label
# (deployment/release/release_labels.py in CI): "v1:<comma-joined versions>".
IRREVERSIBLE_LABEL = "burrow.release.irreversible-migrations"
# The sha256 of the updater file published with the release (self_update).
UPDATER_SHA_LABEL = "burrow.updater.sha256"
# This file's version. Every edit bumps it (test_updater pins the pair
# (UPDATER_VERSION, sha256 of this file)); self_update installs only a strictly
# greater one. The updaters before it carried none: they are version 1.
UPDATER_VERSION = 6
UPDATER_REPO_PATH = "deployment/installer/updater/burrow_update.py"
UPDATER_PATH = INSTALL_ROOT + "/bin/burrow-update"
UPDATER_CAP = 512 * 1024
REV_RE = re.compile(r"^[0-9a-f]{40}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
VERSION_RE = re.compile(r"^UPDATER_VERSION = ([0-9]+)$", re.MULTILINE)

# The full_machine agent host (refresh_agent_host).
AH_DIR = INSTALL_ROOT + "/agent-host"
AH_UNIT = "/etc/systemd/system/burrow-agent-host.service"
AH_SERVICE = "burrow-agent-host.service"
AH_SETUP_SERVICE = "burrow-agent-host-setup.service"
AH_SETUP_UNIT = "/etc/systemd/system/" + AH_SETUP_SERVICE
AH_SETUP = INSTALL_ROOT + "/bin/burrow-agent-host-setup"
AH_INSTALL = INSTALL_ROOT + "/bin/burrow-agent-host-install"
AH_VERSIONS = "/etc/burrow-agent-host/versions.env"
AH_TREE_FILE = "/etc/burrow-agent-host/tree"
AH_TREE_LABEL = "burrow.agent-host.tree"
MISMATCH = "copied tree did not match the release label"
AGENT_UNIT_RE = r"burrow-agent@[^/]+\.service"
# Active on 3 polls in a row, 2 s apart, within 20 polls.
AH_POLL_S, AH_POLLS, AH_STREAK = 2, 20, 3

AGENT_HOST_INSTALL_SH = r"""#!/bin/sh
# Copies Burrow's agent host out of its image into /opt/burrow/agent-host.
# One text (burrow_update.py), run by the boot setup script and burrow-update.
# Usage: IMAGE always|missing|never [TREE]. TREE, or /etc/burrow-agent-host/tree
# at boot, installs <repo>:tree-<TREE> and refuses another BUILD_TREE.
# Exit 3 no image, 4 copy failed, 5 BUILD_TREE, 6 tools; else nothing swapped.
set -eu
r="${BURROW_UPDATE_ROOT:-}"
d="${BURROW_UPDATE_DOCKER:-docker}"
image="$1" pull="$2" tree="${3:-}" file=""
dest="$r/opt/burrow/agent-host"
v="$r/etc/burrow-agent-host/versions.env"
hex() { [ "${#1}" -eq 40 ] && case "$1" in *[!0-9a-f]*) false ;; esac; }
if [ -z "$tree" ] && [ -f "$r/etc/burrow-agent-host/tree" ]; then
  t="$(head -n 1 "$r/etc/burrow-agent-host/tree" | tr -d '[:space:]')"
  if hex "$t"; then tree="$t" file=1; fi
fi
[ -z "$tree" ] || hex "$tree" || exit 2
repo="${image%@*}"
case "${repo##*/}" in *:*) repo="${repo%:*}" ;; esac
mk() {
  p="$pull"
  if [ "$p" = always ]; then
    "$d" pull "$1" >/dev/null || echo "pull failed; using the local $1" >&2
    p=missing
  fi
  "$d" create --pull "$p" "$1"
}
ref="$image"
[ -z "$tree" ] || ref="$repo:tree-$tree"
if ! c="$(mk "$ref")"; then
  [ -n "$file" ] || exit 3
  tree="" ref="$image"
  c="$(mk "$ref")" || exit 3
fi
trap '"$d" rm -f "$c" >/dev/null 2>&1 || true' EXIT
i="$dest.incoming"
rm -rf "$i"
"$d" cp "$c:/opt/burrow/agent-host" "$i" || exit 4
[ "$(id -u)" != 0 ] || chown -R root:root "$i"
chmod -R go-w,a+rX "$i"
if [ -n "$tree" ] && [ "$(head -n 1 "$i/BUILD_TREE" 2>/dev/null)" != "$tree" ]; then
  rm -rf "$i"
  exit 5
fi
if [ -f "$i/versions.env" ]; then mkdir -p "${v%/*}" && cp "$i/versions.env" "$v.t" && mv "$v.t" "$v"; fi
sh "$i/packaging/install-tools.sh" "$v" || { rm -rf "$i"; exit 6; }
rm -rf "$dest.previous"
[ ! -e "$dest" ] || mv "$dest" "$dest.previous"
mv "$i" "$dest"
"""


def setup_script_tail(pull):
    """The end of bin/burrow-agent-host-setup (agents.py and rewrite_setup_script)."""
    return (
        "if command -v snap >/dev/null 2>&1 && ! snap list chromium >/dev/null 2>&1; then\n"
        "  snap install chromium\n"
        "fi\n"
        f"[ -f {AH_INSTALL} ] || {UPDATER_PATH} --write-agent-host-install\n"
        f'exec sh {AH_INSTALL} "$image" {pull}\n'
    )


# How every setup script rendered since the Burrow rename ends.
_OLD_PULL = (
    'docker pull "$image" >/dev/null || echo "burrow-agent-host-setup: pull failed;'
    ' using the local $image" >&2\n'
)
_OLD_TAIL = """ctr="$(docker create --pull {} "$image")"
trap 'docker rm -f "$ctr" >/dev/null 2>&1 || true' EXIT
rm -rf "$dest.incoming"
docker cp "$ctr:/opt/burrow/agent-host" "$dest.incoming"
chown -R root:root "$dest.incoming"
chmod -R go-w,a+rX "$dest.incoming"
rm -rf "$dest"
mv "$dest.incoming" "$dest"
if command -v snap >/dev/null 2>&1 && ! snap list chromium >/dev/null 2>&1; then
  snap install chromium
fi
sh "$dest/packaging/install-tools.sh" /etc/burrow-agent-host/versions.env
"""


def rewrite_setup_script(text):
    """``text`` with its old copy block replaced by setup_script_tail; None if
    it does not end with that exact block (a root boot script is left alone)."""
    for pull in ("never", "missing"):
        tail = _OLD_TAIL.format(pull)
        if (text or "").endswith(tail):
            head = text[: -len(tail)]
            head = head[: -len(_OLD_PULL)] if head.endswith(_OLD_PULL) else head
            return head + setup_script_tail("never" if pull == "never" else "always")
    return None


def write_agent_host_install():
    if read_text(P(AH_INSTALL)) != AGENT_HOST_INSTALL_SH:
        write_atomic(P(AH_INSTALL), AGENT_HOST_INSTALL_SH, 0o755)


def read_tree(path):
    """The first line of ``path`` when it is 40 hex, else "unknown"."""
    line = ((read_text(path) or "").splitlines() or [""])[0].strip()
    return line if REV_RE.match(line) else "unknown"


PROXY_CONTAINER = "caddy"
PROXY_FILE = INSTALL_ROOT + "/Caddyfile"
PROXY_MOUNT = "/etc/caddy/Caddyfile"
PROXY_BEFORE = "Caddyfile.before"
# Global options of the proxy, also rendered (templates.proxy_log).
PROXY_LOG = """\
	# Error lines leave out the request's details.
	log {
		format filter {
			wrap json
			fields {
				request>uri regexp ^(/[a-z-]*)?.* $1
				request>remote_ip delete
				request>client_ip delete
				request>headers delete
				error regexp \\S+->\\S+ ""
			}
		}
	}
"""


def with_proxy_log(text):
    """``(new text, "add")``, or ``(None, why not)``; own_log: the owner set the default logger."""
    eol = "\r\n" if "\r\n" in text else "\n"
    block = PROXY_LOG.replace("\n", eol)
    if block in text:
        return None, "current"
    lines = text.splitlines(keepends=True)
    words = [[] if ln.lstrip().startswith("#") else ln.split() for ln in lines]
    first = next((i for i, w in enumerate(words) if w), None)
    if first is None:
        return None, "not_understood"
    if words[first][0] != "{":
        # No global options: they have to be the first block of the file.
        head = "{" + eol + block + "}" + eol + eol
        return "".join(lines[:first]) + head + "".join(lines[first:]), "add"
    depth = 0
    for word in words[first:]:
        if not word:
            continue
        if depth == 1 and word[0] == "log" and (len(word) == 1 or word[1] in ("{", "default")):
            return None, "own_log"
        if word[0] == "}":
            depth -= 1
        elif word[-1] == "{" or (word[0] == "{" and depth == 0):
            depth += 1
        if depth == 0:
            return "".join(lines[: first + 1]) + block + "".join(lines[first + 1 :]), "add"
    return None, "not_understood"


def half_written(text, before):
    """True when ``text`` is what write_in_place left of ``before`` and its new text."""
    new = with_proxy_log(before)[0] or before
    done = len(os.path.commonprefix([text, new]))
    return done == len(text) or text[done:] == before[done:]


def write_in_place(path, data):
    """No rename: a container's mount of a single file follows the inode."""
    fd = os.open(path, os.O_WRONLY | os.O_NOFOLLOW)
    try:
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view) :]
        os.ftruncate(fd, len(data))
        os.fsync(fd)
    finally:
        os.close(fd)


MAX_BYTES = 4096
RATE_LIMIT_S = 60
CONSUMED_KEEP = 20
POLL_S = 5

FLAVOURS = ("core", "play")
CHANNELS = ("stable", "edge", "candidate", "pinned")
ACTIONS = ("check", "update", "rollback")
REQUEST_KEYS = {"action", "request_id", "requested_at"}
SETTINGS_KEYS = {"auto_update"}
RESULTS = (
    "never_run",
    "ok",
    "up_to_date",
    "skipped_bad_digest",
    "no_release_on_channel",
    "deferred_meeting_live",
    "held_irreversible",
    "rolled_back",
    "rollback_failed",
    "failed_rollback_blocked",
    "pinned",
    "not_pinnable",
    "refused",
    "checked",
    "low_disk",
)
# A repository, as validate.py's [images] registry rule: a registry host
# (with a dot, or localhost; optional port) and lowercase path components.
REPO_RE = re.compile(
    r"^(?:localhost|[a-z0-9-]+(?:\.[a-z0-9-]+)+)(?::[0-9]{1,5})?"
    r"(?:/[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*)+$"
)
DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
REQUEST_ID_RE = re.compile(r"^[A-Za-z0-9._:-]{1,64}$")
MANIFEST_CAP = 256 * 1024
CONFIG_CAP = 1024 * 1024
# The free-disk floor (bytes): the default, and the range DISK_FLOOR_BYTES
# may set, which reaches BELOW the default for a small disk.
DISK_FLOOR_MIN = 4 << 30
DISK_FLOOR_LOWEST = 512 << 20
DISK_FLOOR_HIGHEST = 1 << 40
# A pull writes here as well as under docker's data root (the containerd
# image store, when docker uses it).
CONTAINERD_ROOT = "/var/lib/containerd"
INDEX_TYPES = (
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
)
MANIFEST_TYPES = (
    "application/vnd.oci.image.index.v1+json, "
    "application/vnd.docker.distribution.manifest.list.v2+json, "
    "application/vnd.oci.image.manifest.v1+json, "
    "application/vnd.docker.distribution.manifest.v2+json"
)


class Refused(Exception):
    """A file in the inbox, or a request, that is not acted on."""


class ConfigError(Exception):
    pass


class RegistryError(Exception):
    pass


# ---------------------------------------------------------------------------
# Paths, clock, files.
# ---------------------------------------------------------------------------


def P(path):
    return os.environ.get("BURROW_UPDATE_ROOT", "") + path


def now():
    fixed = os.environ.get("BURROW_UPDATE_NOW")
    return float(fixed) if fixed else time.time()


def iso(ts):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts))


def write_atomic(path, text, mode):
    """Write ``text`` beside ``path``, fsync, rename over it, fsync the directory.

    When the write, the fsync or the rename fails (ENOSPC on a full disk),
    the temp file is unlinked and the error re-raised: ``path`` keeps its old
    bytes and no ``*.tmp.*`` is left behind. A short write is retried until
    every byte is written, so a truncated temp file is never renamed in.
    """
    tmp = f"{path}.tmp.{os.getpid()}"
    data = memoryview(text.encode("utf-8"))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, mode)
    try:
        try:
            os.fchmod(fd, mode)
            while data:
                written = os.write(fd, data)
                if written <= 0:
                    raise OSError(f"short write to {tmp}")
                data = data[written:]
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    dfd = os.open(os.path.dirname(path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def read_text(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except FileNotFoundError:
        return None


def read_exact(path):
    """The text with its own line ends; never through a link."""
    with open(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as handle:
        return handle.read().decode("utf-8")


def read_json(path, default):
    text = read_text(path)
    if text is None:
        return default
    try:
        return json.loads(text)
    except ValueError:
        return default


def ensure_dirs():
    """The render creates these (runcmd, before the stack starts); re-assert them."""
    is_root = os.geteuid() == 0
    for path, mode, core_owned in (
        (BASE, 0o755, False),
        (STATE, 0o700, False),
        (CONSUMED, 0o700, False),
        (CORE_DIR, 0o700, True),
        (STAGING, 0o700, True),
        (INBOX, 0o700, True),
        (OUTBOX, 0o755, False),
    ):
        full = P(path)
        os.makedirs(full, exist_ok=True)
        os.chmod(full, mode)
        if is_root:
            uid = CORE_UID if core_owned else 0
            os.chown(full, uid, uid)


# ---------------------------------------------------------------------------
# Configuration (updater.env, written by the render; core cannot reach it).
# ---------------------------------------------------------------------------


def parse_env(text):
    out = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep:
            raise ConfigError(f"not KEY=value: {line!r}")
        out[key.strip()] = value.strip()
    return out


def load_config():
    text = read_text(P(ENV_FILE))
    if text is None:
        raise ConfigError(f"{ENV_FILE} is missing")
    env = parse_env(text)
    cfg = {
        "channel": env.get("CHANNEL", ""),
        "repo": env.get("CORE_REPO", ""),
        "rollback_repos": env.get("ROLLBACK_REPOS", "").split(),
        "flavour": env.get("FLAVOUR", ""),
    }
    if cfg["channel"] not in CHANNELS:
        raise ConfigError("CHANNEL must be stable, edge, candidate or pinned")
    if cfg["flavour"] not in FLAVOURS:
        raise ConfigError("FLAVOUR must be core or play")
    for repo in [cfg["repo"], *cfg["rollback_repos"]]:
        if not REPO_RE.match(repo):
            raise ConfigError(f"not a repository: {repo!r}")
    try:
        cfg["health_timeout"] = int(env.get("HEALTH_TIMEOUT_S", "600"))
        cfg["stale_hours"] = int(env.get("MEETING_STALE_HOURS", "12"))
    except ValueError as exc:
        raise ConfigError("HEALTH_TIMEOUT_S and MEETING_STALE_HOURS are integers") from exc
    if not 0 <= cfg["health_timeout"] <= 86400 or not 1 <= cfg["stale_hours"] <= 720:
        raise ConfigError("HEALTH_TIMEOUT_S or MEETING_STALE_HOURS out of range")
    default = env.get("AUTO_UPDATE_DEFAULT", "true")
    if default not in ("true", "false"):
        raise ConfigError("AUTO_UPDATE_DEFAULT must be true or false")
    cfg["auto_update_default"] = default == "true"
    try:
        cfg["disk_floor"] = int(env.get("DISK_FLOOR_BYTES", str(DISK_FLOOR_MIN)))
    except ValueError as exc:
        raise ConfigError("DISK_FLOOR_BYTES is an integer number of bytes") from exc
    if not DISK_FLOOR_LOWEST <= cfg["disk_floor"] <= DISK_FLOOR_HIGHEST:
        raise ConfigError("DISK_FLOOR_BYTES out of range (512 MiB to 1 TiB)")
    cfg["updater_source"] = env.get("UPDATER_SOURCE_URL", "").rstrip("/") or None
    if cfg["updater_source"] is not None and not re.match(
        r"^https://[^\s/]+(/[^\s'\"]*)?$", cfg["updater_source"]
    ):
        raise ConfigError("UPDATER_SOURCE_URL must be an https:// URL")
    hour = env.get("AGENT_RESTART_HOUR") or "4"
    if not re.fullmatch(r"[0-9]{1,2}", hour) or int(hour) > 23:
        raise ConfigError("AGENT_RESTART_HOUR is an hour, 0 to 23")
    cfg["restart_hour"] = int(hour)
    repos = "|".join(re.escape(r) for r in [cfg["repo"], *cfg["rollback_repos"]])
    cfg["ref_re"] = re.compile(rf"^({repos})@sha256:[0-9a-f]{{64}}$")
    return cfg


# ---------------------------------------------------------------------------
# compose.override.yaml: owned by this updater, core-platform only.
# ---------------------------------------------------------------------------


def override_text(image=None, proxy=False):
    """The whole override. A fresh render writes it with ``image=None``."""
    lines = [
        "# Owned by bin/burrow-update. Rewritten on every updater run, so a",
        "# re-render that replaces it loses nothing. core-platform only: its",
        "# inbox (rw) and the updater's status (ro), plus the pinned digest.",
        "services:",
        f"  {CORE_SERVICE}:",
    ]
    if image is not None:
        lines.append(f"    image: {json.dumps(image)}")
    lines += [
        "    volumes:",
        f"      - {json.dumps(CORE_MOUNT)}",
        f"      - {json.dumps(STATUS_MOUNT)}",
    ]
    if proxy:  # Docker's rotating log driver, as every container of a new install has
        lines += [f"  {PROXY_CONTAINER}:", "    logging:", '      driver: "local"']
    return "\n".join(lines) + "\n"


def initial_status(channel, auto_update):
    """status.json before the first run (the render writes it)."""
    return status_text(
        {
            "channel": channel,
            "auto_update": auto_update,
            "last_result": "never_run",
            "last_checked_at": None,
            "deferred_since": None,
            "current": None,
            "available": None,
            "last_rollback": None,
            "pending_irreversible": None,
            "last_request": None,
        }
    )


def status_text(status):
    return json.dumps(status, indent=2, sort_keys=True) + "\n"


# ---------------------------------------------------------------------------
# External commands (docker, systemctl) and the registry.
# ---------------------------------------------------------------------------


def run(argv, cwd=None, stdout=None, timeout=1800, data=None):
    try:
        proc = subprocess.run(
            argv,
            cwd=cwd,
            stdout=stdout if stdout is not None else subprocess.PIPE,
            stderr=subprocess.PIPE,
            **({"stdin": subprocess.DEVNULL} if data is None else {"input": data}),
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return 127, "", str(exc)
    out = proc.stdout.decode("utf-8", "replace") if stdout is None else ""
    return proc.returncode, out, proc.stderr.decode("utf-8", "replace")


# compose subcommands that can create, recreate, stop or remove a container
# or replace its image. Each must name its services; none may name DB_SERVICE.
_COMPOSE_MOVES = {
    "up", "pull", "create", "restart", "stop", "rm", "down", "kill", "start", "run",
    "build", "pause", "unpause", "scale", "watch",
}  # fmt: skip
# Read-only top-level verbs that may name the database.
_READ_ONLY = {"inspect", "ps", "logs", "top", "stats", "port", "version", "info"}
# The configured core repo (set by Updater from updater.env): the only repo a
# pull may name. None until a config is loaded, so no pull is allowed before.
_CORE_REPO = None
# The full_machine agent-host repo (set by refresh_agent_host from the setup
# script's image line): a pull may also name ``<it>:tree-<40 hex>``, nothing else.
_AGENT_HOST_REPO = None


def db_safe(argv, core_repo=None):
    """False for a docker argv (after ``docker``) that could move the database.

    The database (DB_SERVICE, a pgvector image) changes only through the
    installer's documented upgrade step, never through this updater. Refused:
    a pull outside the configured core repo (or the agent host's
    ``<repo>:tree-<40 hex>``, once refresh_agent_host has read that repo); a compose up/pull/create/restart/
    stop/rm/down (and the like) that names DB_SERVICE or names no service;
    compose up without --no-deps; compose down; rm/stop/restart/kill (any
    non-read-only verb) naming DB_SERVICE; image rm/rmi/prune of a pgvector ref
    or prune -a. Allowed against the database: ``exec core-postgres psql`` and
    ``exec core-postgres pg_dump`` only.
    """
    argv = [str(a) for a in argv]
    if not argv:
        return True
    repo = core_repo if core_repo is not None else _CORE_REPO
    verb, rest = argv[0], argv[1:]

    def names_db(args):
        return any(DB_SERVICE in a or DB_IMAGE_MARK in a for a in args)

    if verb == "exec":
        operands = [a for a in rest if not a.startswith("-")]
        if operands and operands[0] == DB_SERVICE:
            return len(operands) > 1 and operands[1] in ("psql", "pg_dump")
        return not names_db(operands[:1])
    if verb == "pull":
        refs = [a for a in rest if not a.startswith("-")]
        if len(refs) != 1 or names_db(refs):
            return False
        host_repo = _AGENT_HOST_REPO
        if host_repo and refs[0].startswith(host_repo + ":tree-"):
            return bool(REV_RE.match(refs[0][len(host_repo) + 6 :]))
        return bool(repo) and refs[0].startswith((repo + "@", repo + ":"))
    if verb == "compose":
        flags = [a for a in rest if a.startswith("-")]
        operands = [a for a in rest if not a.startswith("-")]
        if not operands:
            return True
        sub, services = operands[0], operands[1:]
        if sub == "down":
            return False
        if sub in _COMPOSE_MOVES:
            if not services or names_db(services):
                return False
            if sub == "up" and "--no-deps" not in flags:
                return False
            return True
        return not names_db(rest)
    if verb in ("image", "system", "container"):
        sub = rest[0] if rest else ""
        if sub == "prune" and any(a in ("-a", "--all") for a in rest):
            return False
        if verb == "image" and sub in ("inspect", "ls", "list", "history"):
            return True
        if verb == "container" and sub in ("inspect", "ls", "list", "logs", "top"):
            return True
        return not names_db(rest[1:])
    if verb in _READ_ONLY:
        return True
    return not names_db(rest)


def docker(*args, **kw):
    if not db_safe(args):
        verb = " ".join(str(a) for a in args[:2])
        print(f"burrow-update: refused docker {verb}: database_untouchable", file=sys.stderr)
        raise Refused("database_untouchable")
    return run([os.environ.get("BURROW_UPDATE_DOCKER", "/usr/bin/docker"), *args], **kw)


def systemctl(*args):
    return run([os.environ.get("BURROW_UPDATE_SYSTEMCTL", "/usr/bin/systemctl"), *args])


def registry_base(repo):
    override = os.environ.get("BURROW_UPDATE_REGISTRY_URL")
    host, _, path = repo.partition("/")
    if override:
        return override.rstrip("/"), path
    if host == "docker.io":
        host = "registry-1.docker.io"
    return f"https://{host}", path


def _bearer(challenge):
    """The anonymous bearer token a 401 challenge names. The ONLY token flow."""
    if not challenge.lower().startswith("bearer "):
        raise RegistryError("registry asked for non-bearer auth")
    params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
    realm = params.pop("realm", None)
    if not realm or urllib.parse.urlsplit(realm).scheme not in ("http", "https"):
        raise RegistryError("registry token realm is not http(s)")
    url = realm + "?" + urllib.parse.urlencode(params)
    try:
        with urllib.request.urlopen(url, timeout=30) as resp:
            body = json.loads(resp.read(65536))
    except (urllib.error.URLError, OSError, ValueError) as exc:
        raise RegistryError(f"registry token endpoint failed: {exc}") from exc
    token = body.get("token") or body.get("access_token") if isinstance(body, dict) else None
    if not isinstance(token, str):
        raise RegistryError("registry token response has no token")
    return token


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Redirects come back to registry_request as a 3xx, never followed here."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def _http(url, method, headers, cap):
    """One HTTP exchange, no redirect followed: (status, headers, body <= cap + 1)."""
    req = urllib.request.Request(url, method=method, headers=headers)
    try:
        with _OPENER.open(req, timeout=30) as resp:
            return resp.status, resp.headers, resp.read(cap + 1) if method == "GET" else b""
    except urllib.error.HTTPError as exc:
        return exc.code, exc.headers, b""
    except (urllib.error.URLError, OSError, ValueError) as exc:
        raise RegistryError(f"registry unreachable: {exc}") from exc


def _redirect_allowed(location):
    parts = urllib.parse.urlsplit(location)
    if parts.scheme == "https":
        return True
    # Test-only: the fake registry and source server serve plain loopback.
    test = os.environ.get("BURROW_UPDATE_REGISTRY_URL") or os.environ.get(
        "BURROW_UPDATE_SOURCE_URL"
    )
    return bool(test) and parts.hostname == "127.0.0.1"


def _follow_redirect(url, status, answer, body, accept, cap):
    """A GET answered with a redirect is followed once, by hand, to https only,
    WITHOUT the Authorization header; a body over ``cap`` is a RegistryError."""
    if status in (301, 302, 303, 307, 308):
        location = urllib.parse.urljoin(url, (answer.get("Location") if answer else "") or "")
        if not _redirect_allowed(location):
            raise RegistryError("redirected off https")
        status, answer, body = _http(location, "GET", {"Accept": accept}, cap)
    if len(body) > cap:
        raise RegistryError(f"answer over {cap} bytes")
    return status, answer, body


def registry_request(repo, path, method="GET", accept=MANIFEST_TYPES, cap=MANIFEST_CAP):
    """THE registry client: ``<base>/v2/<name>/<path>`` with the anonymous bearer flow.

    Returns (status, headers, body). A GET answered with a redirect (a blob
    store) is followed by hand, once, to https only, WITHOUT the
    Authorization header. A body over ``cap`` is a RegistryError.
    """
    base, name = registry_base(repo)
    url = f"{base}/v2/{name}/{path}"
    headers = {"Accept": accept}
    for attempt in (1, 2):
        status, answer, body = _http(url, method, headers, cap)
        if status == 401:
            if attempt == 2:
                raise RegistryError("registry refused the anonymous token")
            token = _bearer(answer.get("WWW-Authenticate", "") if answer else "")
            headers["Authorization"] = f"Bearer {token}"
            continue
        break
    if method != "GET":
        return status, answer, body
    return _follow_redirect(url, status, answer, body, accept, cap)


def fetch_verified(url, sha256_hex, cap):
    """The bytes at ``url`` when their sha256 is ``sha256_hex``, else RegistryError.

    The same client as the registry's (``_http``, one hand-followed redirect,
    https only) and the same digest check (``verify_digest``), with no token.
    """
    accept = "application/octet-stream, text/plain, */*"
    status, _, body = _follow_redirect(
        url, *_http(url, "GET", {"Accept": accept}, cap), accept, cap
    )
    if status != 200:
        raise RegistryError(f"GET answered {status}")
    return verify_digest(body, "sha256:" + sha256_hex)


SELF_TEST_TIMEOUT_S = 30


def self_test(text, target):
    """Run ``text`` with ``--self-test`` from a temp file beside ``target``.

    None when it exits 0; else why (``self_test_failed: ...``). The temp file
    is removed whatever happens, a timeout included. An updater that compiles
    but cannot start, or cannot read the live updater.env, never replaces a
    working one (it could not self-update again).
    """
    tmp = f"{target}.tmp.selftest.{os.getpid()}"
    try:
        write_atomic(tmp, text, 0o700)
        proc = subprocess.run(
            [sys.executable, "-I", tmp, "--self-test"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=SELF_TEST_TIMEOUT_S,
            check=False,
        )
        return None if proc.returncode == 0 else f"self_test_failed: exit {proc.returncode}"
    except subprocess.TimeoutExpired:
        return f"self_test_failed: no exit within {SELF_TEST_TIMEOUT_S}s"
    except OSError as exc:
        return f"self_test_failed: {exc}"
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def updater_source_base(cfg):
    """The https base self_update fetches from, or None (self-update off).

    UPDATER_SOURCE_URL when set; otherwise, for a ghcr.io repo, its public
    raw-content base (as the render's first-boot host-files fetch derives
    it). The test-only BURROW_UPDATE_SOURCE_URL must be https or loopback.
    """
    test = os.environ.get("BURROW_UPDATE_SOURCE_URL")
    if test:
        parts = urllib.parse.urlsplit(test)
        if parts.scheme == "https" or (parts.scheme == "http" and parts.hostname == "127.0.0.1"):
            return test.rstrip("/")
        return None
    if cfg.get("updater_source"):
        return cfg["updater_source"]
    host, _, path = cfg["repo"].partition("/")
    if host == "ghcr.io" and path.count("/") == 1:
        return f"https://raw.githubusercontent.com/{path}"
    return None


def verify_digest(body, digest):
    """``body`` when its sha256 is ``digest``; otherwise a RegistryError."""
    if not DIGEST_RE.match(digest or "") or "sha256:" + hashlib.sha256(body).hexdigest() != digest:
        raise RegistryError("registry bytes do not match their digest")
    return body


def resolve_digest(repo, tag):
    """The channel tag's digest by HTTP HEAD (anonymous token), no pull; None if absent."""
    status, answer, _ = registry_request(repo, f"manifests/{urllib.parse.quote(tag)}", "HEAD")
    if status == 404:
        return None
    if status != 200:
        raise RegistryError(f"registry HEAD answered {status}")
    digest = answer.get("Docker-Content-Digest", "") if answer else ""
    if not DIGEST_RE.match(digest):
        raise RegistryError("registry answered without a sha256 digest")
    return digest


def host_arch():
    machine = platform.machine().lower()
    return {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(
        machine, machine
    )


def _get_verified(repo, path, digest, cap):
    status, _, body = registry_request(repo, path, "GET", MANIFEST_TYPES, cap)
    if status != 200:
        raise RegistryError(f"registry GET {path.split('/')[0]} answered {status}")
    return verify_digest(body, digest)


def release_config(repo, digest):
    """{labels, compressed_bytes} of ``repo@digest`` from its image config, no pull.

    Manifest by digest (an index picks this host's linux entry and skips
    attestation entries), then the config blob; every hop is checked against
    its sha256. Raises RegistryError on any failure.
    """
    try:
        manifest = json.loads(_get_verified(repo, f"manifests/{digest}", digest, MANIFEST_CAP))
        if manifest.get("mediaType") in INDEX_TYPES or "manifests" in manifest:
            arch = host_arch()
            entry = next(
                (
                    m
                    for m in manifest.get("manifests") or []
                    if (m.get("platform") or {}).get("os") == "linux"
                    and (m.get("platform") or {}).get("architecture") == arch
                ),
                None,
            )
            if entry is None:
                raise RegistryError(f"release has no linux/{arch} image")
            child = entry["digest"]
            manifest = json.loads(_get_verified(repo, f"manifests/{child}", child, MANIFEST_CAP))
        config_digest = manifest["config"]["digest"]
        config = json.loads(
            _get_verified(repo, f"blobs/{config_digest}", config_digest, CONFIG_CAP)
        )
        labels = (config.get("config") or {}).get("Labels") or {}
        if not isinstance(labels, dict):
            raise RegistryError("image config labels are not a map")
        compressed = sum(int(layer.get("size") or 0) for layer in manifest.get("layers") or [])
    except RegistryError:
        raise
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise RegistryError(f"release metadata unreadable: {exc}") from exc
    return {"labels": labels, "compressed_bytes": compressed}


def parse_irreversible_text(text):
    """The irreversible-migrations file as a set: blank and ``#`` lines skipped."""
    return {ln.strip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")}


def parse_irreversible_label(value):
    """A set for ``v1:<comma-joined versions>`` (``v1:`` alone is a real empty list).

    None (ABSENT, not empty) for a missing or empty label or any other prefix.
    """
    if not isinstance(value, str) or not value.startswith("v1:"):
        return None
    return {v.strip() for v in value[3:].split(",") if v.strip()}


def live_meetings_args(stale_hours):
    """docker argv (after ``docker``) counting live meetings within the stale bound.

    bin/burrow-updater-bootstrap (task 01a1b7b6 stage 4) runs the same query.
    """
    sql = (
        "select count(*) from meetings where status = 'live' and started_at > now() - "
        f"interval '{int(stale_hours)} hours'"
    )
    return [
        "exec", PG_CONTAINER, "psql", "-U", PG_USER, "-d", PG_DB,
        "-tAqX", "-v", "ON_ERROR_STOP=1", "-c", sql,
    ]  # fmt: skip


def disk_paths():
    """Where a pull writes: docker's data root and, when present, containerd's store."""
    rc, out, _ = docker("info", "--format", "{{.DockerRootDir}}")
    paths = [out.strip()] if rc == 0 and out.strip() else []
    if os.path.isdir(P(CONTAINERD_ROOT)):
        paths.append(CONTAINERD_ROOT)
    return paths


def free_bytes(paths):
    """The SMALLEST free space (bytes) over ``paths``; None when none can be measured.

    A pull fills whichever filesystem is fuller first, so the floor is held
    against the smallest. An unmeasurable path is skipped, and with nothing
    measured the floor does not apply (the pull itself would fail).
    """
    fixed = os.environ.get("BURROW_UPDATE_FREE_BYTES")
    if fixed:
        return int(fixed)
    sizes = []
    for path in paths:
        try:
            st = os.statvfs(P(path))
        except OSError:
            continue
        sizes.append(st.f_bavail * st.f_frsize)
    return min(sizes) if sizes else None


def full_ref(ref):
    """``ref`` with its Docker Hub repository written out in full.

    docker shows a Docker Hub RepoDigest by its familiar name
    (``example/core@sha256:..``, ``nginx@sha256:..``), while updater.env
    and the override spell it ``docker.io/example/core``.
    """
    name, sep, rest = ref.partition("@")
    first = name.split("/", 1)[0]
    if "/" not in name:
        name = "docker.io/library/" + name
    elif not ("." in first or ":" in first or first == "localhost"):
        name = "docker.io/" + name
    return name + sep + rest


# ---------------------------------------------------------------------------
# The inbox: everything core writes is untrusted.
# ---------------------------------------------------------------------------


def _no_constants(name):
    raise ValueError(f"non-JSON constant {name}")


def _unique_pairs(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError("duplicate key")
        out[key] = value
    return out


def read_untrusted(path):
    """lstat, open O_NOFOLLOW|O_NONBLOCK, fstat S_ISREG, read <= MAX_BYTES + 1, parse."""
    if not stat.S_ISREG(os.lstat(path).st_mode):
        raise Refused("not_regular_file")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Refused("not_regular_file")
        data = b""
        while len(data) <= MAX_BYTES:
            chunk = os.read(fd, MAX_BYTES + 1 - len(data))
            if not chunk:
                break
            data += chunk
    finally:
        os.close(fd)
    if len(data) > MAX_BYTES:
        raise Refused("oversize")
    try:
        obj = json.loads(
            data.decode("utf-8"), object_pairs_hook=_unique_pairs, parse_constant=_no_constants
        )
    except RecursionError as exc:
        raise Refused("nesting") from exc
    except ValueError as exc:
        raise Refused("bad_json") from exc
    if not isinstance(obj, dict):
        raise Refused("not_an_object")
    if any(isinstance(v, dict | list) for v in obj.values()):
        raise Refused("nesting")
    return obj


def validate_request(obj):
    if set(obj) - REQUEST_KEYS:
        raise Refused("unknown_key")
    if obj.get("action") not in ACTIONS:
        raise Refused("bad_action")
    request_id = obj.get("request_id")
    if request_id is not None and not (
        isinstance(request_id, str) and REQUEST_ID_RE.match(request_id)
    ):
        raise Refused("bad_request_id")
    requested_at = obj.get("requested_at")
    if requested_at is not None and not (
        isinstance(requested_at, str) and len(requested_at) <= 64 and requested_at.isprintable()
    ):
        raise Refused("bad_requested_at")
    return {"action": obj["action"], "request_id": request_id}


def validate_settings(obj):
    if set(obj) != SETTINGS_KEYS:
        raise Refused("unknown_key")
    if not isinstance(obj["auto_update"], bool):
        raise Refused("bad_auto_update")
    return {"auto_update": obj["auto_update"]}


def remove_any(path):
    try:
        if stat.S_ISDIR(os.lstat(path).st_mode):
            shutil.rmtree(path)
        else:
            os.unlink(path)
    except FileNotFoundError:
        pass


# ---------------------------------------------------------------------------
# The updater.
# ---------------------------------------------------------------------------


class Updater:
    def __init__(self, cfg, mode):
        global _CORE_REPO
        _CORE_REPO = cfg["repo"]  # the only repo docker() lets a pull name
        self.cfg = cfg
        self.mode = mode
        self.status = read_json(P(STATE + "/status.json"), None) or json.loads(
            initial_status(cfg["channel"], cfg["auto_update_default"])
        )
        self.meta = read_json(P(STATE + "/meta.json"), {})
        settings = read_json(P(STATE + "/settings"), {})
        self.auto_update = settings.get("auto_update", cfg["auto_update_default"]) is True
        self.seq = 0
        self.proxy_log_tried = False

    # -- state ----------------------------------------------------------------

    def state_path(self, name):
        return P(f"{STATE}/{name}")

    def previous(self):
        text = read_text(self.state_path("previous_digest"))
        return text.strip() if text else None

    def pinned(self):
        text = read_text(self.state_path("pinned"))
        ref = text.strip() if text else None
        return ref if ref and self.cfg["ref_re"].match(ref) else None

    def bad_digests(self):
        value = read_json(self.state_path("bad_digests"), [])
        return [d for d in value if isinstance(d, str) and DIGEST_RE.match(d)]

    def mark_bad(self, ref):
        bad = self.bad_digests()
        digest = ref.rpartition("@")[2]
        if digest not in bad:
            bad.append(digest)
        write_atomic(self.state_path("bad_digests"), json.dumps(bad) + "\n", 0o600)

    def pin(self, ref):
        write_atomic(self.state_path("pinned"), ref + "\n", 0o600)
        self.write_override(ref)

    def reassert_override(self):
        self.write_override(self.pinned())

    def write_override(self, ref):
        # Never a line for a service compose.yaml does not have: compose refuses it.
        compose = read_text(P(INSTALL_ROOT + "/compose.yaml")) or ""
        proxy = f"\n  {PROXY_CONTAINER}:\n" in compose and bool(self.meta.get("proxy_cap"))
        write_atomic(P(OVERRIDE), override_text(ref, proxy), 0o644)

    def result(self, value, **fields):
        assert value in RESULTS, value
        self.status["last_result"] = value
        self.status.update(fields)
        return value

    def save_meta(self):
        write_atomic(self.state_path("meta.json"), json.dumps(self.meta) + "\n", 0o600)

    def save(self):
        self.status["channel"] = self.cfg["channel"]
        self.status["auto_update"] = self.auto_update
        self.status["deferred_since"] = self.meta.get("deferred_since")
        self.save_meta()
        write_atomic(self.state_path("status.json"), status_text(self.status), 0o600)
        write_atomic(P(STATUS), status_text(self.status), 0o644)

    # -- docker ---------------------------------------------------------------

    def running_ref(self):
        """``<repo>@sha256:..`` of the running core image, or None (not pinnable)."""
        rc, image_id, _ = docker("inspect", "--format", "{{.Image}}", CORE_SERVICE)
        if rc != 0 or not image_id.strip():
            return None
        rc, out, _ = docker(
            "image", "inspect", "--format", "{{json .RepoDigests}}", image_id.strip()
        )
        if rc != 0:
            return None
        try:
            digests = json.loads(out)
        except ValueError:
            return None
        refs = [full_ref(d) for d in digests or [] if isinstance(d, str)]
        matching = [d for d in refs if self.cfg["ref_re"].match(d)]
        for repo in [self.cfg["repo"], *self.cfg["rollback_repos"]]:
            for ref in matching:
                if ref.startswith(repo + "@"):
                    return ref
        return None

    def commit_of(self, ref):
        label = "{{index .Config.Labels " + json.dumps(REVISION_LABEL) + "}}"
        rc, out, _ = docker("image", "inspect", "--format", label, ref)
        value = out.strip()
        if rc != 0 or value in ("", "unknown", "<no value>"):
            return None
        return value

    def irreversible_list(self, ref):
        rc, out, _ = docker(
            "run", "--rm", "--pull", "never", "--network", "none",
            "--entrypoint", "cat", ref, IRREVERSIBLE_LIST,
        )  # fmt: skip
        if rc != 0:
            return None
        return parse_irreversible_text(out)

    def live_meetings(self):
        """Count of live meetings (started within the stale bound); None on ANY error."""
        rc, out, _ = docker(*live_meetings_args(self.cfg["stale_hours"]))
        if rc != 0 or not re.fullmatch(r"\d+", out.strip()):
            return None
        return int(out.strip())

    def meeting_hold(self):
        """True (and status deferred_meeting_live) when a meeting is live or unknowable."""
        count = self.live_meetings()
        if count is None or count > 0:
            if not self.meta.get("deferred_since"):
                self.meta["deferred_since"] = iso(now())  # kept across deferrals
            self.result("deferred_meeting_live")
            return True
        self.meta["deferred_since"] = None
        return False

    def dump_database(self):
        tmp = P(DUMP) + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as handle:
            rc, _, _ = docker(
                "exec", PG_CONTAINER, "pg_dump", "-U", PG_USER, "-d", PG_DB, "-Fc",
                stdout=handle,
            )  # fmt: skip
            handle.flush()
            os.fsync(handle.fileno())
        if rc != 0:
            os.unlink(tmp)
            return None
        os.replace(tmp, P(DUMP))  # keep 1
        return DUMP

    def healthy(self, expected_commit):
        """Health.Status healthy AND /health ok AND commit matches, within the timeout."""
        deadline = time.monotonic() + self.cfg["health_timeout"]
        fmt = "{{if .State.Health}}{{.State.Health.Status}}{{end}}"
        while True:
            rc, out, _ = docker("inspect", "--format", fmt, CORE_SERVICE)
            if rc == 0 and out.strip() == "healthy":
                rc, body, _ = docker(
                    "exec", CORE_SERVICE, "wget", "-qO-", "http://localhost:4000/health"
                )
                try:
                    health = json.loads(body) if rc == 0 else {}
                except ValueError:
                    health = {}
                if (
                    isinstance(health, dict)
                    and health.get("status") == "ok"
                    and (expected_commit is None or health.get("commit") == expected_commit)
                ):
                    return True
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            time.sleep(min(POLL_S, remaining))

    def compose_up(self):
        rc, _, _ = docker("compose", "up", "-d", "--no-deps", CORE_SERVICE, cwd=P(INSTALL_ROOT))
        return rc == 0

    def switch_to(self, ref):
        """Override -> compose up -> health wait. True when healthy."""
        self.pin(ref)
        return self.compose_up() and self.healthy(self.commit_of(ref))

    def retained_ids(self):
        """Image IDs prune_images keeps; None when core-platform cannot be inspected."""
        rc, out, _ = docker("inspect", "--format", "{{.Image}}", CORE_SERVICE)
        running = out.strip()
        if rc != 0 or not running:
            return None
        ids = {running}
        previous = self.previous()
        if previous and self.cfg["ref_re"].match(previous):
            rc, out, _ = docker("image", "inspect", "--format", "{{.Id}}", previous)
            if rc == 0 and out.strip():
                ids.add(out.strip())
        return ids

    def prune_images(self):
        """Remove every superseded core image; runs after every run, never raises.

        Retained, by image ID: the core-platform container's image and the
        local image of state/previous_digest (the rollback target); after a
        hold the candidate goes too. By ID, so an untagged or digest-only
        running image is kept with all its refs. A candidate is a
        ``<repo>@<digest>`` row of the core or a rollback repo, removed by
        that ref (never by ID or ``image prune``: db_safe sees it); ``<none>``
        rows are left. FAIL CLOSED: core-platform not inspectable, nothing
        removed. Records status["last_prune"] = {removed, kept, error}.
        """
        removed = kept = 0
        error = None
        try:
            retained = self.retained_ids()
            if retained is None:
                error = "core-platform could not be inspected; nothing removed"
            else:
                seen = set()
                failed = 0
                for repo in dict.fromkeys([self.cfg["repo"], *self.cfg["rollback_repos"]]):
                    rc, out, _ = docker(
                        "image", "ls", "--no-trunc", "--digests",
                        "--format", "{{.ID}} {{.Repository}}@{{.Digest}}", repo,
                    )  # fmt: skip
                    if rc != 0:
                        error = f"image ls failed for {repo}"
                        continue
                    for line in out.splitlines():
                        image_id, _, name = line.strip().partition(" ")
                        ref = full_ref(name.strip()) if name.strip() else ""
                        if not image_id or not self.cfg["ref_re"].match(ref) or ref in seen:
                            continue
                        seen.add(ref)
                        if image_id in retained:
                            kept += 1
                            continue
                        rc, _, _ = docker("image", "rm", ref)
                        if rc == 0:
                            removed += 1
                        else:
                            kept += 1
                            failed += 1
                if failed and error is None:
                    error = f"image rm failed for {failed} ref(s)"
        except Exception as exc:  # noqa: BLE001  a prune never fails the run
            error = f"prune failed: {exc}"
        self.status["last_prune"] = {"removed": removed, "kept": kept, "error": error}

    def current_info(self, ref):
        return {"digest": ref, "commit": self.commit_of(ref)} if ref else None

    # -- the inbox ------------------------------------------------------------

    def drain_inbox(self):
        """Settings are applied here; returns the accepted request, or None."""
        try:
            names = os.listdir(P(INBOX))
        except FileNotFoundError:
            return None
        request = None
        for name in sorted(names, key=lambda n: (n != "settings.json", n)):
            src = os.path.join(P(INBOX), name)
            if name not in ("request.json", "settings.json"):
                remove_any(src)
                self.refuse(None, "unexpected_file")
                continue
            self.seq += 1
            dest = os.path.join(P(CONSUMED), f"{int(now() * 1000):015d}-{self.seq:02d}-{name}")
            try:
                os.rename(src, dest)  # out of core's reach before it is read
            except OSError:
                remove_any(src)
                continue
            try:
                obj = read_untrusted(dest)
                if name == "settings.json":
                    settings = validate_settings(obj)
                    write_atomic(self.state_path("settings"), json.dumps(settings) + "\n", 0o600)
                    self.auto_update = settings["auto_update"]
                    continue
                req = validate_request(obj)
                last = self.meta.get("last_request_at")
                if isinstance(last, int | float) and now() - last < RATE_LIMIT_S:
                    self.refuse(req["request_id"], "rate_limited")
                    remove_any(dest)
                    continue
                self.meta["last_request_at"] = now()
                request = req
            except Refused as exc:
                remove_any(dest)
                self.refuse(None, str(exc))
            except Exception:  # noqa: BLE001  every failure on untrusted input is a refusal
                remove_any(dest)
                self.refuse(None, "unreadable")
        self.cap_consumed()
        return request

    def cap_consumed(self):
        names = sorted(os.listdir(P(CONSUMED)))
        for name in names[: max(0, len(names) - CONSUMED_KEEP)]:
            remove_any(os.path.join(P(CONSUMED), name))

    def refuse(self, request_id, reason):
        self.status["last_request"] = {
            "request_id": request_id,
            "result": "refused",
            "reason": reason,
        }
        self.result("refused")

    # -- flows ----------------------------------------------------------------

    def run(self):
        """One updater run; prune_images runs after it whatever the result,
        also when docker() raised Refused (main records that error)."""
        self.note_version()
        self.revive_proxy()
        try:
            self.run_once()
            if self.mode == "timer":
                self.restart_agents()
                self.refresh_proxy_log()
        finally:
            if self.mode == "timer":
                try:
                    self.heal_agent_host_setup()
                except Exception:  # noqa: BLE001  never skips the prune
                    pass
            self.prune_images()
            self.record_disk()

    def note_version(self):
        """status["updater"] with this file's version; self_update fills in the rest."""
        previous = self.status.get("updater") or {}
        self.status["updater"] = {
            "version": UPDATER_VERSION,
            "available_version": previous.get("available_version"),
            "replaced_at": previous.get("replaced_at"),
            "error": None,
        }

    def prune_only(self):
        """``--prune-only`` (bootstrap.sh frees a full disk at once): the prune and
        the disk measurement, nothing else. Returns the number removed."""
        self.note_version()
        self.prune_images()
        self.record_disk()
        return self.status["last_prune"]["removed"]

    def run_once(self):
        if self.mode == "timer":
            # A path unit that hit its trigger limit stays failed until reset.
            systemctl("reset-failed", PATH_UNIT)
            systemctl("start", PATH_UNIT)
        self.status["error"] = None
        self.reassert_override()
        request = self.drain_inbox()
        current = self.running_ref()
        self.status["last_checked_at"] = iso(now())
        if current is None:
            # No RepoDigest (a preloaded image, a foreign repo): never switch.
            self.result("not_pinnable", current=None)
            if request:
                self.record_request(request, "refused", "not_pinnable")
            return
        if self.pinned() is None:
            # First run of ANY channel: pin what runs. The file only; it takes
            # effect at the next compose up, so pinning restarts nothing.
            self.pin(current)
        self.status["current"] = self.current_info(current)
        if request is not None:
            reason = self.handle_request(request, current)
            result = self.status["last_result"]
            if result == "pinned":
                result = "refused"
            self.record_request(request, result, reason)
        elif self.mode == "timer":
            if self.cfg["channel"] == "pinned":
                self.result("pinned")  # the timer never resolves a tag
            else:
                self.forward(current, requested=False)

    def record_request(self, request, result, reason=None):
        self.status["last_request"] = {
            "request_id": request["request_id"],
            "result": result,
            "reason": reason,
        }

    def handle_request(self, request, current):
        action = request["action"]
        if action == "rollback":
            return self.requested_rollback(current)
        if self.cfg["channel"] == "pinned":
            self.result("pinned")  # update (and check) refused; rollback above is allowed
            return "pinned"
        if action == "check":
            return self.forward(current, requested=False, check_only=True)
        return self.forward(current, requested=True)

    def forward(self, current, requested, check_only=False):
        """Channel tag -> (holds) -> switch -> health -> ok or auto-rollback. Returns a reason."""
        repo, tag = self.cfg["repo"], f"{self.cfg['flavour']}-{self.cfg['channel']}"
        try:
            digest = resolve_digest(repo, tag)
        except RegistryError as exc:
            self.result("no_release_on_channel", error=str(exc))
            return "registry_error"
        if digest is None:
            self.result("no_release_on_channel", available=None)
            return
        new = f"{repo}@{digest}"
        # Self-update from the channel release's labels, on every run that
        # resolved the tag: before the up-to-date, check-only, hold and disk
        # decisions, and whatever auto_update says (it is how a fix reaches an
        # install that is not moving). The pinned channel never gets here.
        labels = self.release_labels(new)
        if labels is not None:
            self.self_update(labels)
        if new == current or digest == current.rpartition("@")[2]:
            self.result("up_to_date", available=None, pending_irreversible=None)
            if not check_only:
                # Retries an agent-host refresh an earlier run could not finish.
                self.refresh_agent_host(labels)
            return
        if digest in self.bad_digests():
            self.result("skipped_bad_digest", available=None)
            return
        self.status["available"] = {"digest": new}
        if check_only or (not self.auto_update and self.mode == "timer"):
            self.result("checked")
            return
        # Irreversible migrations: new minus running. Decided BEFORE any pull
        # from the release's label (or a cached verdict for this digest); a
        # hold needs no pull and runs nothing from the candidate.
        crossing = self.known_crossing(new, current)
        if crossing and not requested:
            self.result("held_irreversible", pending_irreversible=crossing)
            return None
        # The free-disk floor, right before the pull (a hold decided from the
        # labels above never gets here: it needs no pull).
        if self.disk(digest)["low"]:
            # What the prune frees may be enough: prune now and measure again.
            self.prune_images()
            if self.disk(digest)["low"]:
                self.result("low_disk")
                return "low_disk"
        rc, _, _ = docker("pull", new)
        if rc != 0:
            self.result("checked", error="pull_failed")
            return "pull_failed"
        if crossing is None:
            # No label (or the registry read failed): read the pulled image's
            # file, and keep the verdict so the next run does not pull again.
            new_list = self.irreversible_list(new)
            old_list = self.irreversible_list(current) or set()
            if new_list is None:
                crossing = ["<new image has no irreversible-migrations list>"]
            else:
                crossing = sorted(new_list - old_list)
            # Keyed by the running image too: the crossing is new minus IT.
            self.meta["verdict"] = {"digest": digest, "from": current, "crossing": crossing}
            if crossing and not requested:
                # prune_images (run's finally) deletes the pulled candidate.
                self.result("held_irreversible", pending_irreversible=crossing)
                return None
        crossed = False
        if crossing:
            # Only Update now crosses, and only after a dump of the database.
            if self.meeting_hold():
                return
            if self.dump_database() is None:
                self.result("refused")
                return "dump_failed"
            crossed = True
        if self.meeting_hold():
            return
        # previous_digest BEFORE the override changes (fsync in write_atomic).
        write_atomic(self.state_path("previous_digest"), current + "\n", 0o600)
        if crossed:
            # The crossing too: a run killed mid-switch never reaches save(),
            # and a rollback asked for afterwards must still be refused. The
            # marker only blocks while ``new`` is the running image, so one
            # left by a switch that never happened blocks nothing.
            self.meta["crossed_into"] = new
            self.save_meta()
        self.refresh_proxy_log(switching=True)
        if self.switch_to(new):
            self.meta["crossed_into"] = new if crossed else None
            self.result("ok", available=None, pending_irreversible=None, dump=None)
            self.status["current"] = self.current_info(new)
            self.refresh_agent_host(labels)
            return
        self.mark_bad(new)
        if crossed:
            # The schema moved forward; the old image must not run against it.
            self.meta["crossed_into"] = new
            self.result("failed_rollback_blocked", dump=DUMP, pending_irreversible=crossing)
            return
        self.auto_rollback(new, current)
        return None

    # -- the full_machine agent host ----------------------------------------

    def refresh_agent_host(self, labels):
        """Bring AH_DIR to the release's agent-host tree (module docstring); never raises.

        No-op unless AH_DIR/src/main.ts and AH_UNIT exist. Equal trees:
        ``current``, nothing touched. Not active after the restart: the
        previous copy, unit and versions.env go back (``rolled_back``) and
        that tree is skipped until the label changes.
        """
        if not (os.path.isfile(P(AH_DIR + "/src/main.ts")) and os.path.isfile(P(AH_UNIT))):
            return
        info = dict(self.status.get("agent_host") or {})
        live = read_tree(P(AH_DIR + "/BUILD_TREE"))
        info.update(expected=None, result=None, error=None)
        for key in ("previous_tree", "refreshed_at", "agents_restart_pending", "bad_tree",
                    "setup_rewritten"):  # fmt: skip
            info.setdefault(key, None)
        try:
            info["result"] = self._refresh_agent_host(labels or {}, live, info)
        except Exception as exc:  # noqa: BLE001  never fails core's run
            info.update(result="failed", error=f"{type(exc).__name__}: {exc}")
        info["tree"] = read_tree(P(AH_DIR + "/BUILD_TREE"))
        self.status["agent_host"] = info

    def _refresh_agent_host(self, labels, live, info):
        global _AGENT_HOST_REPO
        want = info["expected"] = labels.get(AH_TREE_LABEL)
        if not REV_RE.match(want or ""):
            return "no_label"
        if live == want:
            self.pin_tree(want, info)  # a run that died after the restart left these
            return "current"
        if info["bad_tree"] == want:
            return "skipped_bad_tree"
        found = re.search(r"^image='([^'@\s]+)'$", read_text(P(AH_SETUP)) or "", re.M)
        repo = re.sub(r":[^/:]*$", "", found.group(1)) if found else ""
        if not REPO_RE.match(repo):
            return "no_image"
        _AGENT_HOST_REPO = repo  # db_safe lets a pull name <repo>:tree-<40 hex>
        ref = f"{repo}:tree-{want}"
        if self.disk()["low"]:
            return "low_disk"
        rc, _, err = docker("pull", ref)  # the routine's create names the same ref
        if rc != 0:
            info["error"] = err.strip()[-300:]
            return (
                "image_missing" if re.search(r"not found|manifest unknown", err) else "pull_failed"
            )
        dest, versions, unit = P(AH_DIR), read_text(P(AH_VERSIONS)), read_text(P(AH_UNIT))
        write_agent_host_install()
        rc, _, err = run(["/bin/sh", P(AH_INSTALL), ref, "never", want])
        if rc != 0:
            self.put_back(AH_VERSIONS, versions)
            info["error"] = MISMATCH if rc == 5 else err.strip()[-300:]
            return {3: "image_missing", 5: "tree_mismatch", 6: "tools_failed"}.get(
                rc, "copy_failed"
            )
        packaged = read_text(dest + "/packaging/" + AH_SERVICE)
        if packaged not in (None, unit):
            self.put_back(AH_UNIT, packaged)
        if self.restart_agent_host():
            self.pin_tree(want, info)
            info.update(previous_tree=live, refreshed_at=iso(now()), agents_restart_pending=want)
            return "refreshed"
        remove_any(dest)
        os.rename(dest + ".previous", dest)
        self.put_back(AH_UNIT, unit)
        self.put_back(AH_VERSIONS, versions)
        info.update(bad_tree=want, error=f"{AH_SERVICE} not active on {want}")
        return "rolled_back" if self.restart_agent_host() else "rollback_failed"

    def pin_tree(self, want, info):
        """Tree file and setup rewrite: a boot installs <repo>:tree-<want>."""
        if read_tree(P(AH_TREE_FILE)) != want:
            write_atomic(P(AH_TREE_FILE), want + "\n", 0o644)
        text = read_text(P(AH_SETUP)) or ""
        setup = rewrite_setup_script(text)
        if setup:
            write_atomic(P(AH_SETUP), setup, 0o755)
        info["setup_rewritten"] = bool(setup) or f"exec sh {AH_INSTALL} " in text

    def quiet_hour(self):
        return (time.localtime(now()).tm_hour - self.cfg["restart_hour"]) % 24 <= 2

    def refresh_proxy_log(self, switching=False):
        """Bring PROXY_LOG to the proxy (module docstring), at most once per run; never raises."""
        if self.proxy_log_tried:
            return
        self.proxy_log_tried = switching
        try:
            result = self._refresh_proxy_log(switching)
        except Exception:  # noqa: BLE001  never fails core's run
            result = "failed"
        self.note_proxy(result)

    def note_proxy(self, result):
        if self.meta.get("proxy_replace") == "down":
            result = "proxy_down"
        self.status["proxy_log"] = {"result": result, "at": iso(now())}

    def revive_proxy(self):
        """Every run, until the proxy listens: only after replace_proxy left none
        ("down"). One its owner stopped is not touched."""
        if self.meta.get("proxy_replace") != "down":
            return
        if self.proxy_up():
            self.meta["proxy_replace"] = "done" if self.meta.get("proxy_cap") else "failed"
        else:
            print("burrow-update: the proxy is down, next try at the next run", file=sys.stderr)
        self.save_meta()
        self.note_proxy("replace_failed")

    def _refresh_proxy_log(self, switching):
        path, before = P(PROXY_FILE), self.state_path(PROXY_BEFORE)
        if os.path.exists(before):
            # A run ended between the write and the reload: the old file first,
            # unless somebody has edited it since.
            old, text = read_exact(before), read_exact(path)
            half = half_written(text, old)
            if half:
                write_in_place(path, old.encode("utf-8"))
            os.unlink(before)
            if not half:
                return "interrupted"
        if not os.path.lexists(path):
            return "no_file"
        text = read_exact(path)
        new, reason = with_proxy_log(text)
        if reason == "current":
            return self.replace_proxy(text, switching)
        if new is None:
            return reason
        if not switching and not (self.quiet_hour() and self.live_meetings() == 0):
            return "waiting"
        rc, seen, _ = docker("exec", PROXY_CONTAINER, "cat", PROXY_MOUNT, timeout=60)
        if rc:
            return "not_running"
        if seen != text:
            return "other_file"  # it runs from a file replaced since: not ours to load
        if not self.proxy_accepts(new):
            return "invalid"
        write_atomic(before, text, 0o600)
        write_in_place(path, new.encode("utf-8"))
        caddy = ("caddy", "reload", "--config", PROXY_MOUNT, "--adapter", "caddyfile")
        if docker("exec", PROXY_CONTAINER, *caddy, timeout=60)[0]:
            write_in_place(path, text.encode("utf-8"))  # the proxy runs what it ran
            os.unlink(before)
            return "reload_failed"
        os.unlink(before)
        return "updated"

    def proxy_accepts(self, text):
        caddy = ("caddy", "validate", "--config", "-", "--adapter", "caddyfile")
        data = text.encode("utf-8")
        return not docker("exec", "-i", PROXY_CONTAINER, *caddy, data=data, timeout=60)[0]

    def replace_proxy(self, text, switching):
        """A new proxy container with a bounded log, once, when the old one needs it."""
        if self.meta.get("proxy_replace"):
            return "replace_failed" if self.meta["proxy_replace"] == "failed" else "current"
        fmt = "[{{json .Created}},{{json .HostConfig.LogConfig}}]"
        rc, out, _ = docker("inspect", "--format", fmt, PROXY_CONTAINER)
        if rc:
            return "not_running"
        created, log = json.loads(out)
        bounded = log["Type"] != "json-file" or "max-size" in (log["Config"] or {})
        if bounded and created[:19] >= iso(os.stat(P(PROXY_FILE)).st_mtime)[:19]:
            self.meta["proxy_replace"] = "done"
            return "current"
        if not switching:
            return "current"
        if not self.proxy_accepts(text):  # it runs an older file; this one would not start
            return "invalid"
        # "down" until it listens: a run cut short here is picked up by the next.
        self.meta.update(proxy_cap=True, proxy_replace="down")
        self.save_meta()
        self.reassert_override()
        if self.proxy_up("--force-recreate"):
            self.meta["proxy_replace"] = "done"
            return "replaced"
        self.meta["proxy_cap"] = None
        self.save_meta()
        self.reassert_override()
        self.revive_proxy()
        return "replace_failed"

    def proxy_up(self, *flags):
        """``compose up`` of the proxy alone, then it listens."""
        up = ("compose", "up", "-d", "--no-deps", "--pull", "never", *flags, "-t", "3")
        if docker(*up, PROXY_CONTAINER, cwd=P(INSTALL_ROOT), timeout=120)[0]:
            return False
        # 127.0.0.1: localhost is ::1 first in there. Port 80 for an owner's "admin off".
        ask = ("sh", "-c", "nc -z 127.0.0.1 2019 || nc -z 127.0.0.1 80")
        deadline = time.monotonic() + float(os.environ.get("BURROW_UPDATE_PROXY_WAIT_S", 15))
        while docker("exec", PROXY_CONTAINER, *ask, timeout=10)[0]:
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.5)
        return True

    def restart_agents(self):
        """Restart the active agent units once per pending tree (module docstring)."""
        info = self.status.get("agent_host") or {}
        tree = info.get("agents_restart_pending")
        if not tree or tree == info.get("agents_restarted_tree"):
            info["agents_restart_pending"] = None
            return
        if not self.quiet_hour():
            return
        if self.live_meetings() != 0:  # None (unknowable) waits too
            return
        rc, out, err = systemctl(
            "list-units", "burrow-agent@*.service", "--state=active", "--plain", "--no-legend"
        )
        if rc:
            info["agents_restart_error"] = err.strip()[-200:]
            return
        units = [u for u in dict.fromkeys(out.split()) if re.fullmatch(AGENT_UNIT_RE, u)]
        failed = [u for u in units if systemctl("restart", u)[0]]
        info.update(
            agents_restart_pending=None,
            agents_restarted_at=iso(now()),
            agents_restarted_tree=tree,
            agents_restarted=len(units) - len(failed),
            agents_restart_failed=failed,
            agents_restart_error=None,
        )

    def heal_agent_host_setup(self):
        """A boot setup that failed (a full disk or a registry outage) stays failed and
        leaves the host down: units older than the setup timer never retry it.
        Failed setup: reset-failed, start it (``setup_restarted``). Setup active,
        host enabled and inactive: start the host (``host_started``). Else ``ok``.
        Starts are --no-block. No-op without AH_SETUP_UNIT; never raises."""
        if not os.path.isfile(P(AH_SETUP_UNIT)):
            return
        info = self.status["agent_host"] = dict(self.status.get("agent_host") or {})
        info.update(setup_heal=None, setup_heal_error=None)
        try:
            info["setup_heal"] = self._heal_agent_host_setup()
        except Exception as exc:  # noqa: BLE001  never fails core's run
            info.update(setup_heal="failed", setup_heal_error=f"{type(exc).__name__}: {exc}")

    def _heal_agent_host_setup(self):
        state = {}
        for unit in (AH_SETUP_SERVICE, AH_SERVICE):
            rc, out, err = systemctl("show", "-p", "ActiveState", "-p", "UnitFileState", unit)
            if rc:
                raise OSError(f"show {unit}: rc {rc} {err.strip()[-200:]}")
            state[unit] = dict(ln.partition("=")[::2] for ln in out.splitlines())
        setup, host = state[AH_SETUP_SERVICE], state[AH_SERVICE]
        start = ("start", "--no-block")
        if setup.get("ActiveState") == "failed":
            steps = [("reset-failed", AH_SETUP_SERVICE), (*start, AH_SETUP_SERVICE)]
            result = "setup_restarted"
        elif setup.get("ActiveState") == "active" and host == {
            "ActiveState": "inactive",
            "UnitFileState": "enabled",
        }:
            steps, result = [(*start, AH_SERVICE)], "host_started"
        else:
            return "ok"
        for argv in steps:
            rc, _, err = systemctl(*argv)
            if rc:
                raise OSError(f"{' '.join(argv)}: rc {rc} {err.strip()[-200:]}")
        return result

    def put_back(self, path, text):
        """Write ``text`` to ``path`` when it differs (a unit file: daemon-reload)."""
        if text is not None and read_text(P(path)) != text:
            write_atomic(P(path), text, 0o644)
            if path == AH_UNIT:
                systemctl("daemon-reload")

    def restart_agent_host(self):
        """Restart AH_SERVICE; True once it is active on AH_STREAK polls in a row."""
        systemctl("restart", AH_SERVICE)
        interval = float(os.environ.get("BURROW_UPDATE_AGENT_HOST_POLL_S", AH_POLL_S))
        streak = 0
        for _ in range(AH_POLLS):
            streak = streak + 1 if systemctl("is-active", AH_SERVICE)[1].strip() == "active" else 0
            if streak >= AH_STREAK:
                return True
            time.sleep(interval)
        return False

    def release_labels(self, new):
        """The release's burrow.* and revision labels, read once per digest; None on failure."""
        repo, _, digest = new.rpartition("@")
        cached = self.meta.get("release")
        if (
            isinstance(cached, dict)
            and cached.get("digest") == digest
            and isinstance(cached.get("labels"), dict)
        ):
            return cached["labels"]
        try:
            info = release_config(repo, digest)
        except RegistryError:
            return None
        labels = {
            k: v
            for k, v in info["labels"].items()
            if isinstance(k, str)
            and isinstance(v, str)
            and (k.startswith("burrow.") or k == REVISION_LABEL)
        }
        self.meta["release"] = {
            "digest": digest,
            "labels": labels,
            "compressed_bytes": info["compressed_bytes"],
        }
        return labels

    def self_update(self, labels):
        """Replace bin/burrow-update with the release's updater when it is newer.

        Requires the revision label (40 hex) and burrow.updater.sha256 (64
        hex); fetches ``<source base>/<revision>/<repo path>`` (at most 512
        KiB), and installs it only when its sha256 is the label's, it
        compiles, its UPDATER_VERSION is strictly greater than this one, its
        bytes differ from the installed file and it passes ``--self-test``
        (it starts and reads the live updater.env). Takes effect at the next
        run (no re-exec). Records status["updater"]; never raises.
        """
        previous = self.status.get("updater") or {}
        info = {
            "version": UPDATER_VERSION,
            "available_version": None,
            "replaced_at": previous.get("replaced_at"),
            "error": None,
        }
        try:
            revision = labels.get(REVISION_LABEL) or ""
            want = labels.get(UPDATER_SHA_LABEL) or ""
            if not REV_RE.match(revision) or not SHA256_RE.match(want):
                info["error"] = "the release names no updater (revision and sha256 labels)"
                return
            base = updater_source_base(self.cfg)
            if base is None:
                info["error"] = "no updater source for this repo"
                return
            path = P(UPDATER_PATH)
            try:
                with open(path, "rb") as handle:
                    installed = handle.read()
            except FileNotFoundError:
                installed = None
            if installed is not None and hashlib.sha256(installed).hexdigest() == want:
                info["available_version"] = UPDATER_VERSION
                return  # the release's updater is the installed one
            body = fetch_verified(f"{base}/{revision}/{UPDATER_REPO_PATH}", want, UPDATER_CAP)
            text = body.decode("utf-8")
            compile(text, UPDATER_PATH, "exec")
            found = VERSION_RE.search(text)
            available = int(found.group(1)) if found else None
            info["available_version"] = available
            if available is None or available <= UPDATER_VERSION:
                info["error"] = f"release updater version {available} is not newer"
                return
            if body == installed:
                info["error"] = "release updater is already installed"
                return
            # Last: the new updater must start and read this install's config.
            failed = self_test(text, path)
            if failed:
                info["error"] = failed
                return
            write_atomic(path, text, 0o755)
            info["replaced_at"] = iso(now())
        except (RegistryError, SyntaxError, ValueError, OSError) as exc:
            info["error"] = f"{type(exc).__name__}: {exc}"
        except Exception as exc:  # noqa: BLE001  a self-update never fails the run
            info["error"] = f"{type(exc).__name__}: {exc}"
        finally:
            self.status["updater"] = info

    def known_crossing(self, new, current):
        """The crossing list when it is known without a pull, else None.

        From the release label (old list read from the running image), or
        from the verdict a previous run recorded for this digest.
        """
        labels = self.release_labels(new)
        new_list = parse_irreversible_label((labels or {}).get(IRREVERSIBLE_LABEL))
        if new_list is not None:
            old_list = self.irreversible_list(current) or set()
            return sorted(new_list - old_list)
        verdict = self.meta.get("verdict")
        digest = new.rpartition("@")[2]
        if (
            isinstance(verdict, dict)
            and verdict.get("digest") == digest
            and verdict.get("from") == current
            and isinstance(verdict.get("crossing"), list)
            and all(isinstance(v, str) for v in verdict["crossing"])
        ):
            return list(verdict["crossing"])
        return None

    def disk(self, digest=None):
        """Measure free space against the floor for ``digest``; sets status["disk"].

        floor = max(DISK_FLOOR_BYTES, 3 x the release's compressed layer
        bytes, when its metadata was read: see release_labels).
        """
        release = self.meta.get("release")
        compressed = 0
        if isinstance(release, dict) and digest and release.get("digest") == digest:
            compressed = release.get("compressed_bytes") or 0
        floor = max(self.cfg["disk_floor"], 3 * int(compressed))
        free = free_bytes(disk_paths())
        self.status["disk"] = {
            "free_bytes": free,
            "floor_bytes": floor,
            "low": free is not None and free < floor,
            "checked_at": iso(now()),
        }
        return self.status["disk"]

    def record_disk(self):
        """status["disk"] after every run (after the prune); never raises."""
        available = (self.status.get("available") or {}).get("digest") or ""
        try:
            self.disk(available.rpartition("@")[2] or None)
        except Exception as exc:  # noqa: BLE001  a measurement never fails the run
            self.status["disk"] = {"error": f"disk not measured: {exc}"}

    def auto_rollback(self, bad, previous):
        """Runs EVEN IF a meeting is live: core is down anyway. Never loops."""
        healthy = self.switch_to(previous)
        self.status["last_rollback"] = {
            "at": iso(now()),
            "from": self.commit_of(bad) or bad,
            "to": self.commit_of(previous) or previous,
        }
        if healthy:
            self.result("rolled_back")
            self.status["current"] = self.current_info(previous)
        else:
            self.result("rollback_failed")

    def requested_rollback(self, current):
        previous = self.previous()
        if not previous or not self.cfg["ref_re"].match(previous):
            self.result("refused")
            return "no_previous_digest"
        if previous == current:
            self.result("refused")
            return "already_on_previous"
        if self.meta.get("crossed_into") == current:
            self.result("refused")
            return "rollback_blocked_irreversible"
        if self.meeting_hold():
            return None
        # The rolled-from digest is bad, so the next timer run does not
        # re-apply it; previous_digest is kept.
        self.mark_bad(current)
        healthy = self.switch_to(previous)
        self.status["last_rollback"] = {
            "at": iso(now()),
            "from": self.commit_of(current) or current,
            "to": self.commit_of(previous) or previous,
        }
        if healthy:
            self.result("rolled_back")
            self.status["current"] = self.current_info(previous)
        else:
            self.result("rollback_failed")
        return None


def main(argv=None):
    parser = argparse.ArgumentParser(prog="burrow-update")
    parser.add_argument(
        "--mode",
        choices=("timer", "path"),
        help="default: path when started by burrow-updater.path ($TRIGGER_UNIT), else timer",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="load the live updater.env and state and exit: no lock, no writes, no network",
    )
    parser.add_argument(
        "--prune-only",
        action="store_true",
        help="remove superseded core images and exit: no registry read, no pull, no switch",
    )
    parser.add_argument(
        "--write-agent-host-install",
        action="store_true",
        help="write bin/burrow-agent-host-install (the setup script's copy routine) and exit",
    )
    args = parser.parse_args(argv)
    if args.write_agent_host_install:
        write_agent_host_install()
        return 0
    if args.self_test:
        # What self_update runs on a candidate updater before installing it.
        try:
            Updater(load_config(), "timer")  # reads updater.env and state, writes nothing
        except ConfigError as exc:
            print(f"burrow-update: self-test: {exc}", file=sys.stderr)
            return 2
        print("burrow-update: self-test ok")
        return 0
    mode = args.mode or ("path" if os.environ.get("TRIGGER_UNIT") == PATH_UNIT else "timer")
    os.makedirs(os.path.dirname(P(LOCK)), exist_ok=True)
    with open(P(LOCK), "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)  # one run at a time, timer or path
        ensure_dirs()
        try:
            cfg = load_config()
        except ConfigError as exc:
            print(f"burrow-update: {exc}", file=sys.stderr)
            return 2
        updater = Updater(cfg, mode)
        if args.prune_only:
            try:
                removed = updater.prune_only()
            finally:
                updater.save()
            print(f"burrow-update: pruned {removed} image(s)")
            return 0
        try:
            updater.run()
        except Refused as exc:
            # docker() refused a database move (logged there) and ran nothing.
            updater.status["error"] = str(exc)
            return 1
        finally:
            updater.save()
        print(f"burrow-update: {updater.status['last_result']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
