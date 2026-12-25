#!/usr/bin/env python3
"""The release tags of a main build: what may move, when, and in what order.

Run by .github/workflows/ci.yml on main (task 01a2accc). A build first puts its
images under FIXED tags (core-<sha>, play-<sha>, tree-<tree id>). The MOVING
tags, which installs follow, move at the very end and only here:

  agent-host-needed TREE
      Four lines for $GITHUB_OUTPUT. ``needed=true|false``: false when there is
      an agent-host image of this tree whose system packages are recent enough,
      whatever the push changed. A new image restarts agents, so one that will
      do is never built again. "Missing" is a 404 and nothing else.
      ``image=<tag>``: the tag that image has, or gets. ``since=<UTC>``: how old
      the packages may be, see packages_since. ``no_cache=true|false``: whether
      the last image's layers are too old to build on.

      The tag is tree-<TREE>. An image of the same tree built again for its
      packages gets tree-<TREE>-<since> beside it: tree-<TREE> is what
      full_machine installs load, only to take our files out, and those are the
      same. So it stays, and so does the label that names it.

  agent-host-tag TAG DIGEST SINCE
      Give an agent-host image that was pushed without a tag the tag from
      above, unless its packages are older than SINCE. Another run may have
      been faster with the same tag: its image stays.
      This is the one tag set before core's tests are done (task 01a2ad40). It
      says "the image of this content exists", nothing about a commit; nobody
      pulls it unless a tagged core names it in its label; and the image's own
      tests ran before it was built. Waiting would make every red test run
      build the same image again.

  move SHA
      Move every tag of MOVES, in that order, `latest` last.
        * NEEDS_JSON (`toJSON(needs)`): any job that did not succeed is named,
          and nothing moves.
        * core-<SHA> and play-<SHA> must exist, be built from SHA, and name an
          agent-host image that exists.
        * The agent host's image is the one its job chose (that job's
          `agent_host_tag` output), and must be of the tree core names.
        * burrow-agent-host:<SHA>, under both names, is set first: like
          core-<SHA> it is a fixed tag that says "tested".
        * Only forward: a tag moves when the commit it carries is an ancestor
          of SHA. It stays when that commit is SHA (done) or newer than SHA
          (this run is the older one). A commit that is on another line, or
          that git cannot find, is an error. All of that is decided for all
          tags before the first one moves.
        * A move that fails is tried again. If it keeps failing, the tags
          before it have moved and the ones after it have not: running the job
          again finishes the rest.
      The registry has no "move only if unchanged", so the caller must run one
      `move` at a time (the job's `concurrency` group).

Environment: RELEASE_IMAGES (default ghcr.io/getburrowing), REGISTRY_USER and
REGISTRY_PASSWORD (optional, for reading private packages), and for tests
RELEASE_IMAGETOOLS (default `docker buildx imagetools`), RELEASE_GIT,
RELEASE_NOW, RELEASE_PACKAGES_FILE and
RELEASE_BACKOFF (seconds before the second try, doubled each time; default 2).
"""

import base64
import datetime
import json
import os
import re
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

AGENT_HOST = "burrow-agent-host"
# Hosts installed before the rename still pull this name (task 01a14dd8).
LEGACY_AGENT_HOST = "suite-agent-host"
# (tag that moves, what it moves to), in order. The agent host goes before the
# core that names it; core-edge and play-edge are what the updaters of installs
# follow; latest goes last.
MOVES = (
    (f"{AGENT_HOST}:latest", "agent-host"),
    (f"{LEGACY_AGENT_HOST}:latest", "agent-host"),
    ("core:core", "core"),
    ("core:core-edge", "core"),
    ("core:play", "play"),
    ("core:play-edge", "play"),
    ("core:latest", "play"),
)
FLAVOURS = ("core", "play")

