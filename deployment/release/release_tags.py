#!/usr/bin/env python3
"""The release tags of a main build: what may move, when, and in what order.

Run by .github/workflows/ci.yml on main (task 01a2accc). A build first puts its
images under FIXED tags (core-<sha>, play-<sha>, tree-<tree id>). The MOVING
tags, which installs follow, move at the very end and only here:

  agent-host-needed TREE
      ``needed=true|false`` for $GITHUB_OUTPUT: false when the agent-host image
      of this tree is in the registry and serves linux/arm64, whatever the push
      changed. Every push of that image restarts agents, so an existing one is
      never pushed again, with one exception (task 01a2c931): a tree tag
      published before the arm64 build, whose list has no linux/arm64 entry, is
      needed. "Missing" is a 404 and nothing else.

  agent-host-tag TREE DIGEST [DIGEST...]
      Give agent-host images that were pushed without a tag (one per
      architecture) their tree-<TREE> tag: one manifest list of them all.
      Another run may have been faster with the same tree: its image stays,
      unless it has no linux/arm64 entry and these images do; then it is
      replaced (which moves `latest` with the next release).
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
RELEASE_IMAGETOOLS (default `docker buildx imagetools`), RELEASE_GIT and
RELEASE_BACKOFF (seconds before the second try, doubled each time; default 2).
"""

import base64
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

    def labels(self, ref):
        """The labels of a tag's image; None when the tag does not exist."""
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
        return (json.loads(found[1]).get("config") or {}).get("Labels") or {}

    def platforms(self, name, reference):
        """The ``os/architecture`` set an image (tag or digest) serves; None when
        it does not exist. An index's attestation entries ("unknown/unknown")
        are left out: they serve no machine."""
        found = self.get(name, f"manifests/{reference}")
        if found is None:
            return None
        manifest = json.loads(found[1])
        if "manifests" in manifest:
            entries = [m.get("platform") or {} for m in manifest["manifests"]]
        else:  # a single image: its platform is in its config
            config = self.get(name, f"blobs/{manifest['config']['digest']}")
            if config is None:
                raise ReleaseError(f"{name}@{reference} has no image config")
            entries = [json.loads(config[1])]
        return {
            f"{e.get('os')}/{e.get('architecture')}"
            for e in entries
            if e.get("os") not in (None, "unknown")
        }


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


# The agent host must run natively on Apple Silicon Macs that have no Rosetta
# (task 01a2c931). A tree tag published before that serves linux/amd64 only.
ARM64 = "linux/arm64"


def agent_host_needed(tree):
    ref = f"{AGENT_HOST}:tree-{hex40(tree, 'the tree')}"
    served = Registry().platforms(AGENT_HOST, ref.split(":", 1)[1])
    if served is None:
        log(f"{ref} is missing: building it")
    elif ARM64 not in served:
        log(f"{ref} serves {sorted(served)}, no {ARM64}: building it for every architecture")
    else:
        log(f"{ref} exists: not pushed again")
    print(f"needed={'true' if served is None or ARM64 not in served else 'false'}")


def merge(registry, ref, digests):
    """Point ``ref`` at one manifest list of every image in ``digests`` (the
    per-architecture legs), and read back that it serves all they serve."""
    tools = shlex.split(os.environ.get("RELEASE_IMAGETOOLS") or "docker buildx imagetools")
    want = set()
    for digest in digests:
        want |= registry.platforms(AGENT_HOST, digest) or set()
    sources = [f"{images()}/{AGENT_HOST}@{d}" for d in digests]
    waits = pauses()
    while True:
        rc, _, err = run([*tools, "create", "-t", f"{images()}/{ref}", *sources])
        served = registry.platforms(AGENT_HOST, ref.split(":", 1)[1]) if rc == 0 else None
        if served is not None and want <= served:
            return
        problem = (err.strip().splitlines() or ["no message"])[-1] if rc else "tag not moved"
        if not waits:
            raise ReleaseError(f"{ref} could not be pointed at {' '.join(sources)}: {problem}")
        log(f"{ref}: {problem}; trying again in {waits[0]:g}s")
        time.sleep(waits.pop(0))


def agent_host_tag(tree, *digests):
    ref = f"{AGENT_HOST}:tree-{hex40(tree, 'the tree')}"
    if not digests:
        raise ReleaseError("no digest to tag")
    for digest in digests:
        if not DIGEST.fullmatch(digest):
            raise ReleaseError(f"{digest!r} is not a digest")
    registry = Registry()
    current = registry.digest(ref)
    if current is not None and current in digests:
        log(f"{ref} is already that image")
        return
    if current is not None:
        # Another run published this tree in the meantime: its image stays,
        # unless it is one published before arm64 and this run brings arm64.
        # Only that case: replacing the tree tag moves `latest` at the release,
        # which restarts every agent on a host that follows the registry.
        served = registry.platforms(AGENT_HOST, current) or set()
        incoming = set()
        for digest in digests:
            incoming |= registry.platforms(AGENT_HOST, digest) or set()
        if ARM64 in served or ARM64 not in incoming:
            log(f"::notice::{ref} was published by another run in the meantime; it stays")
            return
        log(f"::notice::{ref} serves {sorted(served)} only: replaced by {sorted(incoming)}")
    if len(digests) == 1:
        point(registry, [ref], f"{AGENT_HOST}@{digests[0]}", digests[0])
    else:
        merge(registry, ref, digests)
    log(f"published {ref}")


def check_needs():
    needs = json.loads(os.environ.get("NEEDS_JSON") or "{}")
    if not needs:
        raise ReleaseError("NEEDS_JSON names no job")
    bad = {job: (n or {}).get("result") for job, n in needs.items()}
    bad = {job: result for job, result in bad.items() if result != "success"}
    if not bad:
        return
    # A skipped job is a consequence; the job that failed is the reason.
    reasons = {j: r for j, r in bad.items() if r != "skipped"} or bad
    raise ReleaseError("not finished: " + ", ".join(f"{j} ({r})" for j, r in reasons.items()))


def plan(registry, sha):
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
        source["agent-host"] = (AGENT_HOST, digest)
    if len(trees) != 1:
        raise ReleaseError(f"the flavours name different agent hosts: {sorted(trees)}")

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
    check_needs()
    registry = Registry()
    todo = plan(registry, sha)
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
    "agent-host-tag": (agent_host_tag, None),
    "move": (move, 1),
}


def main(argv):
    command, count = COMMANDS.get(argv[0] if argv else "", (None, 0))
    # count None: one or more after the first (agent-host-tag TREE DIGEST...).
    if command is None or (len(argv) < 3 if count is None else len(argv) != count + 1):
        log(
            "usage: release_tags.py agent-host-needed TREE"
            " | agent-host-tag TREE DIGEST [DIGEST...] | move SHA"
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