REVISION_LABEL = "org.opencontainers.image.revision"
TREE_LABEL = "burrow.agent-host.tree"
HEX40 = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
TRIES = 5
AGENT_HOST_JOB = "build-and-push-agent-host"
AGENT_HOST_TAG = re.compile(r"tree-([0-9a-f]{40})(-[0-9]{8}T[0-9]{4})?")
PACKAGES_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "agent-host-packages.txt")
PACKAGES_PERIOD = datetime.timedelta(weeks=2)
FIRST_PERIOD = datetime.datetime(2026, 12, 21, tzinfo=datetime.timezone.utc)  # a Monday
MINUTE = "%Y-%m-%dT%H:%MZ"
INDEX_TYPES = (
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
)
ACCEPT = ", ".join(
    (
        *INDEX_TYPES,
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    )
)


class ReleaseError(Exception):
    """Says why the release tags stay where they are."""


def log(msg):
    # stderr: stdout belongs to $GITHUB_OUTPUT. Actions reads ::error:: from both.
    print(msg, file=sys.stderr, flush=True)


def images():
    return (os.environ.get("RELEASE_IMAGES") or "ghcr.io/getburrowing").rstrip("/")


def pauses():
    """The seconds to wait before each further try."""
    first = float(os.environ.get("RELEASE_BACKOFF") or "2")
    return [first * 2**n for n in range(TRIES - 1)]


def run(argv):
    proc = subprocess.run(argv, capture_output=True, text=True, check=False)
    return proc.returncode, proc.stdout, proc.stderr


# --- reading the registry -----------------------------------------------------


class Registry:
    """Reads manifests and configs. A 404 is an answer; every other failure is
    tried again, then raised."""

    def __init__(self):
        self.host, _, self.owner = images().partition("/")
        local = self.host.rsplit(":", 1)[0] in ("127.0.0.1", "localhost")
        self.base = f"{'http' if local else 'https'}://{self.host}"
        self.tokens = {}

    def _token(self, repo, challenge):
        fields = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
        if not challenge.lower().startswith("bearer ") or "realm" not in fields:
            raise ReleaseError(f"{self.host} asks for a login this script does not know")
        query = {"scope": f"repository:{repo}:pull", "service": fields.get("service", "")}
        req = urllib.request.Request(fields["realm"] + "?" + urllib.parse.urlencode(query))
        user, password = os.environ.get("REGISTRY_USER"), os.environ.get("REGISTRY_PASSWORD")
        if user and password:
            basic = base64.b64encode(f"{user}:{password}".encode()).decode()
            req.add_header("Authorization", f"Basic {basic}")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = json.loads(resp.read())
        except urllib.error.HTTPError as err:
            if err.code == 404:  # not "the image is missing"
                raise ReleaseError(f"{self.host} has no login service at its realm") from None
            raise
        return body.get("token") or body["access_token"]

    def _open(self, repo, path):
        for second in (False, True):
            req = urllib.request.Request(f"{self.base}/v2/{repo}/{path}")
            req.add_header("Accept", ACCEPT)
            if repo in self.tokens:
                # Unredirected: a blob is served from another host, without it.
                req.add_unredirected_header("Authorization", f"Bearer {self.tokens[repo]}")
            try:
                with urllib.request.urlopen(req, timeout=30) as resp:
                    return resp.headers, resp.read()
            except urllib.error.HTTPError as err:
                if err.code != 401 or second:
                    raise
                self.tokens[repo] = self._token(repo, err.headers.get("WWW-Authenticate", ""))

    def get(self, name, path):
        """(headers, body) or None for a 404."""
        repo = f"{self.owner}/{name}"
        waits = pauses()
        while True:
            try:
                return self._open(repo, path)
            except urllib.error.HTTPError as err:
                if err.code == 404:
                    return None
                problem, final = f"HTTP {err.code}", err.code < 500 and err.code != 429
            except (OSError, ValueError, KeyError) as err:
                problem, final = type(err).__name__, False
            if final or not waits:
                raise ReleaseError(f"cannot read {name} {path} from {self.host}: {problem}")
            log(f"reading {name} {path}: {problem}; trying again in {waits[0]:g}s")
            time.sleep(waits.pop(0))

    def digest(self, ref):
        """The digest a tag points at; None when the tag does not exist."""
        name, tag = ref.split(":", 1)
        found = self.get(name, f"manifests/{tag}")
        if found is None:
            return None
        digest = found[0].get("Docker-Content-Digest") or ""
        if not DIGEST.fullmatch(digest):
            raise ReleaseError(f"{ref}: the registry gave no digest")
        return digest

    def config(self, ref):
        """The image config of a tag or digest; None when it does not exist."""
        name, tag = ref.split(":", 1)
        found = self.get(name, f"manifests/{tag}")
        if found is None:
            return None
        manifest = json.loads(found[1])
        if "manifests" in manifest:
            # One child per architecture (all built from one commit), plus
            # attestations, whose platform is "unknown".
            children = [
                m["digest"]
                for m in manifest["manifests"]
                if (m.get("platform") or {}).get("os") == "linux"
            ]
            found = self.get(name, f"manifests/{children[0]}") if children else None
            if found is None:
                raise ReleaseError(f"{ref} has no linux image")
            manifest = json.loads(found[1])
        found = self.get(name, f"blobs/{manifest['config']['digest']}")
        if found is None:
            raise ReleaseError(f"{ref} has no image config")
        return json.loads(found[1])

    def labels(self, ref):
        """The labels of a tag's image; None when the tag does not exist."""
        config = self.config(ref)
        return None if config is None else (config.get("config") or {}).get("Labels") or {}

    def packages_built(self, ref):
        """When an image's system packages were installed; None: no such image.

        The step's own time, which a build that takes the layer from another
        image keeps: the image's `created` would say "now".
        """
        config = self.config(ref)
        if config is None:
            return None
        times = [
            step["created"]
            for step in config.get("history") or []
            if "apt-get install" in step.get("created_by", "") and step.get("created")
        ]
        if not times:
            raise ReleaseError(f"{ref} does not say when its packages were installed")
        # Whole seconds: Python 3.10 reads no nanoseconds.
        return datetime.datetime.fromisoformat(min(times)[:19] + "+00:00")


# --- writing tags -------------------------------------------------------------


def point(registry, tags, source, digest):
    """Point ``tags`` at ``source`` (``name@digest``), and read back that they do."""
    tools = shlex.split(os.environ.get("RELEASE_IMAGETOOLS") or "docker buildx imagetools")
    waits = pauses()
    for tag in tags:
        while True:
            rc, _, err = run([*tools, "create", "-t", f"{images()}/{tag}", f"{images()}/{source}"])
            if rc == 0 and registry.digest(tag) == digest:
                break
            problem = (err.strip().splitlines() or ["no message"])[-1] if rc else "tag not moved"
            if not waits:
                raise ReleaseError(f"{tag} could not be pointed at {source}: {problem}")
            log(f"{tag}: {problem}; trying again in {waits[0]:g}s")
            time.sleep(waits.pop(0))


# --- commits ------------------------------------------------------------------


def git(*args):
    return run([*shlex.split(os.environ.get("RELEASE_GIT") or "git"), *args])


def is_ancestor(old, new):
    rc, _, err = git("merge-base", "--is-ancestor", old, new)
    if rc not in (0, 1):
        raise ReleaseError(f"git cannot compare {old} and {new}: {err.strip()}")
    return rc == 0


def place(current, sha):
    """Where the commit a tag carries stands: ``same``, ``older`` or ``newer``."""
    if current == sha:
        return "same"
    for commit in (sha, current):
        if git("cat-file", "-e", f"{commit}^{{commit}}")[0] != 0:
            raise ReleaseError(f"commit {commit} is not in this checkout's history")
    if is_ancestor(current, sha):
        return "older"
    if is_ancestor(sha, current):
        return "newer"
    raise ReleaseError(f"commit {current} is on another line than {sha}")


# --- the commands ---------------------------------------------------------------


def hex40(value, what):
    if not HEX40.fullmatch(value or ""):
        raise ReleaseError(f"{what} is {value!r}, not 40 hex digits")
    return value


def minute(text, what):
    try:
        when = datetime.datetime.strptime(text, MINUTE)
    except ValueError:
        raise ReleaseError(f"{what} is {text!r}, not like 2026-12-21T00:00Z") from None
    return when.replace(tzinfo=datetime.timezone.utc)


def packages_since():
    """How old the agent host's packages may be: from the start of the present
    two weeks, or from the moment in agent-host-packages.txt if that is later."""
    fixed_now = os.environ.get("RELEASE_NOW")
    now = (
        minute(fixed_now, "RELEASE_NOW")
        if fixed_now
        else datetime.datetime.now(FIRST_PERIOD.tzinfo)
    )
    path = os.environ.get("RELEASE_PACKAGES_FILE") or PACKAGES_FILE
    with open(path, encoding="utf-8") as handle:
        lines = [ln.strip() for ln in handle if ln.strip() and not ln.startswith("#")]
    by_hand = minute(" ".join(lines), os.path.basename(path))
    if by_hand > now:
        raise ReleaseError(f"{os.path.basename(path)} names a moment to come: {lines[0]}")
    return max(by_hand, FIRST_PERIOD + (now - FIRST_PERIOD) // PACKAGES_PERIOD * PACKAGES_PERIOD)


def agent_host_needed(tree):
    registry, since = Registry(), packages_since()
    tag = f"tree-{hex40(tree, 'the tree')}"
    built = registry.packages_built(f"{AGENT_HOST}:{tag}")
    if built is not None and built < since:
        log(f"{AGENT_HOST}:{tag} exists, with packages from {built:{MINUTE}}")
        tag = f"{tag}-{since:%Y%m%dT%H%M}"
        built = registry.packages_built(f"{AGENT_HOST}:{tag}")
    needed = built is None
    no_cache = False
    if needed:
        last = registry.packages_built(f"{AGENT_HOST}:latest")
        no_cache = last is not None and last < since
        log(f"{AGENT_HOST}:{tag} is missing: building it, packages from {since:{MINUTE}} on")
    else:
        log(f"{AGENT_HOST}:{tag} exists: not built again")
    print(f"needed={'true' if needed else 'false'}")
    print(f"image={tag}")
    print(f"since={since:{MINUTE}}")
    print(f"no_cache={'true' if no_cache else 'false'}")


def agent_host_tag(tag, digest, since):
    ref = f"{AGENT_HOST}:{tag}"
    if not AGENT_HOST_TAG.fullmatch(tag):
        raise ReleaseError(f"{tag!r} is not a tag for an agent host's tree")
    if not DIGEST.fullmatch(digest):
        raise ReleaseError(f"{digest!r} is not a digest")
    registry = Registry()
    built = registry.packages_built(f"{AGENT_HOST}:{digest}")
    if built is None or built < minute(since, "SINCE"):
        raise ReleaseError(f"{AGENT_HOST}@{digest} has packages from {built}, wanted {since} on")
    if registry.digest(ref) not in (None, digest):
        log(f"::notice::{ref} was published by another run in the meantime; it stays")
        return
    point(registry, [ref], f"{AGENT_HOST}@{digest}", digest)
    log(f"published {ref}")


def check_needs():
    needs = json.loads(os.environ.get("NEEDS_JSON") or "{}")
    if not needs:
        raise ReleaseError("NEEDS_JSON names no job")
    bad = {job: (n or {}).get("result") for job, n in needs.items()}
    bad = {job: result for job, result in bad.items() if result != "success"}
    if not bad:
        return needs
    # A skipped job is a consequence; the job that failed is the reason.
    reasons = {j: r for j, r in bad.items() if r != "skipped"} or bad
    raise ReleaseError("not finished: " + ", ".join(f"{j} ({r})" for j, r in reasons.items()))


def plan(registry, sha, image):
    """[(tag, source, digest)] still to move, in order; raises before anything moves."""
    source = {}
    trees = set()
    for flavour in FLAVOURS:
        ref = f"core:{flavour}-{sha}"
        labels = registry.labels(ref)
        if labels is None:
            raise ReleaseError(f"{ref} does not exist")
        if labels.get(REVISION_LABEL) != sha:
            raise ReleaseError(f"{ref} was built from {labels.get(REVISION_LABEL)}")
        trees.add(hex40(labels.get(TREE_LABEL), f"{ref}'s agent-host tree"))
        source[flavour] = ("core", registry.digest(ref))
    for tree in sorted(trees):
        digest = registry.digest(f"{AGENT_HOST}:tree-{tree}")
        if digest is None:
            raise ReleaseError(
                f"{AGENT_HOST}:tree-{tree}, which this release names, does not exist"
            )
    if len(trees) != 1:
        raise ReleaseError(f"the flavours name different agent hosts: {sorted(trees)}")
    named = AGENT_HOST_TAG.fullmatch(image or "")
    if not named or named[1] != tree:
        raise ReleaseError(f"the agent-host job chose {image!r}, not an image of tree-{tree}")
    digest = registry.digest(f"{AGENT_HOST}:{image}")
    if digest is None:
        raise ReleaseError(f"{AGENT_HOST}:{image} does not exist")
    source["agent-host"] = (AGENT_HOST, digest)

    host = source["agent-host"]
    fixed = [
        (tag, *host)
        for tag in (f"{AGENT_HOST}:{sha}", f"{LEGACY_AGENT_HOST}:{sha}")
        if registry.digest(tag) != host[1]
    ]
    todo, overtaken = [], False
    for tag, kind in MOVES:
        if kind == "agent-host":
            continue
        labels = registry.labels(tag)
        if labels is not None:
            try:
                where = place(hex40(labels.get(REVISION_LABEL), "its commit"), sha)
            except ReleaseError as err:
                raise ReleaseError(f"{tag}: {err}") from None
            if where != "older":
                overtaken = overtaken or where == "newer"
                log(f"{tag}: already here" if where == "same" else f"{tag}: newer, stays")
                continue
        todo.append((tag, *source[kind]))
    if overtaken:
        log(f"::notice::a newer commit's release is already out; {sha} moves no tag back")
        return fixed + todo
    # The agent host's image carries no commit of its own: it goes with core.
    hosts = [
        (tag, *host)
        for tag, kind in MOVES
        if kind == "agent-host" and registry.digest(tag) != host[1]
    ]
    return fixed + hosts + todo


def move(sha):
    hex40(sha, "the commit")
    needs = check_needs()
    registry = Registry()
    image = ((needs.get(AGENT_HOST_JOB) or {}).get("outputs") or {}).get("agent_host_tag")
    todo = plan(registry, sha, image)
    for done, (tag, name, digest) in enumerate(todo):
        try:
            point(registry, [tag], f"{name}@{digest}", digest)
        except ReleaseError as err:
            moved = ", ".join(t for t, _, _ in todo[:done]) or "none"
            rest = ", ".join(t for t, _, _ in todo[done:])
            raise ReleaseError(
                f"{err}. Moved: {moved}. Not moved: {rest}. Run this job again to finish"
            ) from None
        log(f"{tag} -> {name}@{digest}")
    log(f"release tags are at {sha}" if todo else "no tag to move")


COMMANDS = {
    "agent-host-needed": (agent_host_needed, 1),
    "agent-host-tag": (agent_host_tag, 3),
    "move": (move, 1),
}


def main(argv):
    command, count = COMMANDS.get(argv[0] if argv else "", (None, 0))
    if command is None or len(argv) != count + 1:
        log(
            "usage: release_tags.py agent-host-needed TREE"
            " | agent-host-tag TAG DIGEST SINCE | move SHA"
        )
        return 2
    try:
        command(*argv[1:])
    except ReleaseError as err:
        what = "no release tag moved" if command is move and "Moved:" not in str(err) else "failed"
        log(f"::error title=Release tags::{what}: {err}.")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
