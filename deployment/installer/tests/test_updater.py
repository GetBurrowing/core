"""The host updater, bin/burrow-update (core task 01a1b7b6 stage 1).

Run: PYTHONPATH=deployment/installer python3 -m unittest discover -s deployment/installer/tests -v

Every updater run here is the real script in a subprocess, with every path
under a BURROW_UPDATE_ROOT temp tree, docker and systemctl replaced by a fake
(``FAKE_DOCKER`` below) that logs its argv plus a snapshot of
state/previous_digest and the override at each call, and the registry
replaced by a stdlib http.server that answers HEAD with Docker-Content-Digest
behind an anonymous bearer token.
"""

import ast
import base64
import contextlib
import copy
import errno
import gzip
import hashlib
import io
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALLER = os.path.dirname(HERE)
REPO_ROOT = os.path.dirname(os.path.dirname(INSTALLER))
sys.path.insert(0, INSTALLER)
sys.path.insert(0, HERE)

from burrow_install import templates
from burrow_install.manifest import load
from burrow_install.render import build
from burrow_install.validate import validate

UPDATER = templates.UPDATER_SOURCE
upd = templates.updater_module()

EXAMPLE = os.path.join(REPO_ROOT, "deployment", "examples", "single-host.install.toml")
DROPLET = os.path.join(HERE, "render_fixtures", "do-droplet.toml")
DROPLET_AUTH = os.path.join(HERE, "render_fixtures", "do-droplet-registry-auth.json")
PLAY = os.path.join(HERE, "render_fixtures", "single-host-play.toml")

REPO = "registry.example.test/acme/core"
LEGACY = "docker.io/acme/legacy-core"


def digest(ch):
    return "sha256:" + ch * 64


D_OLD, D_NEW, D_OTHER, D_THIRD = digest("a"), digest("b"), digest("c"), digest("d")
OLD, NEW, OTHER, THIRD = (f"{REPO}@{d}" for d in (D_OLD, D_NEW, D_OTHER, D_THIRD))
STALE = f"{REPO}@{digest('5')}"

FAKE_DOCKER = r"""
import json, os, re, sys
world_path, log_path = os.environ["FAKE_WORLD"], os.environ["FAKE_LOG"]
root = os.environ.get("BURROW_UPDATE_ROOT", "")
with open(world_path) as h:
    world = json.load(h)
def snap(rel):
    try:
        with open(root + rel) as h:
            return h.read()
    except FileNotFoundError:
        return None
argv = sys.argv[1:]
with open(log_path, "a") as h:
    h.write(json.dumps({
        "tool": os.path.basename(sys.argv[0]),
        "argv": argv,
        "cwd": os.getcwd(),
        "previous_digest": snap("/var/lib/burrow-updater/state/previous_digest"),
        "override": snap("/opt/burrow/compose.override.yaml"),
    }) + "\n")
if os.path.basename(sys.argv[0]) == "systemctl":
    if argv[:1] == ["is-active"]:
        # "host_active": a string, or a list consumed one answer per call.
        answers = world.get("host_active", "active")
        if isinstance(answers, list):
            answer = answers.pop(0) if len(answers) > 1 else answers[0]
            with open(world_path, "w") as h:
                json.dump(world, h)
        else:
            answer = answers
        sys.stdout.write(answer + "\n")
        sys.exit(0 if answer == "active" else 3)
    if argv[:1] == ["list-units"]:
        # "agent_units": the active burrow-agent@ units; "list_fails": rc 1.
        if world.get("list_fails"):
            sys.stderr.write("Failed to connect to bus\n")
            sys.exit(1)
        for unit in world.get("agent_units", []):
            sys.stdout.write(f"{unit} loaded active running Burrow agent\n")
        sys.exit(0)
    if argv[:1] == ["restart"] and argv[1] in world.get("restart_fails", []):
        sys.exit(1)
    if argv[0] in world.get("systemctl_fails", []):
        # A verb that fails: "show", "start", "reset-failed".
        sys.stderr.write("Failed to connect to bus\n")
        sys.exit(1)
    if argv[:1] == ["show"]:
        # "units": {unit: {"ActiveState": .., "UnitFileState": ..}}, as -p prints them.
        props = world.get("units", {}).get(argv[-1], {})
        for key in argv[2:-1:2]:
            sys.stdout.write(f"{key}={props.get(key, '')}\n")
        sys.exit(0)
    sys.exit(0)
images = world["images"]
def find(ref):
    for iid, img in images.items():
        if ref == iid or ref in img["refs"]:
            return iid, img
    return None, None
def save():
    with open(world_path, "w") as h:
        json.dump(world, h)
def out(text, rc=0):
    sys.stdout.write(text)
    sys.exit(rc)
running = world.get("running")
cur = images.get(running) if running else None
if argv[:3] == ["inspect", "--format", "{{.Image}}"]:
    if world.get("inspect_fails"):
        out("", 1)
    out(running + "\n") if running else out("", 1)
if argv[:2] == ["image", "inspect"] and argv[3] == "{{json .RepoDigests}}":
    _, img = find(argv[4])
    # "digests" overrides what RepoDigests shows (an image can be listed by a
    # ref yet carry no RepoDigest for the configured repo).
    out(json.dumps(img.get("digests", img["refs"])) + "\n") if img else out("", 1)
if argv[:2] == ["image", "inspect"] and argv[3] == "{{.Id}}":
    iid, _ = find(argv[4])
    out(iid + "\n") if iid else out("", 1)
if argv[:2] == ["image", "inspect"] and argv[3].startswith("{{index .Config.Labels"):
    _, img = find(argv[4])
    if not img:
        out("", 1)
    out((img.get("revision") or "<no value>") + "\n")
if argv[:2] == ["inspect", "--format"] and "Health" in argv[2]:
    out(((cur or {}).get("health", "healthy")) + "\n")
if argv[:2] == ["exec", "core-platform"]:
    if not cur or not cur.get("health_ok", True):
        out("", 1)
    out(json.dumps({"status": "ok", "commit": cur.get("health_commit", cur.get("revision"))}))
if argv[0] == "exec" and "caddy" in argv[1:3]:
    # The proxy. "caddy": "down" (no container), "stopped" (there, not running),
    # "stale" (reads another file);
    # "validate_fails", "reload_fails": rc 1. It logs what it was given to load.
    mode = world.get("caddy")
    host = root + "/opt/burrow/Caddyfile"
    if mode in ("down", "stopped"):
        out("Error response from daemon: container is not running\n", 1)
    if argv[1:] == ["caddy", "cat", "/etc/caddy/Caddyfile"]:
        with open(host, newline="") as h:
            out("another file\n" if mode == "stale" else h.read())
    if argv[1:] == ["-i", "caddy", "caddy", "validate", "--config", "-", "--adapter", "caddyfile"]:
        with open(log_path + ".validated", "w", newline="") as h:
            h.write(sys.stdin.buffer.read().decode())
        out("", 1 if world.get("validate_fails") else 0)
    if argv[1:] == ["caddy", "caddy", "reload", "--config", "/etc/caddy/Caddyfile",
                    "--adapter", "caddyfile"]:
        with open(host, newline="") as h, open(log_path + ".loaded", "w", newline="") as o:
            o.write(h.read())
        if world.get("caddy_kills_updater"):
            os.kill(os.getppid(), 9)
        out("", 1 if world.get("reload_fails") else 0)
    if argv[1:] == ["caddy", "sh", "-c", "nc -z 127.0.0.1 2019 || nc -z 127.0.0.1 80"]:
        dead = world.get("caddy_dead")  # "capped": only with the new log driver
        if dead == "capped":
            dead = world.get("caddy_log", {}).get("Type") == "local"
        out("", 1 if dead else 0)
if argv[0] == "inspect" and argv[-1] == "caddy":
    if world.get("caddy") == "down":
        out("", 1)
    out(json.dumps([world.get("caddy_created", "2001-01-01T00:00:00.123456789Z"),
                    world.get("caddy_log", {"Type": "json-file", "Config": {}})]) + "\n")
if argv[:2] == ["compose", "up"] and argv[-1] == "caddy":
    with open(os.path.join(os.getcwd(), "compose.override.yaml")) as h:
        capped = '  caddy:\n    logging:\n      driver: "local"\n' in h.read()
    if world.get("caddy_up_fails") == "always" or (capped and world.get("caddy_up_fails")):
        out("", 1)
    world["caddy_created"] = "2099-01-01T00:00:00Z"
    world["caddy_log"] = {"Type": "local" if capped else "json-file", "Config": {}}
    save()
    if world.get("up_kills_updater"):
        os.kill(os.getppid(), 9)
    out("")
if argv[:3] == ["exec", "core-postgres", "psql"]:
    answers = world.setdefault("psql", [])
    answer = answers.pop(0) if len(answers) > 1 else (answers[0] if answers else [0, "0"])
    save()
    out(answer[1] + "\n", answer[0])
if argv[:3] == ["exec", "core-postgres", "pg_dump"]:
    if world.get("pg_dump_fails"):
        out("", 1)
    out("PGDMP-fake")
if argv[:3] == ["info", "--format", "{{.DockerRootDir}}"]:
    out(world.get("docker_root", "/var/lib/docker") + "\n")
if argv[0] == "pull":
    iid, _ = find(argv[1])
    remote = world.setdefault("remote", {})
    for rid in [k for k, v in remote.items() if not iid and argv[1] in v["refs"]]:
        images[rid] = remote.pop(rid)  # on disk from now on
        iid = rid
        save()
    if not iid:
        sys.stderr.write(world.get("pull_error", "Error response from daemon: manifest unknown") + "\n")
    out("", 0 if iid else 1)
if argv[0] == "create":
    # docker create --pull <policy> <ref>: the agent host's copy routine.
    assert argv[1] == "--pull" and len(argv) == 4, argv
    iid, _ = find(argv[3])
    if not iid and argv[2] == "missing":
        for rid in [k for k, v in world.setdefault("remote", {}).items() if argv[3] in v["refs"]]:
            images[rid] = world["remote"].pop(rid)
            iid = rid
    if not iid:
        sys.stderr.write("Error: No such image: " + argv[3] + "\n")
        out("", 1)
    world.setdefault("containers", {})["ctr-" + iid] = iid
    save()
    out("ctr-" + iid + "\n")
if argv[0] == "cp":
    ctr, _, src = argv[1].partition(":")
    img = images.get(world.get("containers", {}).get(ctr))
    if not img or src != "/opt/burrow/agent-host" or img.get("cp_fails"):
        out("", 1)
    dest = argv[2]
    os.makedirs(os.path.join(dest, "src"))
    os.makedirs(os.path.join(dest, "packaging"))
    files = {
        "BUILD_TREE": img["build_tree"] + "\n",
        "src/main.ts": "// agent host " + img["build_tree"] + "\n",
        "versions.env": img.get("versions", "NODE_VERSION=" + img["build_tree"][:6] + "\n"),
        "packaging/burrow-agent-host.service": img.get("unit", world.get("unit", "")),
        "packaging/install-tools.sh": (
            # One line per run: the dir it ran from and its versions.env argument.
            'printf "%s %s\n" "$(dirname "$0")" "$1" >> "$FAKE_LOG.tools"\n'
            "exit " + str(img.get("tools_rc", 0)) + "\n"
        ),
    }
    for rel, text in files.items():
        with open(os.path.join(dest, rel), "w") as h:
            h.write(text)
    out("")
if argv[:2] == ["rm", "-f"]:
    world.get("containers", {}).pop(argv[2], None)
    save()
    out(argv[2] + "\n")
if argv[0] == "run" and "--entrypoint" in argv:
    _, img = find(argv[argv.index("--entrypoint") + 2])
    if not img or img.get("irreversible") is None:
        out("", 1)
    out("".join(line + "\n" for line in img["irreversible"]))
if argv[:4] == ["compose", "up", "-d", "--no-deps"]:
    with open(os.path.join(os.getcwd(), "compose.override.yaml")) as h:
        m = re.search(r'^    image: "([^"]+)"$', h.read(), re.MULTILINE)
    if m:
        iid, _ = find(m.group(1))
        if not iid:
            out("", 1)
        # A test can kill the updater (the parent) mid-switch, as a host crash
        # or an OOM kill would: before the new image starts, or just after.
        kill_at = world.pop("kill_updater_at", None)
        if kill_at == "before_switch":
            save()
            os.kill(os.getppid(), 9)
            sys.exit(1)
        world["running"] = iid
        save()
        if kill_at == "after_switch":
            os.kill(os.getppid(), 9)
    out("")
def familiar(name):
    # docker shows a Docker Hub repository by its familiar name.
    for prefix in ("docker.io/library/", "docker.io/"):
        if name.startswith(prefix):
            return name[len(prefix):]
    return name
if argv[:2] == ["image", "ls"]:
    assert argv[2:-1] == ["--no-trunc", "--digests", "--format",
                          "{{.ID}} {{.Repository}}@{{.Digest}}"], argv
    repo = argv[-1]
    rows = []
    for iid, img in images.items():
        rows += [f"{iid} {familiar(r)}" for r in img["refs"] if r.startswith(repo + "@")]
        if img.get("none_repo") == repo:
            rows.append(f"{iid} {familiar(repo)}@<none>")
    out("".join(r + "\n" for r in rows))
if argv[:2] == ["image", "rm"]:
    iid, img = find(argv[2])
    if not iid or iid == running or argv[2] not in img["refs"]:
        out("", 1)  # docker refuses an image a container uses
    img["refs"].remove(argv[2])
    gone = world.setdefault("remote", {}).setdefault(iid, dict(img, refs=[]))
    gone["refs"].append(argv[2])  # still in the registry; a pull brings it back
    if not img["refs"]:
        del images[iid]
    save()
    out("")
out("unhandled\n", 99)
"""


OCI_INDEX = "application/vnd.oci.image.index.v1+json"
OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json"
OCI_CONFIG = "application/vnd.oci.image.config.v1+json"


def sha(body):
    return "sha256:" + hashlib.sha256(body).hexdigest()


class FakeRegistry:
    """An OCI registry behind an anonymous bearer token.

    HEAD /v2/<path>/manifests/<tag> answers Docker-Content-Digest; GET
    manifests (by tag or digest) serves stored bytes; GET blobs answers 307 to
    a blob store path (/storage/<digest>) that records whether an
    Authorization header arrived. ``tamper`` maps a digest to bytes served in
    its place (bytes that do not hash to the requested digest).
    """

    def __init__(self):
        self.tags = {}
        self.manifests = {}  # digest -> (media type, bytes)
        self.blobs = {}  # digest -> bytes
        self.tamper = {}  # digest -> bytes served instead
        self.requests = []
        self.blob_auth = []  # Authorization on /v2/.../blobs/<d> (before the redirect)
        self.storage_auth = []  # Authorization on /storage/<d> (after it)
        registry = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def send_body(self, body, content_type=None):
                self.send_response(200)
                if content_type:
                    self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if self.command == "GET":
                    self.wfile.write(body)

            def authorized(self):
                if self.headers.get("Authorization") == "Bearer anon-token":
                    return True
                self.send_response(401)
                realm = f"http://127.0.0.1:{registry.port}/token"
                self.send_header(
                    "WWW-Authenticate",
                    f'Bearer realm="{realm}",service="fake",scope="repository:acme/core:pull"',
                )
                self.end_headers()
                return False

            def not_found(self):
                self.send_response(404)
                self.end_headers()

            def do_GET(self):
                registry.requests.append(("GET", self.path))
                if self.path.startswith("/token"):
                    self.send_body(json.dumps({"token": "anon-token"}).encode())
                    return
                m = re.match(r"^/storage/(sha256:[0-9a-f]{64})$", self.path)
                if m:
                    registry.storage_auth.append(self.headers.get("Authorization"))
                    dg = m.group(1)
                    if dg not in registry.blobs:
                        return self.not_found()
                    return self.send_body(registry.tamper.get(dg, registry.blobs[dg]))
                m = re.match(r"^/v2/(.+)/blobs/(sha256:[0-9a-f]{64})$", self.path)
                if m:
                    registry.blob_auth.append(self.headers.get("Authorization"))
                    if not self.authorized():
                        return
                    self.send_response(307)
                    location = f"http://127.0.0.1:{registry.port}/storage/{m.group(2)}"
                    self.send_header("Location", location)
                    self.end_headers()
                    return
                m = re.match(r"^/v2/(.+)/manifests/([^/]+)$", self.path)
                if m:
                    if not self.authorized():
                        return
                    ref = m.group(2)
                    dg = ref if ref.startswith("sha256:") else registry.tags.get(ref)
                    if dg not in registry.manifests:
                        return self.not_found()
                    media, body = registry.manifests[dg]
                    return self.send_body(registry.tamper.get(dg, body), media)
                self.send_response(405)
                self.end_headers()

            def do_HEAD(self):
                registry.requests.append(("HEAD", self.path))
                if not self.authorized():
                    return
                m = re.match(r"^/v2/(.+)/manifests/([^/]+)$", self.path)
                found = m and registry.tags.get(m.group(2))
                if not found:
                    self.not_found()
                    return
                self.send_response(200)
                self.send_header("Docker-Content-Digest", found)
                self.end_headers()

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def heads(self):
        return [p for m, p in self.requests if m == "HEAD"]

    def gets(self, kind):
        """GET paths of ``kind`` ("manifests" or "blobs") under /v2."""
        return [p for m, p in self.requests if m == "GET" and f"/{kind}/" in p]

    def config_blob(self, labels):
        body = json.dumps(
            {"architecture": "amd64", "os": "linux", "config": {"Labels": labels}}
        ).encode()
        self.blobs[sha(body)] = body
        return sha(body)

    def arch_manifest(self, config_digest, arch, layers=(1000, 2000)):
        body = json.dumps({
            "schemaVersion": 2,
            "mediaType": OCI_MANIFEST,
            "config": {"mediaType": OCI_CONFIG, "digest": config_digest, "size": 1},
            "layers": [
                {"mediaType": "application/vnd.oci.image.layer.v1.tar+gzip",
                 "digest": digest(str(i)), "size": size}
                for i, size in enumerate(layers)
            ],
            "annotations": {"arch": arch},
        }).encode()  # fmt: skip
        self.manifests[sha(body)] = (OCI_MANIFEST, body)
        return sha(body)

    def publish(self, tag, labels):
        """A multi-arch release whose image config carries ``labels``.

        Returns {"index", "config", <arch>: manifest digest}; the tag points
        at the index, whose first entry is an attestation (unknown/unknown).
        """
        config = self.config_blob(labels)
        out = {"config": config}
        entries = [{
            "mediaType": OCI_MANIFEST,
            "digest": self.arch_manifest(self.config_blob({}), "attestation"),
            "size": 1,
            "platform": {"os": "unknown", "architecture": "unknown"},
        }]  # fmt: skip
        for arch in ("amd64", "arm64"):
            out[arch] = self.arch_manifest(config, arch)
            entries.append({
                "mediaType": OCI_MANIFEST, "digest": out[arch], "size": 1,
                "platform": {"os": "linux", "architecture": arch},
            })  # fmt: skip
        index = json.dumps(
            {"schemaVersion": 2, "mediaType": OCI_INDEX, "manifests": entries}
        ).encode()
        self.manifests[sha(index)] = (OCI_INDEX, index)
        out["index"] = sha(index)
        self.tags[tag] = out["index"]
        return out


def env_text(channel="stable", flavour="core", repo=REPO, rollback="", health=0, stale=12):
    return (
        f"CHANNEL={channel}\nCORE_REPO={repo}\nROLLBACK_REPOS={rollback}\nFLAVOUR={flavour}\n"
        f"HEALTH_TIMEOUT_S={health}\nMEETING_STALE_HOURS={stale}\nAUTO_UPDATE_DEFAULT=true\n"
    )


def image(ref, revision, irreversible=(), health="healthy", health_ok=True):
    return {
        "refs": [ref] if ref else [],
        "revision": revision,
        "irreversible": None if irreversible is None else list(irreversible),
        "health": health,
        "health_ok": health_ok,
    }


class UpdaterCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="burrow-update-")
        self.root = os.path.join(self.tmp, "root")
        bindir = os.path.join(self.tmp, "bin")
        os.makedirs(bindir)
        for name in ("docker", "systemctl"):
            path = os.path.join(bindir, name)
            with open(path, "w") as h:
                h.write(f"#!{sys.executable} -I\n{FAKE_DOCKER}")
            os.chmod(path, 0o755)
        self.docker = os.path.join(bindir, "docker")
        self.systemctl = os.path.join(bindir, "systemctl")
        self.world_path = os.path.join(self.tmp, "world.json")
        self.log_path = os.path.join(self.tmp, "calls.jsonl")
        self.registry = FakeRegistry()
        self.registry.tags = {"core-stable": D_NEW, "core-edge": D_OTHER}
        self.world = {
            "running": "id-old",
            "images": {
                "id-old": image(OLD, "c0ffee1"),
                "id-new": image(NEW, "beef002"),
                "id-other": image(OTHER, "0ther03"),
            },
            "psql": [[0, "0"]],
        }
        self.write_env(env_text())
        os.makedirs(self.p("/opt/burrow"))
        self.write(self.p(upd.OVERRIDE), upd.override_text())
        self.save_world()

    def tearDown(self):
        self.registry.close()
        try:
            for call in self.calls():
                joined = " ".join(call["argv"])
                self.assertNotIn("migrate", joined)
                self.assertNotRegex(joined, r"\beval\b")
                self.assertNotIn("prune", joined)
        finally:
            shutil.rmtree(self.tmp, ignore_errors=True)

    # -- helpers ----------------------------------------------------------------

    def p(self, path):
        return self.root + path

    def write(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as h:
            h.write(text)

    def read(self, path):
        try:
            with open(path) as h:
                return h.read()
        except FileNotFoundError:
            return None

    def write_env(self, text):
        self.write(self.p(upd.ENV_FILE), text)

    def save_world(self):
        with open(self.world_path, "w") as h:
            json.dump(self.world, h)

    def load_world(self):
        with open(self.world_path) as h:
            return json.load(h)

    def run_updater(
        self,
        mode="timer",
        now=1_000_000,
        extra_env=None,
        timeout=60,
        killed=False,
        rc=0,
        script=UPDATER,
        args=None,
    ):
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "BURROW_UPDATE_ROOT": self.root,
            "BURROW_UPDATE_DOCKER": self.docker,
            "BURROW_UPDATE_SYSTEMCTL": self.systemctl,
            "BURROW_UPDATE_REGISTRY_URL": f"http://127.0.0.1:{self.registry.port}",
            "BURROW_UPDATE_NOW": str(now),
            "TZ": "UTC",  # the agent restart window is a local hour
            "FAKE_WORLD": self.world_path,
            "FAKE_LOG": self.log_path,
        }
        env.update(extra_env or {})
        argv = [sys.executable, "-I", script] + (["--mode", mode] if mode else []) + (args or [])
        proc = subprocess.run(
            argv, env=env, capture_output=True, text=True, timeout=timeout, check=False
        )
        self.assertEqual(proc.returncode, -9 if killed else rc, proc.stderr)
        self.stderr = proc.stderr
        return self.status()

    def status(self):
        return json.loads(self.read(self.p(upd.STATUS)))

    def calls(self, prefix=None):
        text = self.read(self.log_path) or ""
        out = [json.loads(line) for line in text.splitlines()]
        if prefix is not None:
            out = [c for c in out if c["argv"][: len(prefix)] == prefix]
        return out

    def compose_ups(self):
        return self.calls(["compose", "up"])

    def state(self, name):
        text = self.read(self.p(f"{upd.STATE}/{name}"))
        return text.strip() if text is not None else None

    def bad(self):
        return json.loads(self.state("bad_digests") or "[]")

    def override_image(self):
        m = re.search(r'^    image: "([^"]+)"$', self.read(self.p(upd.OVERRIDE)), re.MULTILINE)
        return m.group(1) if m else None

    def drop(self, name, payload, raw=False):
        """Core's side: write into staging, rename into the inbox."""
        staging = self.p(upd.STAGING)
        os.makedirs(staging, exist_ok=True)
        os.makedirs(self.p(upd.INBOX), exist_ok=True)
        tmp = os.path.join(staging, name)
        with open(tmp, "w") as h:
            h.write(payload if raw else json.dumps(payload))
        os.rename(tmp, os.path.join(self.p(upd.INBOX), name))

    def request(self, action, request_id="r1", **extra):
        self.drop("request.json", {"action": action, "request_id": request_id, **extra})

    def pinned_first_run(self):
        """A first run pins the running digest; nothing switches."""
        self.registry.tags = {}
        self.run_updater()
        self.registry.tags = {"core-stable": D_NEW, "core-edge": D_OTHER}
        self.assertEqual(self.override_image(), OLD)


# ---------------------------------------------------------------------------
# The render.
# ---------------------------------------------------------------------------


def valid(raw):
    errors, normalized = validate(raw)
    if errors:
        raise AssertionError([e.line() for e in errors])
    return normalized


def write_files(user_data):
    from test_agents_render import write_files as parse

    return {path: body for path, (_perms, body) in parse(user_data).items()}


def droplet():
    return build(valid(load(DROPLET)), registry_auth=DROPLET_AUTH)


class RenderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rendered = droplet()
        cls.user_data = cls.rendered.files["user-data"][0]
        cls.on_host = write_files(cls.user_data)

    def test_the_script_is_rendered_byte_for_byte_and_executable(self):
        with open(UPDATER, encoding="utf-8") as h:
            source = h.read()
        self.assertEqual(self.on_host["/opt/burrow/bin/burrow-update"], source)
        entry = self.user_data.split('  - path: "/opt/burrow/bin/burrow-update"\n', 1)[1]
        self.assertTrue(entry.startswith('    owner: "root:root"\n    permissions: "0755"\n'))
        self.assertTrue(source.startswith("#!/usr/bin/env python3\n"))

    def test_the_install_directory_carries_no_updater_file(self):
        # A re-render's output never holds the override or the updater state.
        for rel in self.rendered.files:
            self.assertNotIn("override", rel)
            self.assertNotIn("burrow-update", rel)

    def test_units(self):
        service = self.on_host["/etc/systemd/system/burrow-updater.service"]
        for line in (
            "Type=oneshot",
            "User=root",
            "StartLimitIntervalSec=0",
            "ExecStart=/opt/burrow/bin/burrow-update",
        ):
            self.assertIn(line + "\n", service)
        self.assertIn("/run/burrow-updater.lock", service)
        timer = self.on_host["/etc/systemd/system/burrow-updater.timer"]
        for line in (
            "OnBootSec=5min",
            "OnCalendar=hourly",
            "RandomizedDelaySec=30min",
            "Persistent=true",
            "Unit=burrow-updater.service",
        ):
            self.assertIn(line + "\n", timer)
        path = self.on_host["/etc/systemd/system/burrow-updater.path"]
        for line in (
            "DirectoryNotEmpty=/var/lib/burrow-updater/core/inbox",
            "TriggerLimitIntervalSec=10s",
            "TriggerLimitBurst=20",
            "Unit=burrow-updater.service",
        ):
            self.assertIn(line + "\n", path)

    def test_dirs_are_made_and_chowned_before_the_stack_starts(self):
        runcmd = self.user_data.split("\nruncmd:\n", 1)[1].split("\n")
        runcmd = [json.loads(line[4:]) for line in runcmd if line.startswith("  - [")]
        start = runcmd.index(["systemctl", "start", "--no-block", "burrow-stack.service"])
        core = [
            "install", "-d", "-o", "1000", "-g", "1000", "-m", "0700",
            upd.CORE_DIR, upd.STAGING, upd.INBOX,
        ]  # fmt: skip
        state = ["install", "-d", "-o", "root", "-g", "root", "-m", "0700", upd.STATE, upd.CONSUMED]
        enable = ["systemctl", "enable", "--now", "burrow-updater.timer", "burrow-updater.path"]
        for cmd in (core, state, enable):
            self.assertIn(cmd, runcmd)
            self.assertLess(runcmd.index(cmd), start)
        self.assertLess(runcmd.index(core), runcmd.index(enable))

    def test_fresh_override_has_the_two_mounts_and_no_image(self):
        override = self.on_host["/opt/burrow/compose.override.yaml"]
        self.assertEqual(override, upd.override_text())
        self.assertNotIn("image:", override)
        self.assertEqual(
            re.findall(r'^      - "(.+)"$', override, re.MULTILINE),
            [
                "/var/lib/burrow-updater/core:/run/burrow/updater/core:rw",
                "/var/lib/burrow-updater/outbox:/run/burrow/updater/status:ro",
            ],
        )
        self.assertEqual(re.findall(r"^  (\S+):$", override, re.MULTILINE), ["core-platform"])

    def test_boundary_core_gets_no_host_power(self):
        override = upd.override_text(OLD)
        compose = self.rendered.files["compose.yaml"][0]
        core = compose.split("\n  core-platform:\n", 1)[1].split("\n  core-postgres:", 1)[0]
        for text in (override, core):
            for forbidden in (
                "docker.sock", "podman.sock", "privileged", "cap_add", "pid:", "user:",
                "/var/lib/burrow-updater/state", "/etc/burrow-updater",
            ):  # fmt: skip
                self.assertNotIn(forbidden, text)
        self.assertIn(":/run/burrow/updater/status:ro", override)

    def test_initial_status_never_run(self):
        status = json.loads(self.on_host["/var/lib/burrow-updater/outbox/status.json"])
        self.assertEqual(status["last_result"], "never_run")
        self.assertEqual(status["channel"], "stable")
        self.assertIn("/var/lib/burrow-updater/outbox/status.json", self.user_data)

    def test_updater_env_channel_flavour_repo(self):
        env = upd.parse_env(self.on_host["/etc/burrow-updater/updater.env"])
        self.assertEqual(env["CHANNEL"], "stable")
        self.assertEqual(env["CORE_REPO"], "ghcr.io/example/core")
        self.assertEqual(env["ROLLBACK_REPOS"], "")
        self.assertEqual(env["FLAVOUR"], "core")
        self.assertEqual(env["HEALTH_TIMEOUT_S"], "600")
        self.assertEqual(env["MEETING_STALE_HOURS"], "12")
        self.assertEqual(env["AUTO_UPDATE_DEFAULT"], "true")

    def env_of(self, raw, auth=DROPLET_AUTH):
        rendered = build(valid(raw), registry_auth=auth)
        return write_files(rendered.files["user-data"][0])["/etc/burrow-updater/updater.env"]

    def test_edge_play_pin_preloaded_and_legacy(self):
        raw = load(DROPLET)
        raw["day2"]["upgrade_channel"] = "edge"
        self.assertIn("\nCHANNEL=edge\n", self.env_of(raw))
        play = self.env_of(load(PLAY), auth=None)
        self.assertIn("\nFLAVOUR=play\n", play)
        raw = load(DROPLET)
        raw["images"]["refs"] = {"core-platform": "ghcr.io/example/core:core-x"}
        pinned = self.env_of(raw)
        self.assertIn("\nCHANNEL=pinned\n", pinned)
        self.assertIn("# CHANNEL is pinned: images.refs.core-platform", pinned)
        preloaded = self.env_of(load(EXAMPLE), auth=None)  # images.source = "preloaded"
        self.assertIn("\nCHANNEL=pinned\n", preloaded)
        raw = load(DROPLET)
        raw["images"].pop("registry")
        raw["images"]["image_namespace"] = "acme"
        legacy = upd.parse_env(self.env_of(raw))
        self.assertEqual(legacy["CORE_REPO"], templates.PUBLISHED_CORE_REPO)
        self.assertTrue(legacy["ROLLBACK_REPOS"].startswith("docker.io/acme/"))

    def test_the_rendered_env_loads(self):
        with tempfile.TemporaryDirectory() as root:
            path = root + upd.ENV_FILE
            os.makedirs(os.path.dirname(path))
            with open(path, "w") as h:
                h.write(self.on_host["/etc/burrow-updater/updater.env"])
            old = os.environ.get("BURROW_UPDATE_ROOT")
            os.environ["BURROW_UPDATE_ROOT"] = root
            try:
                cfg = upd.load_config()
            finally:
                if old is None:
                    os.environ.pop("BURROW_UPDATE_ROOT")
                else:
                    os.environ["BURROW_UPDATE_ROOT"] = old
        self.assertEqual(cfg["repo"], "ghcr.io/example/core")
        self.assertTrue(cfg["ref_re"].match("ghcr.io/example/core@" + D_OLD))
        self.assertFalse(cfg["ref_re"].match("ghcr.io/evil/core@" + D_OLD))

    def test_hosted_s3_droplet_fits_digitalocean_user_data_cap(self):
        raw = copy.deepcopy(load(DROPLET))
        raw["install"]["hosted"] = True
        raw["backup"] = {
            "target": "s3-compatible",
            "bucket": "example-bucket",
            "endpoint": "https://s3.example.test",
            "region": "r1",
            "access_key_ref": "BACKUP_ACCESS_KEY",
            "secret_key_ref": "BACKUP_SECRET_KEY",
        }
        with tempfile.TemporaryDirectory() as tmp:
            supplied = os.path.join(tmp, "customer.env")
            with open(supplied, "w") as h:
                h.write("BACKUP_ACCESS_KEY=fixture-a\nBACKUP_SECRET_KEY=fixture-b\n")
            # Inline: the shape a preloaded hosted render ships, with the
            # updater stub (core task 01a25c59 stage 3); a registry-sourced
            # hosted render fetches its host scripts instead.
            raw["images"]["source"] = "preloaded"
            rendered = build(
                valid(raw),
                registry_auth=DROPLET_AUTH,
                customer_secrets=supplied,
                host_files_ref="0123456789abcdef0123456789abcdef01234567",
            )
        self.assertNotIn("burrow-host-files", rendered.files["user-data"][0])
        size = len(rendered.files["user-data"][0].encode())
        self.assertGreater(size, 32 * 1024)
        self.assertLessEqual(size, 64 * 1024 - 512)


class MacRenderTest(unittest.TestCase):
    def test_mac_render_has_no_updater(self):
        # The mac target is out of scope; its goldens prove it byte-identical.
        from test_mac_render import MAC as MAC_EXAMPLE
        from test_mac_render import mac_build, manifest_from

        rendered = mac_build(manifest_from(MAC_EXAMPLE))
        self.assertIn("compose.yaml", rendered.files)  # positive control
        for rel, (text, _mode) in rendered.files.items():
            self.assertNotIn("burrow-update", text, rel)
            self.assertNotIn("override", rel)


# ---------------------------------------------------------------------------
# The updater.
# ---------------------------------------------------------------------------


class PinTest(UpdaterCase):
    def test_first_run_pins_the_running_digest_without_a_restart(self):
        self.write_env(env_text(channel="pinned"))
        status = self.run_updater()
        self.assertEqual(status["last_result"], "pinned")
        self.assertEqual(self.override_image(), OLD)
        self.assertEqual(self.compose_ups(), [])
        self.assertEqual(self.registry.requests, [])  # pinned: never resolves a tag
        self.assertEqual(status["current"], {"digest": OLD, "commit": "c0ffee1"})

    def test_not_pinnable_never_switches(self):
        self.world["images"]["id-old"]["refs"] = []  # preloaded: no RepoDigest
        self.save_world()
        status = self.run_updater()
        self.assertEqual(status["last_result"], "not_pinnable")
        self.request("update")
        status = self.run_updater(mode="path", now=1_000_100)
        self.assertEqual(status["last_result"], "not_pinnable")
        self.assertEqual(status["last_request"]["result"], "refused")
        self.assertEqual(self.compose_ups(), [])
        self.assertEqual(self.calls(["pull"]), [])
        self.assertIsNone(self.override_image())

    def test_a_foreign_repo_digest_is_not_pinnable(self):
        self.world["images"]["id-old"]["refs"] = ["ghcr.io/evil/core@" + D_OLD]
        self.save_world()
        self.assertEqual(self.run_updater()["last_result"], "not_pinnable")

    def test_re_render_then_updater_run_keeps_the_pin(self):
        self.pinned_first_run()
        # A re-render (task 01a1b11f) puts the fresh override back: no image line.
        self.write(self.p(upd.OVERRIDE), upd.override_text())
        self.registry.tags = {}
        self.run_updater(now=1_000_100)
        self.assertEqual(self.override_image(), OLD)

    def test_timer_rearms_the_path_unit_and_path_mode_does_not(self):
        self.run_updater()
        sc = [c["argv"] for c in self.calls() if c["tool"] == "systemctl"]
        self.assertEqual(
            sc, [["reset-failed", "burrow-updater.path"], ["start", "burrow-updater.path"]]
        )
        os.unlink(self.log_path)
        self.run_updater(mode="path")
        self.assertEqual([c for c in self.calls() if c["tool"] == "systemctl"], [])

    def test_mode_comes_from_trigger_unit(self):
        self.run_updater(mode=None, extra_env={"TRIGGER_UNIT": "burrow-updater.path"})
        self.assertEqual([c for c in self.calls() if c["tool"] == "systemctl"], [])
        self.run_updater(mode=None, extra_env={"TRIGGER_UNIT": "burrow-updater.timer"})
        self.assertTrue([c for c in self.calls() if c["tool"] == "systemctl"])

    def test_dirs_and_status_modes(self):
        self.run_updater()
        self.assertEqual(stat.S_IMODE(os.stat(self.p(upd.STATE)).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(self.p(upd.CORE_DIR)).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(self.p(upd.INBOX)).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(self.p(upd.STATUS)).st_mode), 0o644)
        status = self.status()
        for key in (
            "channel", "auto_update", "last_result", "last_checked_at", "deferred_since",
            "current", "available", "last_rollback", "pending_irreversible", "last_request",
        ):  # fmt: skip
            self.assertIn(key, status)
        self.assertIn(status["last_result"], upd.RESULTS)


class ChannelTest(UpdaterCase):
    def test_up_to_date(self):
        self.registry.tags = {"core-stable": D_OLD}
        self.assertEqual(self.run_updater()["last_result"], "up_to_date")
        self.assertEqual(self.compose_ups(), [])

    def test_no_release_on_channel(self):
        self.registry.tags = {}
        self.assertEqual(self.run_updater()["last_result"], "no_release_on_channel")

    def test_registry_is_read_by_head_with_an_anonymous_token_and_no_pull(self):
        self.drop("settings.json", {"auto_update": False})
        status = self.run_updater()
        self.assertEqual(status["last_result"], "checked")
        self.assertEqual(status["available"], {"digest": NEW})
        self.assertEqual(self.calls(["pull"]), [])
        self.assertEqual(self.registry.heads(), ["/v2/acme/core/manifests/core-stable"] * 2)
        self.assertIn(("GET", "/token?service=fake&scope=repository%3Aacme%2Fcore%3Apull"),
                      self.registry.requests)  # fmt: skip
        # A check pulls nothing. The release metadata the self-update reads
        # (stage 4) is fetched by digest, never by tag.
        manifest_gets = [
            r[1] for r in self.registry.requests if "manifests" in r[1] and r[0] == "GET"
        ]
        self.assertTrue(manifest_gets)  # positive control: it was read
        self.assertEqual({p for p in manifest_gets}, {f"/v2/acme/core/manifests/{D_NEW}"})

    def test_edge_channel_and_play_flavour_name_the_tag(self):
        self.write_env(env_text(channel="edge", flavour="play"))
        self.registry.tags = {"play-edge": D_NEW}
        self.assertEqual(self.run_updater()["last_result"], "ok")
        self.assertIn("/v2/acme/core/manifests/play-edge", self.registry.heads())

    def test_vendor_candidate_channel_pulls_the_held_play_candidate(self):
        self.write_env(env_text(channel="candidate", flavour="play"))
        self.registry.tags = {"play-candidate": D_NEW}
        self.assertEqual(self.run_updater()["last_result"], "ok")
        self.assertIn("/v2/acme/core/manifests/play-candidate", self.registry.heads())

    def test_bad_digest_is_skipped(self):
        self.write(self.p(f"{upd.STATE}/bad_digests"), json.dumps([D_NEW]))
        self.assertEqual(self.run_updater()["last_result"], "skipped_bad_digest")
        self.assertEqual(self.calls(["pull"]), [])

    def test_bad_config_refuses_to_run(self):
        self.write_env(env_text(repo="NOT A REPO"))
        env = {
            "BURROW_UPDATE_ROOT": self.root, "BURROW_UPDATE_DOCKER": self.docker,
            "PATH": "/usr/bin:/bin",
        }  # fmt: skip
        proc = subprocess.run([sys.executable, "-I", UPDATER, "--mode", "timer"], env=env,
                              capture_output=True, text=True, timeout=30, check=False)  # fmt: skip
        self.assertEqual(proc.returncode, 2)
        self.assertEqual(self.calls(["compose"]), [])


class SwitchTest(UpdaterCase):
    def test_forward_update_ok_records_previous_before_the_switch(self):
        self.world["images"]["id-third"] = image(THIRD, "7hird04")
        self.save_world()
        self.pinned_first_run()
        status = self.run_updater(now=1_000_100)
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual(status["current"], {"digest": NEW, "commit": "beef002"})
        ups = self.compose_ups()
        self.assertEqual(len(ups), 1)
        self.assertEqual(ups[0]["argv"], ["compose", "up", "-d", "--no-deps", "core-platform"])
        self.assertEqual(ups[0]["cwd"], os.path.realpath(self.p("/opt/burrow")))
        # previous_digest was on disk BEFORE the override changed and compose ran.
        self.assertEqual(ups[0]["previous_digest"], OLD + "\n")
        first_new_override = next(c for c in self.calls() if NEW in (c["override"] or ""))
        self.assertEqual(first_new_override["previous_digest"], OLD + "\n")
        self.assertEqual(self.state("previous_digest"), OLD)
        self.assertEqual(self.override_image(), NEW)
        self.assertEqual(self.calls(["pull"])[0]["argv"], ["pull", NEW])
        # The pinning run kept only the running image; the switch keeps the
        # new running image and its rollback target.
        removed = [c["argv"][2] for c in self.calls(["image", "rm"])]
        self.assertEqual(sorted(removed), sorted([NEW, OTHER, THIRD]))
        local = {r for img in self.load_world()["images"].values() for r in img["refs"]}
        self.assertEqual(local, {OLD, NEW})

    def test_health_requires_the_new_commit(self):
        self.world["images"]["id-new"]["health_commit"] = "c0ffee1"  # old code answering
        self.save_world()
        self.pinned_first_run()
        status = self.run_updater(now=1_000_100)
        self.assertEqual(status["last_result"], "rolled_back")

    def test_unknown_revision_skips_the_commit_match(self):
        self.world["images"]["id-new"]["revision"] = "unknown"
        self.world["images"]["id-new"]["health_commit"] = "whatever"
        self.save_world()
        self.pinned_first_run()
        self.assertEqual(self.run_updater(now=1_000_100)["last_result"], "ok")

    def test_unhealthy_rolls_back_and_marks_the_digest_bad(self):
        self.world["images"]["id-new"]["health"] = "unhealthy"
        self.save_world()
        self.pinned_first_run()
        status = self.run_updater(now=1_000_100)
        self.assertEqual(status["last_result"], "rolled_back")
        self.assertEqual(len(self.compose_ups()), 2)
        self.assertEqual(self.override_image(), OLD)
        self.assertEqual(self.load_world()["running"], "id-old")
        self.assertEqual(self.bad(), [D_NEW])
        self.assertEqual(status["last_rollback"]["from"], "beef002")
        self.assertEqual(status["last_rollback"]["to"], "c0ffee1")
        # The next timer run does not re-apply it.
        status = self.run_updater(now=1_004_000)
        self.assertEqual(status["last_result"], "skipped_bad_digest")
        self.assertEqual(len(self.compose_ups()), 2)

    def test_a_failed_rollback_stops(self):
        self.world["images"]["id-new"]["health"] = "unhealthy"
        self.world["images"]["id-old"]["health_ok"] = False
        self.save_world()
        self.pinned_first_run()
        status = self.run_updater(now=1_000_100)
        self.assertEqual(status["last_result"], "rollback_failed")
        self.assertEqual(len(self.compose_ups()), 2)

    def test_auto_rollback_runs_even_if_a_meeting_went_live(self):
        self.world["images"]["id-new"]["health"] = "unhealthy"
        self.world["psql"] = [[0, "0"], [0, "3"]]
        self.save_world()
        self.pinned_first_run()
        status = self.run_updater(now=1_000_100)
        self.assertEqual(status["last_result"], "rolled_back")
        self.assertEqual(len(self.calls(["exec", "core-postgres", "psql"])), 1)


class MeetingTest(UpdaterCase):
    def test_a_live_meeting_defers_the_timer_and_keeps_deferred_since(self):
        self.world["psql"] = [[0, "1"]]
        self.save_world()
        status = self.run_updater(now=1_000_000)
        self.assertEqual(status["last_result"], "deferred_meeting_live")
        since = status["deferred_since"]
        self.assertIsNotNone(since)
        status = self.run_updater(now=1_003_600)
        self.assertEqual(status["deferred_since"], since)
        self.assertEqual(self.compose_ups(), [])
        self.assertIsNone(self.state("previous_digest"))
        self.world = self.load_world()
        self.world["psql"] = [[0, "0"]]
        self.save_world()
        status = self.run_updater(now=1_007_200)
        self.assertEqual(status["last_result"], "ok")
        self.assertIsNone(status["deferred_since"])

    def test_a_live_meeting_defers_update_now(self):
        self.world["psql"] = [[0, "2"]]
        self.save_world()
        self.request("update")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "deferred_meeting_live")
        self.assertEqual(self.compose_ups(), [])

    def test_a_query_error_fails_closed(self):
        self.world["psql"] = [[2, ""]]
        self.save_world()
        self.assertEqual(self.run_updater()["last_result"], "deferred_meeting_live")
        self.world = self.load_world()
        self.world["psql"] = [[0, "garbage"]]
        self.save_world()
        self.assertEqual(self.run_updater(now=1_000_100)["last_result"], "deferred_meeting_live")
        self.assertEqual(self.compose_ups(), [])

    def test_the_stale_bound_is_in_the_query(self):
        self.write_env(env_text(stale=3))
        self.run_updater()
        sql = self.calls(["exec", "core-postgres", "psql"])[0]["argv"][-1]
        self.assertIn("status = 'live'", sql)
        self.assertIn("started_at > now() - interval '3 hours'", sql)
        self.assertIn("from meetings", sql)

    def test_the_default_stale_bound_is_twelve_hours(self):
        self.run_updater()
        sql = self.calls(["exec", "core-postgres", "psql"])[0]["argv"][-1]
        self.assertIn("interval '12 hours'", sql)


class IrreversibleTest(UpdaterCase):
    def test_studio_discard_release_list_holds_timer_then_requires_dump_and_blocks_rollback(self):
        path = os.path.join(REPO_ROOT, "deployment", "release", "irreversible-migrations.txt")
        with open(path, encoding="utf-8") as source:
            current = [line.strip() for line in source if re.fullmatch(r"\d{14}", line.strip())]
        version = "20261122120000"
        self.assertIn(version, current)
        self.world["images"]["id-old"]["irreversible"] = [v for v in current if v != version]
        self.world["images"]["id-new"]["irreversible"] = current
        self.save_world()
        held = self.run_updater()
        self.assertEqual(held["last_result"], "held_irreversible")
        self.assertEqual(held["pending_irreversible"], [version])
        self.assertEqual(self.compose_ups(), [])
        self.request("update")
        self.assertEqual(self.run_updater(mode="path", now=1_000_100)["last_result"], "ok")
        self.assertEqual(len(self.calls(["exec", "core-postgres", "pg_dump"])), 1)
        self.request("rollback", request_id="r2")
        refused = self.run_updater(mode="path", now=1_000_200)
        self.assertEqual(refused["last_request"]["reason"], "rollback_blocked_irreversible")

    def test_the_timer_holds_a_crossing(self):
        self.world["images"]["id-old"]["irreversible"] = ["20260101_a"]
        self.world["images"]["id-new"]["irreversible"] = ["20260101_a", "20261101_b"]
        self.save_world()
        status = self.run_updater()
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(status["pending_irreversible"], ["20261101_b"])
        self.assertEqual(self.compose_ups(), [])
        self.assertIsNone(self.state("previous_digest"))

    def test_a_hold_leaves_only_the_running_and_rollback_images(self):
        # The channel moves three times while the timer holds each crossing.
        # Only the running image and previous_digest stay: the pulled
        # candidate is deleted at the end of every held run.
        prev = f"{REPO}@{digest('9')}"
        releases = [f"{REPO}@{digest(ch)}" for ch in "ef1"]
        self.world["images"] = {
            "id-old": image(OLD, "c0ffee1", ["20260101_a"]),
            "id-prev": image(prev, "9rev000", ["20260101_a"]),
        }
        self.world["remote"] = {
            f"id-r{i}": image(ref, f"rel000{i}", ["20260101_a", f"2026110{i}_b"])
            for i, ref in enumerate(releases)
        }
        self.save_world()
        self.write(self.p(f"{upd.STATE}/previous_digest"), prev + "\n")
        self.pinned_first_run()
        for i, ref in enumerate(releases):
            self.registry.tags = {"core-stable": ref.rpartition("@")[2]}
            status = self.run_updater(now=1_000_100 + 4_000 * i)
            self.assertEqual(status["last_result"], "held_irreversible")
            self.assertEqual(status["available"], {"digest": ref})
            self.assertEqual(status["pending_irreversible"], [f"2026110{i}_b"])
            local = {r for img in self.load_world()["images"].values() for r in img["refs"]}
            self.assertEqual(local, {OLD, prev})
            self.assertEqual(status["last_prune"], {"removed": 1, "kept": 2, "error": None})
        self.assertEqual(len(self.calls(["pull"])), 3)
        self.assertEqual(self.compose_ups(), [])
        self.assertEqual(self.load_world()["running"], "id-old")
        # The rollback target survived the holds.
        self.request("rollback")
        status = self.run_updater(mode="path", now=1_020_000)
        self.assertEqual(status["last_result"], "rolled_back")
        self.assertEqual(self.load_world()["running"], "id-prev")

    def test_a_missing_list_on_the_new_image_holds(self):
        self.world["images"]["id-new"]["irreversible"] = None
        self.save_world()
        self.assertEqual(self.run_updater()["last_result"], "held_irreversible")

    def test_a_missing_list_on_the_running_image_is_empty(self):
        self.world["images"]["id-old"]["irreversible"] = None
        self.world["images"]["id-new"]["irreversible"] = []
        self.save_world()
        self.assertEqual(self.run_updater()["last_result"], "ok")

    def test_update_now_crosses_after_a_dump_and_then_blocks_rollback(self):
        self.world["images"]["id-new"]["irreversible"] = ["20261101_b"]
        self.save_world()
        self.request("update")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual(len(self.calls(["exec", "core-postgres", "pg_dump"])), 1)
        dump = self.p(upd.DUMP)
        self.assertEqual(stat.S_IMODE(os.stat(dump).st_mode), 0o600)
        self.assertEqual(self.read(dump), "PGDMP-fake")
        dump_at = next(i for i, c in enumerate(self.calls()) if "pg_dump" in c["argv"])
        up_at = next(i for i, c in enumerate(self.calls()) if c["argv"][:2] == ["compose", "up"])
        self.assertLess(dump_at, up_at)
        self.request("rollback", request_id="r2")
        status = self.run_updater(mode="path", now=1_000_100)
        self.assertEqual(status["last_result"], "refused")
        self.assertEqual(status["last_request"]["reason"], "rollback_blocked_irreversible")
        self.assertEqual(len(self.compose_ups()), 1)

    def test_a_crossing_that_fails_health_is_not_rolled_back(self):
        self.world["images"]["id-new"]["irreversible"] = ["20261101_b"]
        self.world["images"]["id-new"]["health"] = "unhealthy"
        self.save_world()
        self.request("update")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "failed_rollback_blocked")
        self.assertEqual(status["dump"], upd.DUMP)
        self.assertEqual(len(self.compose_ups()), 1)

    def kill_updater_during_a_crossing(self, kill_at):
        self.world["images"]["id-new"]["irreversible"] = ["20261101_b"]
        self.world["kill_updater_at"] = kill_at
        self.save_world()
        self.pinned_first_run()
        self.request("update")
        self.run_updater(mode="path", killed=True)
        self.assertEqual(len(self.calls(["exec", "core-postgres", "pg_dump"])), 1)
        self.assertEqual(self.state("previous_digest"), OLD)

    def test_an_updater_killed_after_the_new_image_starts_still_blocks_rollback(self):
        # The new image is up and may already have migrated, but the run never
        # reached save(). The crossing must be on disk before the switch.
        self.kill_updater_during_a_crossing("after_switch")
        self.assertEqual(self.load_world()["running"], "id-new")
        self.request("rollback", request_id="r2")
        status = self.run_updater(mode="path", now=1_000_100)
        self.assertEqual(status["last_result"], "refused")
        self.assertEqual(status["last_request"]["reason"], "rollback_blocked_irreversible")
        self.assertEqual(self.load_world()["running"], "id-new")
        self.assertEqual(self.override_image(), NEW)
        self.assertEqual(len(self.compose_ups()), 1)

    def test_an_updater_killed_before_the_new_image_starts_is_not_stuck(self):
        # The crossing is recorded but the old image still runs. That record
        # must not block anything while the old image runs, and the crossing
        # can still be made.
        self.kill_updater_during_a_crossing("before_switch")
        self.assertEqual(self.load_world()["running"], "id-old")
        self.request("rollback", request_id="r2")
        status = self.run_updater(mode="path", now=1_000_100)
        self.assertEqual(status["last_request"]["reason"], "already_on_previous")
        self.assertEqual(self.load_world()["running"], "id-old")
        # The timer still holds the crossing for an explicit Update now.
        status = self.run_updater(now=1_000_200)
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(self.load_world()["running"], "id-old")
        # Update now crosses, with a fresh dump, and rollback is then blocked.
        self.request("update", request_id="r3")
        status = self.run_updater(mode="path", now=1_000_300)
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual(self.load_world()["running"], "id-new")
        self.assertEqual(len(self.calls(["exec", "core-postgres", "pg_dump"])), 2)
        self.request("rollback", request_id="r4")
        status = self.run_updater(mode="path", now=1_000_400)
        self.assertEqual(status["last_request"]["reason"], "rollback_blocked_irreversible")
        self.assertEqual(self.load_world()["running"], "id-new")

    def test_an_interrupted_switch_that_starts_later_still_blocks_rollback(self):
        # Killed before compose ran, but the override already names the new
        # image, so a reboot starts it without the updater. Same barrier.
        self.kill_updater_during_a_crossing("before_switch")
        self.assertEqual(self.override_image(), NEW)
        self.world = self.load_world()
        self.world["running"] = "id-new"
        self.save_world()
        self.request("rollback", request_id="r2")
        status = self.run_updater(mode="path", now=1_000_100)
        self.assertEqual(status["last_request"]["reason"], "rollback_blocked_irreversible")
        self.assertEqual(self.load_world()["running"], "id-new")

    def test_a_failed_dump_does_not_cross(self):
        self.world["images"]["id-new"]["irreversible"] = ["20261101_b"]
        self.world["pg_dump_fails"] = True
        self.save_world()
        self.request("update")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "refused")
        self.assertEqual(status["last_request"]["reason"], "dump_failed")
        self.assertEqual(self.compose_ups(), [])


class RequestTest(UpdaterCase):
    def test_requested_rollback_marks_bad_keeps_previous_and_the_timer_stays(self):
        self.pinned_first_run()
        self.run_updater(now=1_000_100)  # forward to NEW
        self.assertEqual(self.override_image(), NEW)
        self.request("rollback")
        status = self.run_updater(mode="path", now=1_000_200)
        self.assertEqual(status["last_result"], "rolled_back")
        self.assertEqual(status["last_request"], {"request_id": "r1", "result": "rolled_back",
                                                  "reason": None})  # fmt: skip
        self.assertEqual(self.override_image(), OLD)
        self.assertEqual(self.bad(), [D_NEW])
        self.assertEqual(self.state("previous_digest"), OLD)
        ups = len(self.compose_ups())
        status = self.run_updater(now=1_004_000)
        self.assertEqual(status["last_result"], "skipped_bad_digest")
        self.assertEqual(len(self.compose_ups()), ups)

    def test_rollback_without_previous_is_refused(self):
        self.request("rollback")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "refused")
        self.assertEqual(status["last_request"]["reason"], "no_previous_digest")

    def test_rollback_target_must_be_the_configured_repo(self):
        self.write(self.p(f"{upd.STATE}/previous_digest"), "ghcr.io/evil/core@" + D_OTHER)
        self.request("rollback")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "refused")
        self.assertEqual(self.compose_ups(), [])

    def test_pinned_refuses_update_and_allows_rollback(self):
        self.world["running"] = "id-new"
        self.save_world()
        self.write_env(env_text(channel="pinned"))
        self.write(self.p(f"{upd.STATE}/previous_digest"), OLD + "\n")
        self.request("update")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "pinned")
        self.assertEqual(status["last_request"]["result"], "refused")
        self.assertEqual(self.registry.requests, [])
        self.request("rollback", request_id="r2")
        status = self.run_updater(mode="path", now=1_000_100)
        self.assertEqual(status["last_result"], "rolled_back")
        self.assertEqual(self.override_image(), OLD)

    def test_check_records_available_without_pulling(self):
        self.request("check")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "checked")
        self.assertEqual(status["available"], {"digest": NEW})
        self.assertEqual(self.calls(["pull"]), [])

    def test_update_now_ignores_auto_update_off(self):
        self.drop("settings.json", {"auto_update": False})
        self.request("update")
        status = self.run_updater(mode="path")
        self.assertFalse(status["auto_update"])
        self.assertEqual(status["last_result"], "ok")

    def test_settings_persist_and_the_timer_only_records_available(self):
        self.drop("settings.json", {"auto_update": False})
        self.run_updater(mode="path")
        status = self.run_updater(now=1_000_100)
        self.assertEqual(status["last_result"], "checked")
        self.assertEqual(self.compose_ups(), [])

    def test_the_path_mode_alone_never_updates(self):
        self.assertNotEqual(self.run_updater(mode="path")["last_result"], "ok")
        self.assertEqual(self.compose_ups(), [])

    def test_a_request_can_never_name_an_image(self):
        self.world["images"]["id-evil"] = image("ghcr.io/evil/core@" + D_THIRD, "evil")
        self.save_world()
        self.request("update", image="ghcr.io/evil/core@" + D_THIRD)
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "refused")
        self.assertEqual(status["last_request"]["reason"], "unknown_key")
        for call in self.calls():
            self.assertNotIn("evil", " ".join(call["argv"]))
        self.assertEqual(self.compose_ups(), [])

    def test_legacy_install_moves_to_the_published_repo(self):
        legacy_old = f"{LEGACY}@{D_OLD}"
        self.world["images"]["id-old"]["refs"] = [legacy_old]
        self.save_world()
        self.write_env(env_text(rollback=LEGACY))
        status = self.run_updater()
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual(self.state("previous_digest"), legacy_old)
        self.assertEqual(self.override_image(), NEW)
        self.request("rollback")
        self.assertEqual(self.run_updater(mode="path", now=1_000_100)["last_result"], "rolled_back")
        self.assertEqual(self.override_image(), legacy_old)


class InboxTest(UpdaterCase):
    def assert_refused(self, reason=None):
        status = self.run_updater(mode="path", timeout=20)
        self.assertEqual(status["last_result"], "refused")
        if reason:
            self.assertEqual(status["last_request"]["reason"], reason)
        self.assertEqual(os.listdir(self.p(upd.INBOX)), [])
        self.assertEqual(os.listdir(self.p(upd.CONSUMED)), [])
        self.assertEqual(self.compose_ups(), [])

    def inbox(self, name):
        os.makedirs(self.p(upd.INBOX), exist_ok=True)
        return os.path.join(self.p(upd.INBOX), name)

    def test_symlink_is_refused_and_its_target_untouched(self):
        target = os.path.join(self.tmp, "secret.json")
        with open(target, "w") as h:
            h.write('{"action": "update"}')
        os.symlink(target, self.inbox("request.json"))
        self.assert_refused("not_regular_file")
        self.assertTrue(os.path.exists(target))

    def test_fifo_is_refused_without_blocking(self):
        os.mkfifo(self.inbox("request.json"))
        self.assert_refused("not_regular_file")

    def test_directory_is_refused(self):
        os.makedirs(self.inbox("request.json"))
        self.assert_refused("not_regular_file")

    def test_oversize_is_refused(self):
        body = json.dumps({"action": "check", "request_id": "r1"})
        self.drop("request.json", body + " " * (4097 - len(body)), raw=True)
        self.assert_refused("oversize")

    def test_exactly_the_limit_is_read(self):
        body = json.dumps({"action": "check", "request_id": "r1"})
        self.drop("request.json", body + " " * (4096 - len(body)), raw=True)
        self.assertEqual(self.run_updater(mode="path")["last_result"], "checked")

    def test_bad_json_is_refused(self):
        self.drop("request.json", '{"action": "check",', raw=True)
        self.assert_refused("bad_json")

    def test_deep_nesting_is_refused(self):
        self.drop("request.json", "[" * 2000 + "]" * 2000, raw=True)
        self.assert_refused()
        self.drop("request.json", '{"action": "check", "request_id": {"a": [1]}}', raw=True)
        self.assert_refused("nesting")

    def test_unknown_key_bad_action_and_non_bool_are_refused(self):
        for name, payload, reason in (
            ("request.json", {"action": "check", "extra": 1}, "unknown_key"),
            ("request.json", {"action": "shell"}, "bad_action"),
            ("request.json", {"action": "update", "request_id": "x" * 65}, "bad_request_id"),
            ("settings.json", {"auto_update": "false"}, "bad_auto_update"),
            ("settings.json", {"auto_update": 0}, "bad_auto_update"),
            ("settings.json", {"auto_update": True, "channel": "edge"}, "unknown_key"),
        ):
            with self.subTest(payload=payload):
                self.drop(name, payload)
                self.assert_refused(reason)

    def test_any_other_file_is_refused_and_deleted(self):
        with open(self.inbox("override.yaml"), "w") as h:
            h.write("services: {}")
        self.assert_refused("unexpected_file")

    def test_a_second_request_within_60s_is_rate_limited(self):
        self.request("check", request_id="r1")
        self.assertEqual(self.run_updater(mode="path", now=1_000_000)["last_result"], "checked")
        self.request("check", request_id="r2")
        status = self.run_updater(mode="path", now=1_000_030)
        self.assertEqual(status["last_request"],
                         {"request_id": "r2", "result": "refused", "reason": "rate_limited"})  # fmt: skip
        self.drop("settings.json", {"auto_update": False})  # settings are exempt
        self.assertFalse(self.run_updater(mode="path", now=1_000_031)["auto_update"])
        self.request("check", request_id="r3")
        status = self.run_updater(mode="path", now=1_000_061)
        self.assertEqual(status["last_request"]["request_id"], "r3")
        self.assertEqual(status["last_result"], "checked")

    def test_consumed_is_capped(self):
        for i in range(25):
            self.drop("settings.json", {"auto_update": bool(i % 2)})
            self.run_updater(mode="path", now=1_000_000 + i)
        self.assertEqual(len(os.listdir(self.p(upd.CONSUMED))), 20)
        self.assertEqual(os.listdir(self.p(upd.INBOX)), [])


class DatabaseUntouchableTest(UpdaterCase):
    """The updater never moves the database (core task 01a2557e stage 2).

    core-postgres and its image change only through the installer's documented
    upgrade step. The updater may read the database (the live-meeting psql
    count, the pre-crossing pg_dump) and nothing else: one compose up shape,
    pulls of the configured core repo only. db_safe() enforces it inside
    docker(), before anything runs.
    """

    UP = ["compose", "up", "-d", "--no-deps", "core-platform"]

    def fresh(self):
        """Keep this world's docker calls, then start a new world."""
        kept = [c for c in self.calls() if c["tool"] == "docker"]
        self.registry.close()
        shutil.rmtree(self.tmp, ignore_errors=True)
        self.setUp()
        return kept

    def first_run_pin(self):
        self.write_env(env_text(channel="pinned"))
        return [self.run_updater()["last_result"]]

    def forward_ok(self):
        self.pinned_first_run()
        return [self.run_updater(now=1_000_100)["last_result"]]

    def auto_rollback(self):
        self.world["images"]["id-new"]["health"] = "unhealthy"
        self.save_world()
        self.pinned_first_run()
        return [self.run_updater(now=1_000_100)["last_result"]]

    def requested_rollback(self):
        self.pinned_first_run()
        self.run_updater(now=1_000_100)
        self.request("rollback")
        return [self.run_updater(mode="path", now=1_000_200)["last_result"]]

    def held_irreversible_then_crossed(self):
        self.world["images"]["id-old"]["irreversible"] = ["20260101_a"]
        self.world["images"]["id-new"]["irreversible"] = ["20260101_a", "20261101_b"]
        self.save_world()
        held = self.run_updater()["last_result"]
        self.request("update")
        return [held, self.run_updater(mode="path", now=1_000_100)["last_result"]]

    def deferred_meeting(self):
        self.world["psql"] = [[0, "1"]]
        self.save_world()
        return [self.run_updater()["last_result"]]

    def test_no_updater_path_touches_the_database(self):
        paths = {
            "first_run_pin": (self.first_run_pin, ["pinned"]),
            "forward_ok": (self.forward_ok, ["ok"]),
            "auto_rollback": (self.auto_rollback, ["rolled_back"]),
            "requested_rollback": (self.requested_rollback, ["rolled_back"]),
            "held_irreversible": (self.held_irreversible_then_crossed, ["held_irreversible", "ok"]),
            "deferred_meeting": (self.deferred_meeting, ["deferred_meeting_live"]),
        }
        calls = {}
        for name, (drive, want) in paths.items():
            with self.subTest(path=name):
                self.assertEqual(drive(), want)
            calls[name] = self.fresh()
        every = [c["argv"] for kept in calls.values() for c in kept]
        # Positive controls: the paths reached every kind of call this checks.
        self.assertTrue(any(a[:2] == ["compose", "up"] for a in every))
        self.assertTrue(any(a[0] == "pull" for a in every))
        self.assertTrue(any(a[:3] == ["exec", "core-postgres", "psql"] for a in every))
        self.assertTrue(any(a[:3] == ["exec", "core-postgres", "pg_dump"] for a in every))
        self.assertEqual(
            [a for a in calls["first_run_pin"] if a["argv"][:2] == ["compose", "up"]], []
        )
        for name, kept in calls.items():
            for argv in (c["argv"] for c in kept):
                with self.subTest(path=name, argv=argv):
                    if argv[:2] == ["compose", "up"]:
                        self.assertEqual(argv, self.UP)
                    if "pull" in argv[:2]:
                        self.assertEqual(argv[0], "pull")
                        self.assertTrue(argv[1].startswith(REPO + "@"), argv)
                    if argv[:3] in (
                        ["exec", "core-postgres", "psql"],
                        ["exec", "core-postgres", "pg_dump"],
                    ):
                        continue
                    joined = " ".join(argv)
                    self.assertNotIn("core-postgres", joined)
                    self.assertNotIn("pgvector", joined)

    def test_db_safe_refuses_database_moves(self):
        pg = "docker.io/pgvector/pgvector:pg16"
        allowed = [
            ["compose", "up", "-d", "--no-deps", "core-platform"],
            ["pull", NEW],
            ["exec", "core-postgres", "psql", "-U", "core_platform", "-c", "select 1"],
            ["exec", "core-postgres", "pg_dump", "-U", "core_platform", "-Fc"],
            ["exec", "core-platform", "wget", "-qO-", "http://localhost:4000/health"],
            ["inspect", "--format", "{{.Image}}", "core-platform"],
            ["inspect", "--format", "{{.Image}}", "core-postgres"],
            ["image", "inspect", "--format", "{{json .RepoDigests}}", "sha256:" + "f" * 64],
            ["image", "ls", "--digests", "--format", "{{.Repository}}@{{.Digest}}", REPO],
            ["image", "rm", OTHER],
            ["run", "--rm", "--pull", "never", "--entrypoint", "cat", NEW, "/app/x.txt"],
        ]
        refused = [
            ["pull", pg],
            ["pull", "docker.io/library/postgres:16"],
            ["pull", f"{REPO}-evil@{D_NEW}"],
            ["pull"],
            ["compose", "up", "-d", "core-platform"],
            ["compose", "up", "-d"],
            ["compose", "up", "-d", "--no-deps"],
            ["compose", "up", "-d", "--no-deps", "core-postgres"],
            ["compose", "up", "-d", "--no-deps", "core-platform", "core-postgres"],
            ["compose", "pull"],
            ["compose", "pull", "core-postgres"],
            ["compose", "create", "core-postgres"],
            ["compose", "restart"],
            ["compose", "restart", "core-postgres"],
            ["compose", "stop", "core-postgres"],
            ["compose", "rm", "-f", "core-postgres"],
            ["compose", "down"],
            ["compose", "down", "core-platform"],
            ["rm", "-f", "core-postgres"],
            ["stop", "core-postgres"],
            ["restart", "core-postgres"],
            ["kill", "core-postgres"],
            ["container", "rm", "core-postgres"],
            ["image", "rm", pg],
            ["rmi", pg],
            ["image", "prune", "-a"],
            ["system", "prune", "-a", "-f"],
            ["exec", "core-postgres", "sh", "-c", "pg_ctl stop"],
            ["exec", "core-postgres"],
            ["run", "--rm", pg, "postgres", "--version"],
        ]
        for argv in allowed:
            with self.subTest(allowed=argv):
                self.assertTrue(upd.db_safe(argv, REPO))
        for argv in refused:
            with self.subTest(refused=argv):
                self.assertFalse(upd.db_safe(argv, REPO))
        # Without an explicit repo it reads the one Updater loaded from
        # updater.env; before any config is loaded no pull is allowed at all.
        with mock.patch.object(upd, "_CORE_REPO", None):
            self.assertFalse(upd.db_safe(["pull", NEW]))
        with mock.patch.object(upd, "_CORE_REPO", REPO):
            self.assertTrue(upd.db_safe(["pull", NEW]))
            self.assertFalse(upd.db_safe(["pull", pg]))

    def test_a_refused_argv_is_never_executed(self):
        marker = os.path.join(self.tmp, "ran")
        fake = os.path.join(self.tmp, "bin", "docker-marker")
        with open(fake, "w") as h:
            h.write(f"#!/bin/sh\ntouch {marker}\n")
        os.chmod(fake, 0o755)
        old = os.environ.get("BURROW_UPDATE_DOCKER")
        os.environ["BURROW_UPDATE_DOCKER"] = fake
        try:
            for argv in (["compose", "pull"], ["compose", "up", "-d"], ["stop", "core-postgres"]):
                with self.subTest(argv=argv):
                    with (
                        self.assertRaises(upd.Refused) as caught,
                        contextlib.redirect_stderr(io.StringIO()) as err,
                    ):
                        upd.docker(*argv)
                    self.assertEqual(err.getvalue().count("database_untouchable"), 1)
                    self.assertEqual(str(caught.exception), "database_untouchable")
                    self.assertFalse(os.path.exists(marker))
            # Positive control: an allowed argv does run the fake.
            upd.docker("inspect", "--format", "{{.Image}}", "core-platform")
            self.assertTrue(os.path.exists(marker))
        finally:
            if old is None:
                os.environ.pop("BURROW_UPDATE_DOCKER", None)
            else:
                os.environ["BURROW_UPDATE_DOCKER"] = old


class PruneTest(UpdaterCase):
    """prune_images (core task 01a25c59 stage 1).

    After every run, whatever its result, the updater keeps the running image
    and the rollback target BY IMAGE ID and removes every other configured
    core ref, by ref. The assertions read the docker argv log, not only the
    world: real docker and the fake both refuse to remove an image a
    container uses, so world state alone cannot show that the updater never
    asked.
    """

    def local_refs(self):
        return {r for img in self.load_world()["images"].values() for r in img["refs"]}

    def removed(self):
        return [c["argv"][2] for c in self.calls(["image", "rm"])]

    def previous_digest(self, ref):
        self.write(self.p(f"{upd.STATE}/previous_digest"), ref + "\n")

    def fresh(self):
        self.registry.close()
        shutil.rmtree(self.tmp, ignore_errors=True)
        self.setUp()

    def test_prune_never_issues_rm_for_a_retained_id(self):
        old2 = f"{REPO}@{digest('6')}"
        pa, pb = f"{REPO}@{digest('7')}", f"{REPO}@{digest('8')}"
        self.world["images"] = {
            # The running image is listed by two refs; RepoDigests names one.
            "id-old": dict(image(OLD, "c0ffee1"), refs=[OLD, old2], digests=[OLD]),
            "id-prev": dict(image(pa, "9rev000"), refs=[pa, pb]),
            "id-stale": image(STALE, "57a1e00"),
        }
        self.save_world()
        self.previous_digest(pa)
        self.registry.tags = {"core-stable": D_OLD}
        status = self.run_updater()
        self.assertEqual(status["last_result"], "up_to_date")
        removed = self.removed()
        self.assertEqual(set(removed) & {OLD, old2, pa, pb}, set())
        self.assertEqual(removed, [STALE])  # positive control: prune did remove
        self.assertEqual(status["last_prune"], {"removed": 1, "kept": 4, "error": None})

    def test_prune_keeps_the_running_image_with_no_repo_digest(self):
        r2 = f"{REPO}@{digest('6')}"
        self.world["running"] = "id-run"
        self.world["images"] = {
            # RepoDigests is empty; the same ID is still listed as R2.
            "id-run": dict(image(r2, "c0ffee1"), digests=[]),
            "id-stale": image(STALE, "57a1e00"),
        }
        self.save_world()
        status = self.run_updater()
        self.assertEqual(status["last_result"], "not_pinnable")
        self.assertNotIn(r2, self.removed())
        self.assertIn(r2, self.local_refs())
        self.assertEqual(self.removed(), [STALE])
        self.assertEqual(status["last_prune"], {"removed": 1, "kept": 1, "error": None})

    def test_prune_keeps_the_rollback_image_by_id(self):
        pa, pb = f"{REPO}@{digest('7')}", f"{REPO}@{digest('8')}"
        self.world["images"]["id-prev"] = dict(image(pa, "9rev000"), refs=[pa, pb])
        self.world["images"]["id-stale"] = image(STALE, "57a1e00")
        self.save_world()
        self.previous_digest(pa)
        self.registry.tags = {"core-stable": D_OLD}
        status = self.run_updater()
        self.assertEqual(status["last_result"], "up_to_date")
        self.assertEqual({pa, pb} & set(self.removed()), set())
        self.assertLessEqual({pa, pb}, self.local_refs())
        self.assertEqual(sorted(self.removed()), sorted([NEW, OTHER, STALE]))

    def test_prune_removes_nothing_when_the_container_cannot_be_inspected(self):
        for case in ("no_container", "inspect_fails"):
            with self.subTest(case=case):
                self.fresh()
                self.world["images"]["id-stale"] = image(STALE, "57a1e00")
                if case == "no_container":
                    self.world["running"] = None
                else:
                    self.world["inspect_fails"] = True
                self.save_world()
                before = self.local_refs()
                status = self.run_updater()
                self.assertEqual(status["last_result"], "not_pinnable")
                self.assertEqual(self.calls(["image", "rm"]), [])
                self.assertEqual(self.calls(["image", "ls"]), [])
                self.assertEqual(self.local_refs(), before)
                prune = status["last_prune"]
                self.assertEqual((prune["removed"], prune["kept"]), (0, 0))
                self.assertIn("could not be inspected", prune["error"])

    def drive(self, result):
        """Set this world up to end in ``result``; returns (mode, request, rc)."""
        images = self.world["images"]
        mode, request, rc = "timer", None, 0
        if result == "up_to_date":
            self.registry.tags = {"core-stable": D_OLD}
        elif result == "held_irreversible":
            images["id-old"]["irreversible"] = ["20260101_a"]
            images["id-new"]["irreversible"] = ["20260101_a", "20261101_b"]
        elif result == "checked":
            mode, request = "path", "check"
        elif result == "no_release_on_channel":
            self.registry.tags = {}
        elif result == "deferred_meeting_live":
            self.world["psql"] = [[0, "1"]]
        elif result == "refused":
            mode, request = "path", "rollback"  # no previous_digest
        elif result == "pinned":
            self.write_env(env_text(channel="pinned"))
        elif result == "not_pinnable":
            images["id-old"]["digests"] = []
        elif result == "rolled_back":
            images["id-new"]["health"] = "unhealthy"
        elif result == "rollback_failed":
            images["id-new"]["health"] = "unhealthy"
            images["id-old"]["health_ok"] = False
        elif result == "failed_rollback_blocked":
            images["id-new"]["irreversible"] = ["20261101_b"]
            images["id-new"]["health"] = "unhealthy"
            mode, request = "path", "update"
        elif result == "database_untouchable":
            # The running image is in a rollback repo whose name db_safe reads
            # as the database's: irreversible_list(current) raises Refused.
            legacy = "registry.example.test/acme/pgvector-legacy"
            images["id-old"]["refs"] = [f"{legacy}@{D_OLD}"]
            self.write_env(env_text(rollback=legacy))
            rc = 1
        return mode, request, rc

    def test_prune_runs_after_every_result(self):
        results = [
            "ok", "up_to_date", "held_irreversible", "checked", "no_release_on_channel",
            "deferred_meeting_live", "refused", "pinned", "not_pinnable", "rolled_back",
            "rollback_failed", "failed_rollback_blocked", "database_untouchable",
        ]  # fmt: skip
        # The prune, then the disk measurement (stage 3), close every run.
        prune_calls = (["inspect", "--format"], ["image", "inspect"], ["image", "ls"],
                       ["image", "rm"], ["info", "--format"])  # fmt: skip
        for result in results:
            with self.subTest(result=result):
                self.fresh()
                self.world["images"]["id-stale"] = image(STALE, "57a1e00")
                mode, request, rc = self.drive(result)
                self.save_world()
                if request:
                    self.request(request)
                status = self.run_updater(mode=mode, rc=rc)
                if result == "database_untouchable":
                    self.assertEqual(status["error"], "database_untouchable")
                else:
                    self.assertEqual(status["last_result"], result)
                self.assertIn(STALE, self.removed())
                self.assertNotIn(STALE, self.local_refs())
                self.assertIsNone(status["last_prune"]["error"])
                self.assertGreaterEqual(status["last_prune"]["removed"], 1)
                # The prune is the run's last act: after its first `image ls`
                # nothing but prune calls follow.
                calls = [c["argv"] for c in self.calls() if c["tool"] == "docker"]
                ls_at = calls.index(next(a for a in calls if a[:2] == ["image", "ls"]))
                for argv in calls[ls_at:]:
                    self.assertIn(argv[:2], prune_calls, argv)

    def test_prune_skips_a_none_digest_row_and_foreign_repos(self):
        legacy_stale = f"{LEGACY}@{digest('4')}"
        foreign = f"ghcr.io/other/core@{D_THIRD}"
        self.write_env(env_text(rollback=LEGACY))
        self.world["images"] = {
            "id-old": image(OLD, "c0ffee1"),
            "id-none": dict(image(None, "n0ne000"), none_repo=REPO),
            "id-foreign": image(foreign, "f0re190"),
            "id-legacy": image(legacy_stale, "1egacy0"),  # listed as acme/legacy-core@
        }
        self.save_world()
        self.registry.tags = {"core-stable": D_OLD}
        status = self.run_updater()
        self.assertEqual(status["last_result"], "up_to_date")
        # Both configured repos were listed; the Docker Hub one by its full name.
        self.assertEqual([c["argv"][-1] for c in self.calls(["image", "ls"])], [REPO, LEGACY])
        self.assertEqual(self.removed(), [legacy_stale])
        world = self.load_world()["images"]
        self.assertIn("id-none", world)
        self.assertEqual(world["id-foreign"]["refs"], [foreign])
        ref_re = re.compile(rf"^({re.escape(REPO)}|{re.escape(LEGACY)})@sha256:[0-9a-f]{{64}}$")
        for argv in (c["argv"] for c in self.calls(["image", "rm"])):
            self.assertRegex(argv[2], ref_re)  # never a bare ID, never <none>
        self.assertEqual(status["last_prune"], {"removed": 1, "kept": 1, "error": None})


class LabelTest(UpdaterCase):
    """A hold decided from release labels, without a pull (core task 01a25c59 stage 2).

    The release names its irreversible migrations in an image config label;
    the updater reads the config over the registry API (every hop
    sha256-verified) and holds without pulling. Without the label it pulls,
    reads the file, and caches the verdict for that digest.
    """

    CROSSING = "v1:20260101_a,20261101_b"

    def fresh(self):
        self.registry.close()
        shutil.rmtree(self.tmp, ignore_errors=True)
        self.setUp()

    def release(self, labels, irreversible=("20260101_a", "20261101_b")):
        """Publish a release with ``labels``; its image is in the registry only."""
        rel = self.registry.publish("core-stable", labels)
        ref = f"{REPO}@{rel['index']}"
        self.world["images"]["id-old"]["irreversible"] = ["20260101_a"]
        self.world.setdefault("remote", {})["id-rel"] = image(ref, "re1ea5e", list(irreversible))
        self.save_world()
        return rel, ref

    def runs_naming(self, ref):
        return [c["argv"] for c in self.calls(["run"]) if ref in c["argv"]]

    def local_refs(self):
        return {r for img in self.load_world()["images"].values() for r in img["refs"]}

    def test_a_hold_decided_from_labels_pulls_nothing(self):
        rel, ref = self.release({upd.IRREVERSIBLE_LABEL: self.CROSSING, upd.REVISION_LABEL: "x"})
        status = self.run_updater()
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(status["pending_irreversible"], ["20261101_b"])
        self.assertEqual(status["available"], {"digest": ref})
        self.assertEqual(self.calls(["pull"]), [])
        self.assertEqual(self.runs_naming(ref), [])
        # Positive control: the running image's list was read (locally).
        self.assertEqual(len(self.runs_naming(OLD)), 1)
        base = "/v2/acme/core"
        self.assertEqual(
            self.registry.gets("manifests"),
            [f"{base}/manifests/{rel['index']}"] * 2
            + [f"{base}/manifests/{rel[upd.host_arch()]}"] * 2,
        )  # each GET: 401, then the same GET with the anonymous token
        self.assertEqual(self.registry.gets("blobs"), [f"{base}/blobs/{rel['config']}"] * 2)
        # The next run reads the release once more from the cache: no registry GET.
        status = self.run_updater(now=1_004_000)
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(len(self.registry.gets("manifests")), 4)
        self.assertEqual(self.calls(["pull"]), [])

    def test_a_labelled_release_with_no_crossing_pulls_and_switches(self):
        _, ref = self.release({upd.IRREVERSIBLE_LABEL: "v1:20260101_a"}, ["20260101_a"])
        status = self.run_updater()
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual([c["argv"] for c in self.calls(["pull"])], [["pull", ref]])
        self.assertEqual(self.runs_naming(ref), [])  # decided from the label
        self.assertEqual(self.load_world()["running"], "id-rel")

    def test_an_unlabelled_release_is_pulled_decided_and_deleted(self):
        rel, ref = self.release({upd.REVISION_LABEL: "x"})
        status = self.run_updater()
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(status["pending_irreversible"], ["20261101_b"])
        self.assertEqual(len(self.calls(["pull"])), 1)
        self.assertEqual(len(self.runs_naming(ref)), 1)
        self.assertNotIn(ref, self.local_refs())  # prune deleted the candidate
        verdict = json.loads(self.read(self.p(f"{upd.STATE}/meta.json")))["verdict"]
        self.assertEqual(verdict["digest"], rel["index"])
        # Same digest an hour later: the verdict holds it, no pull.
        status = self.run_updater(now=1_004_000)
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(status["pending_irreversible"], ["20261101_b"])
        self.assertEqual(len(self.calls(["pull"])), 1)
        self.assertNotIn(ref, self.local_refs())

    def test_an_empty_label_is_absent_not_empty(self):
        for value, want, pulls, file_reads in (
            ("", "held_irreversible", 1, 1),  # absent: pull and read the file
            ("v1:", "ok", 1, 0),  # a real empty list: no crossing, no file read
        ):
            with self.subTest(label=value):
                self.fresh()
                _, ref = self.release({upd.IRREVERSIBLE_LABEL: value})
                status = self.run_updater()
                self.assertEqual(status["last_result"], want)
                self.assertEqual(len(self.calls(["pull"])), pulls)
                self.assertEqual(len(self.runs_naming(ref)), file_reads)
        self.assertIsNone(upd.parse_irreversible_label(""))
        self.assertIsNone(upd.parse_irreversible_label(None))
        self.assertIsNone(upd.parse_irreversible_label("v2:20260101_a"))
        self.assertEqual(upd.parse_irreversible_label("v1:"), set())
        self.assertEqual(upd.parse_irreversible_label("v1:a,b"), {"a", "b"})

    def test_bytes_that_do_not_match_the_digest_are_ignored(self):
        # The served bytes claim no crossing; the real release crosses. They
        # must never be trusted: the updater falls back to the pull path.
        for hop in ("manifest", "config"):
            with self.subTest(hop=hop):
                self.fresh()
                rel, ref = self.release({upd.IRREVERSIBLE_LABEL: self.CROSSING})
                lie = {upd.IRREVERSIBLE_LABEL: "v1:20260101_a"}
                if hop == "config":
                    body = json.dumps(
                        {"architecture": "amd64", "os": "linux", "config": {"Labels": lie}}
                    ).encode()
                    self.registry.tamper[rel["config"]] = body
                else:
                    forged = self.registry.arch_manifest(
                        self.registry.config_blob(lie), upd.host_arch()
                    )
                    arch_digest = rel[upd.host_arch()]
                    self.registry.tamper[arch_digest] = self.registry.manifests[forged][1]
                status = self.run_updater()
                self.assertEqual(status["last_result"], "held_irreversible")
                self.assertEqual(status["pending_irreversible"], ["20261101_b"])
                self.assertEqual(len(self.calls(["pull"])), 1)
                self.assertEqual(len(self.runs_naming(ref)), 1)
                meta = json.loads(self.read(self.p(f"{upd.STATE}/meta.json")))
                self.assertNotIn("release", meta)

    def test_the_blob_redirect_drops_the_authorization_header(self):
        self.release({upd.IRREVERSIBLE_LABEL: self.CROSSING})
        status = self.run_updater()
        self.assertEqual(status["last_result"], "held_irreversible")
        # Positive control: the registry's blob GET carried the token.
        self.assertIn("Bearer anon-token", self.registry.blob_auth)
        self.assertEqual(self.registry.storage_auth, [None])

    def test_update_now_still_pulls_and_crosses_after_a_dump(self):
        _, ref = self.release({upd.IRREVERSIBLE_LABEL: self.CROSSING})
        self.request("update")
        status = self.run_updater(mode="path")
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual([c["argv"] for c in self.calls(["pull"])], [["pull", ref]])
        self.assertEqual(len(self.calls(["exec", "core-postgres", "pg_dump"])), 1)
        dump_at = next(i for i, c in enumerate(self.calls()) if "pg_dump" in c["argv"])
        up_at = next(i for i, c in enumerate(self.calls()) if c["argv"][:2] == ["compose", "up"])
        self.assertLess(dump_at, up_at)
        self.assertEqual(self.load_world()["running"], "id-rel")
        self.request("rollback", request_id="r2")
        status = self.run_updater(mode="path", now=1_000_100)
        self.assertEqual(status["last_request"]["reason"], "rollback_blocked_irreversible")

    def test_there_is_one_registry_client(self):
        # One token flow, one HTTP client: resolve_digest and release_config
        # both go through registry_request (architecture review, stage 2).
        with open(UPDATER, encoding="utf-8") as h:
            tree = ast.parse(h.read())
        funcs = {n.name: ast.unparse(n) for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)}

        def using(text):
            # A function's own `def name(` line is not a use of it.
            return {name for name, src in funcs.items() if text in src and text != f"{name}("}

        self.assertEqual(using("urllib.request."), {"_bearer", "_http"})
        self.assertEqual(using("urlopen"), {"_bearer"})
        self.assertEqual(using("_bearer("), {"registry_request"})
        self.assertEqual(using("WWW-Authenticate"), {"registry_request"})
        # One HTTP client (_http): the registry client, its redirect rule and
        # the self-update fetch (core task 01a25c59 stage 4), never a second.
        self.assertEqual(
            using("_http("), {"registry_request", "_follow_redirect", "fetch_verified"}
        )
        self.assertIn("verify_digest(", funcs["fetch_verified"])
        self.assertIn("fetch_verified(", funcs["self_update"])
        self.assertIn("registry_request(", funcs["resolve_digest"])
        self.assertIn("_get_verified(", funcs["release_config"])
        self.assertIn("registry_request(", funcs["_get_verified"])
        self.assertIn("verify_digest(", funcs["_get_verified"])


class StubTest(UpdaterCase):
    """bin/burrow-update as the stub an inline render embeds (core task 01a25c59 stage 3).

    The stub downloads the full updater (curl, as the host-files fetch does),
    checks its sha256 against the pin the render wrote, installs it over
    itself atomically and hands the run to it. It never runs or installs a
    file whose sha256 is not the pin.
    """

    REF = "0123456789abcdef0123456789abcdef01234567"

    def setUp(self):
        super().setUp()
        if shutil.which("curl") is None:
            self.skipTest("needs curl")
        self.served = {}
        self.source_requests = []
        served, requests = self.served, self.source_requests

        class Source(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                requests.append(self.path)
                body = served.get(self.path)
                if body is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.source = ThreadingHTTPServer(("127.0.0.1", 0), Source)
        threading.Thread(target=self.source.serve_forever, daemon=True).start()
        self.addCleanup(self.source.server_close)
        self.addCleanup(self.source.shutdown)
        self.stub = templates.updater_stub_script(self.REF, "https://source.example.test/core")
        self.bin = self.p(f"{templates.INSTALL_ROOT}/{templates.UPDATER_BIN}")
        self.write(self.bin, self.stub)
        os.chmod(self.bin, 0o755)
        self.path = f"/{self.REF}/deployment/installer/updater/burrow_update.py"
        with open(UPDATER, "rb") as h:
            self.full = h.read()

    def run_stub(self, rc=0):
        url = f"http://127.0.0.1:{self.source.server_address[1]}{self.path}"
        return self.run_updater(script=self.bin, extra_env={"BURROW_UPDATE_STUB_URL": url}, rc=rc)

    def leftovers(self):
        return [n for n in os.listdir(os.path.dirname(self.bin)) if ".tmp." in n]

    def test_the_render_pins_the_updater_sha256(self):
        sha = hashlib.sha256(self.full).hexdigest()
        self.assertIn(f'SHA256 = "{sha}"', self.stub)
        url = f"https://source.example.test/core/{self.REF}/deployment/installer/updater/"
        self.assertIn(f'SOURCE_URL = "{url}burrow_update.py"', self.stub)
        self.assertNotIn("@SHA256@", self.stub)

    def test_stub_installs_the_verified_updater_and_hands_off(self):
        self.served[self.path] = self.full
        status = self.run_stub()
        with open(self.bin, "rb") as h:
            self.assertEqual(h.read(), self.full)
        self.assertEqual(stat.S_IMODE(os.stat(self.bin).st_mode), 0o755)
        self.assertEqual(self.leftovers(), [])
        # The full updater ran this same run: a forward to NEW, and it reports
        # its own version (the stub alone reports 0).
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual(status["updater"]["version"], upd.UPDATER_VERSION)
        self.assertEqual(self.load_world()["running"], "id-new")
        # The next run is the full updater itself: no second download.
        self.run_updater(script=self.bin, now=1_004_000)
        self.assertEqual(self.source_requests, [self.path])

    def test_stub_refuses_an_updater_whose_sha256_does_not_match(self):
        for case, body in (
            ("tampered", self.full + b"# not the pinned bytes\n"),
            ("missing", None),
        ):
            with self.subTest(case=case):
                self.served.clear()
                if body is not None:
                    self.served[self.path] = body
                if os.path.exists(self.log_path):
                    os.unlink(self.log_path)
                self.run_stub(rc=75)
                with open(self.bin, encoding="utf-8") as h:
                    self.assertEqual(h.read(), self.stub)  # untouched
                self.assertEqual(self.leftovers(), [])
                self.assertEqual(self.calls(), [])  # nothing of it ran
                error = self.status()["error"]
                self.assertEqual(self.status()["updater"]["version"], 0)
                want = "sha256 mismatch" if body is not None else "download failed"
                self.assertIn("updater_fetch_failed", error)
                self.assertIn(want, error)
        # The next run, once the right bytes are served, installs and hands off.
        self.served[self.path] = self.full
        self.assertEqual(self.run_stub()["last_result"], "ok")


GIB = 1 << 30


class DiskFloorTest(UpdaterCase):
    """The free-disk floor before every pull (core task 01a25c59 stage 3).

    BURROW_UPDATE_FREE_BYTES stands in for the measured free space; the
    measurement itself (statvfs over docker's root and containerd's store)
    is tested in-process below.
    """

    def fresh(self):
        self.registry.close()
        shutil.rmtree(self.tmp, ignore_errors=True)
        self.setUp()

    def free(self, nbytes):
        return {"BURROW_UPDATE_FREE_BYTES": str(nbytes)}

    def test_low_disk_refuses_the_pull_and_reports_it(self):
        status = self.run_updater(extra_env=self.free(GIB))
        self.assertEqual(status["last_result"], "low_disk")
        self.assertEqual(self.calls(["pull"]), [])
        self.assertEqual(self.compose_ups(), [])
        disk = status["disk"]
        self.assertEqual(
            (disk["free_bytes"], disk["floor_bytes"], disk["low"]), (GIB, 4 * GIB, True)
        )
        self.assertIsNotNone(disk["checked_at"])
        self.assertEqual(status["available"], {"digest": NEW})  # what it would have pulled
        # Positive control: with room, the same run pulls and switches.
        status = self.run_updater(now=1_004_000, extra_env=self.free(8 * GIB))
        self.assertEqual(status["last_result"], "ok")
        self.assertFalse(status["disk"]["low"])

    def test_low_disk_refuses_a_requested_update(self):
        self.request("update")
        status = self.run_updater(mode="path", extra_env=self.free(GIB))
        self.assertEqual(status["last_result"], "low_disk")
        self.assertEqual(
            status["last_request"], {"request_id": "r1", "result": "low_disk", "reason": "low_disk"}
        )
        self.assertEqual(self.calls(["pull"]), [])

    def test_a_label_hold_on_low_disk_stays_held(self):
        rel = self.registry.publish(
            "core-stable", {upd.IRREVERSIBLE_LABEL: "v1:20260101_a,20261101_b"}
        )
        self.world["images"]["id-old"]["irreversible"] = ["20260101_a"]
        self.save_world()
        status = self.run_updater(extra_env=self.free(GIB))
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(status["pending_irreversible"], ["20261101_b"])
        self.assertEqual(status["available"], {"digest": f"{REPO}@{rel['index']}"})
        self.assertTrue(status["disk"]["low"])
        self.assertEqual(self.calls(["pull"]), [])

    def test_disk_is_recorded_on_every_run(self):
        drives = {
            "up_to_date": lambda: self.registry.tags.update({"core-stable": D_OLD}),
            "no_release_on_channel": lambda: self.registry.tags.clear(),
            "pinned": lambda: self.write_env(env_text(channel="pinned")),
            "not_pinnable": lambda: self.world["images"]["id-old"].update(digests=[]),
            "ok": lambda: None,
        }
        for result, drive in drives.items():
            with self.subTest(result=result):
                self.fresh()
                drive()
                self.save_world()
                status = self.run_updater(extra_env=self.free(8 * GIB))
                self.assertEqual(status["last_result"], result)
                disk = status["disk"]
                self.assertEqual(disk["free_bytes"], 8 * GIB)
                self.assertEqual(disk["floor_bytes"], 4 * GIB)
                self.assertFalse(disk["low"])
                self.assertEqual(sorted(disk), ["checked_at", "floor_bytes", "free_bytes", "low"])
                # docker's data root was asked for on this run.
                self.assertTrue(self.calls(["info", "--format", "{{.DockerRootDir}}"]))

    def test_free_bytes_takes_the_smaller_of_docker_and_containerd_roots(self):
        free = {"/var/lib/docker": 9 * GIB, "/var/lib/containerd": 2 * GIB}

        def statvfs(path):
            if path not in free:
                raise FileNotFoundError(path)
            return os.statvfs_result((4096, 4096, 0, 0, free[path] // 4096, 0, 0, 0, 0, 255))

        env = {k: v for k, v in os.environ.items() if k not in ("BURROW_UPDATE_FREE_BYTES",
                                                                "BURROW_UPDATE_ROOT")}  # fmt: skip
        with (
            mock.patch.dict(os.environ, env, clear=True),
            mock.patch.object(upd.os, "statvfs", side_effect=statvfs),
        ):
            self.assertEqual(upd.free_bytes(["/var/lib/docker", "/var/lib/containerd"]), 2 * GIB)
            self.assertEqual(upd.free_bytes(["/var/lib/containerd", "/var/lib/docker"]), 2 * GIB)
            self.assertEqual(upd.free_bytes(["/var/lib/docker"]), 9 * GIB)
            # An unmeasurable path is skipped; nothing measured is unknown.
            self.assertEqual(upd.free_bytes(["/nowhere", "/var/lib/docker"]), 9 * GIB)
            self.assertIsNone(upd.free_bytes(["/nowhere"]))

    def load_floor(self, value):
        extra = "" if value is None else f"DISK_FLOOR_BYTES={value}\n"
        self.write_env(env_text() + extra)
        with mock.patch.dict(os.environ, {"BURROW_UPDATE_ROOT": self.root}):
            return upd.load_config()["disk_floor"]

    def test_disk_floor_bytes_out_of_range_is_a_config_error(self):
        self.assertEqual(self.load_floor(None), 4 * GIB)  # the default
        self.assertEqual(self.load_floor(512 << 20), 512 << 20)  # the lowest accepted
        self.assertEqual(self.load_floor(1 << 40), 1 << 40)  # the highest
        for bad in ((512 << 20) - 1, 0, -1, (1 << 40) + 1, "lots", "4GiB", ""):
            with self.subTest(value=bad), self.assertRaises(upd.ConfigError):
                self.load_floor(bad)

    def test_disk_floor_bytes_can_lower_the_floor(self):
        # A small disk: 2 GiB free after the prune, the floor lowered to 1 GiB.
        self.write_env(env_text() + f"DISK_FLOOR_BYTES={GIB}\n")
        status = self.run_updater(extra_env=self.free(2 * GIB))
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual([c["argv"] for c in self.calls(["pull"])], [["pull", NEW]])
        self.assertEqual(status["disk"]["floor_bytes"], GIB)
        self.assertFalse(status["disk"]["low"])


CADDYFILE = "/opt/burrow/Caddyfile"
SITE = "burrow.example.test {\n\treverse_proxy core-platform:4000\n}\n"
GLOBAL = "# Generated. Do not edit; re-render.\n{\n\temail a@example.test\n}\n\n"
NIGHT = 1_000_000 - 1_000_000 % 86_400 + 5 * 3600  # 05:00 UTC, inside [4, 7)
DAY = NIGHT + 7 * 3600


class ProxyLogTextTest(unittest.TestCase):
    """with_proxy_log: only adds, and only where it can tell where to add."""

    def added(self, text):
        new, reason = upd.with_proxy_log(text)
        self.assertEqual(reason, "add")
        self.assertEqual(new.count(upd.PROXY_LOG), 1)
        # Every line that was there is still there, in order.
        rest = iter(new.splitlines())
        self.assertTrue(all(line in rest for line in text.splitlines()), new)
        self.assertEqual(upd.with_proxy_log(new), (None, "current"))
        return new

    def test_into_the_global_options(self):
        new = self.added(GLOBAL + SITE)
        self.assertEqual(new, GLOBAL.replace("{\n", "{\n" + upd.PROXY_LOG, 1) + SITE)

    def test_an_older_render_becomes_todays(self):
        golden = os.path.join(HERE, "golden")
        seen = 0
        for case in sorted(os.listdir(golden)):
            path = os.path.join(golden, case, "Caddyfile")
            if not os.path.exists(path):
                continue
            with self.subTest(case=case), open(path) as handle:
                today = handle.read()
                self.assertEqual(upd.with_proxy_log(today), (None, "current"))
                self.assertEqual(today.count(upd.PROXY_LOG), 1)
                self.assertEqual(self.added(today.replace(upd.PROXY_LOG, "")), today)
                seen += 1
        self.assertGreaterEqual(seen, 12)

    def test_a_file_without_global_options_gets_them_first(self):
        for text in (SITE, "# mine\n" + SITE, "{$SITE_ADDRESS} {\n\trespond ok\n}\n"):
            with self.subTest(text=text):
                new = self.added(text)
                body = [ln for ln in new.splitlines() if ln and not ln.startswith("#")]
                self.assertEqual(body[0], "{")
                self.assertTrue(new.endswith("\n}\n\n" + text.removeprefix("# mine\n")))

    def test_a_log_of_a_site_or_of_another_logger_does_not_count(self):
        self.added(GLOBAL + SITE.replace("\treverse", "\tlog\n\treverse"))
        self.added("{\n\tlog mine {\n\t\tinclude http.log.access\n\t}\n}\n" + SITE)

    def test_the_owners_own_default_log_is_left_alone(self):
        for own in ("\tlog {\n\t\tlevel ERROR\n\t}\n", "\tlog default {\n\t}\n", "\tlog\n"):
            with self.subTest(own=own):
                text = GLOBAL.replace("{\n", "{\n" + own, 1) + SITE
                self.assertEqual(upd.with_proxy_log(text), (None, "own_log"))
        # Ours, changed by the owner: theirs now.
        text = (GLOBAL.replace("{\n", "{\n" + upd.PROXY_LOG, 1) + SITE).replace(
            "wrap json", "wrap console"
        )
        self.assertEqual(upd.with_proxy_log(text), (None, "own_log"))

    def test_nested_blocks_and_comments_do_not_confuse_the_depth(self):
        text = "{\n\t# log {\n\tservers {\n\t\tlog x\n\t}\n} # end\n" + SITE
        self.added(text)
        text = "{\n\tservers {\n\t}\n\tlog {\n\t}\n}\n" + SITE
        self.assertEqual(upd.with_proxy_log(text), (None, "own_log"))

    def test_not_understood_changes_nothing(self):
        for text in ("", "# only a comment\n", "{\n\temail x\n", "{ email x }\n" + SITE):
            with self.subTest(text=text):
                self.assertEqual(upd.with_proxy_log(text), (None, "not_understood"))

    def test_windows_line_ends_stay(self):
        new, _ = upd.with_proxy_log((GLOBAL + SITE).replace("\n", "\r\n"))
        self.assertNotRegex(new, r"[^\r]\n")


class ProxyLogTest(UpdaterCase):
    """The updater brings the proxy's log settings to an install set up without them."""

    def setUp(self):
        super().setUp()
        self.old = GLOBAL + SITE
        self.write(self.p(CADDYFILE), self.old)
        os.chmod(self.p(CADDYFILE), 0o640)
        self.inode = os.stat(self.p(CADDYFILE)).st_ino
        self.new = upd.with_proxy_log(self.old)[0]
        self.registry.tags = {"core-stable": D_OLD}  # nothing to switch to

    def log_of(self, status):
        return (status.get("proxy_log") or {}).get("result")

    def reloads(self):
        return [c for c in self.calls() if "reload" in c["argv"]]

    def assert_unchanged(self):
        self.assertEqual(self.read(self.p(CADDYFILE)), self.old)
        self.assertIsNone(self.state("Caddyfile.before"))

    def test_at_night_adds_validates_reloads_once(self):
        status = self.run_updater(now=NIGHT)
        self.assertEqual((status["last_result"], self.log_of(status)), ("up_to_date", "updated"))
        self.assertEqual(self.read(self.p(CADDYFILE)), self.new)
        self.assertEqual(self.read(self.log_path + ".validated"), self.new)
        self.assertEqual(self.read(self.log_path + ".loaded"), self.new)
        stat_ = os.stat(self.p(CADDYFILE))
        # The container's mount follows the inode: written in place, not renamed.
        self.assertEqual((stat_.st_ino, stat_.st_mode & 0o777), (self.inode, 0o640))
        self.assertIsNone(self.state("Caddyfile.before"))
        # A second run: nothing, not even a question to the proxy.
        before = len(self.calls(["exec"]))
        status = self.run_updater(now=NIGHT + 3600)
        self.assertEqual(self.log_of(status), "current")
        self.assertEqual(len(self.reloads()), 1)
        self.assertEqual([c for c in self.calls(["exec"])[before:] if "caddy" in c["argv"]], [])
        self.assertEqual(self.read(self.p(CADDYFILE)), self.new)

    def test_by_day_it_waits_unless_core_is_being_replaced(self):
        status = self.run_updater(now=DAY)
        self.assertEqual(self.log_of(status), "waiting")
        self.assert_unchanged()
        self.registry.tags = {"core-stable": D_NEW}
        status = self.run_updater(now=DAY + 3600)
        self.assertEqual((status["last_result"], self.log_of(status)), ("ok", "updated"))
        order = [c["argv"] for c in self.calls() if "reload" in c["argv"] or "up" in c["argv"]]
        self.assertIn("reload", order[0])
        self.assertEqual(order[1][:2], ["compose", "up"])

    def test_never_during_a_meeting(self):
        for answer in ([0, "1"], [1, ""]):  # one, and a database that does not answer
            self.world["psql"] = [answer]
            self.save_world()
            self.assertEqual(self.log_of(self.run_updater(now=NIGHT)), "waiting")
        self.registry.tags = {"core-stable": D_NEW}
        status = self.run_updater(now=NIGHT + 3600)
        self.assertEqual(status["last_result"], "deferred_meeting_live")
        self.assertEqual(self.reloads(), [])
        self.assert_unchanged()

    def test_a_file_the_proxy_refuses_changes_nothing_and_core_still_updates(self):
        for fails, result in (
            ("validate_fails", "invalid"),
            ("reload_fails", "reload_failed"),
        ):
            with self.subTest(fails):
                self.world = dict(self.load_world(), running="id-old", validate_fails=False)
                self.world[fails] = True
                self.save_world()
                self.registry.tags = {"core-stable": D_NEW}
                status = self.run_updater(now=DAY)
                self.assertEqual((status["last_result"], self.log_of(status)), ("ok", result))
                self.assert_unchanged()
                self.assertEqual(os.stat(self.p(CADDYFILE)).st_ino, self.inode)
                if fails == "validate_fails":
                    self.assertEqual(self.reloads(), [])

    def test_no_proxy_another_file_or_no_file(self):
        for mode, result in (("down", "not_running"), ("stale", "other_file")):
            with self.subTest(mode):
                self.world["caddy"] = mode
                self.save_world()
                self.assertEqual(self.log_of(self.run_updater(now=NIGHT)), result)
                self.assertEqual(self.reloads(), [])
                self.assert_unchanged()
        os.unlink(self.p(CADDYFILE))
        status = self.run_updater(now=NIGHT)
        self.assertEqual((status["last_result"], self.log_of(status)), ("up_to_date", "no_file"))

    def test_unreadable_text_or_a_link_fails_quietly(self):
        with open(self.p(CADDYFILE), "wb") as handle:
            handle.write(b"\xff\xfe")
        status = self.run_updater(now=NIGHT)
        self.assertEqual((status["last_result"], self.log_of(status)), ("up_to_date", "failed"))
        os.unlink(self.p(CADDYFILE))
        self.write(self.p("/opt/burrow/real"), self.old)
        os.symlink("real", self.p(CADDYFILE))
        status = self.run_updater(now=NIGHT)
        self.assertEqual((status["last_result"], self.log_of(status)), ("up_to_date", "failed"))
        self.assertEqual([c for c in self.calls(["exec"]) if "caddy" in c["argv"]], [])
        self.assertIsNone(self.state("Caddyfile.before"))
        # Nor is a link written through when a run cut short is put back.
        self.write(self.p(f"{upd.STATE}/Caddyfile.before"), "older\n")
        self.assertEqual(self.log_of(self.run_updater(now=NIGHT)), "failed")
        self.assertEqual(self.read(self.p("/opt/burrow/real")), self.old)

    def test_a_run_killed_midway_is_put_back_first(self):
        self.world["caddy_kills_updater"] = True
        self.save_world()
        self.run_killed(NIGHT)
        self.assertEqual(self.read(self.p(f"{upd.STATE}/Caddyfile.before")), self.old)
        # Killed while writing: half a file. By day too, it is put back at once.
        with open(self.p(CADDYFILE), "r+") as handle:
            handle.truncate(20)
        self.world["caddy_kills_updater"] = False
        self.save_world()
        self.assertEqual(self.log_of(self.run_updater(now=DAY)), "waiting")
        self.assert_unchanged()
        self.assertEqual(self.log_of(self.run_updater(now=NIGHT)), "updated")

    def test_an_edit_after_a_run_cut_short_is_kept(self):
        self.world["caddy_kills_updater"] = True
        self.save_world()
        for mine in (self.new + "# mine\n", "mine.example.test {\n}\n", self.new[:40] + "# mine\n"):
            with self.subTest(mine=mine[-20:]):
                self.write(self.p(CADDYFILE), self.old)
                self.run_killed(NIGHT)
                self.assertEqual(self.state("Caddyfile.before"), self.old.strip())
                self.write(self.p(CADDYFILE), mine)
                self.assertEqual(self.log_of(self.run_updater(now=DAY)), "interrupted")
                self.assertEqual(self.read(self.p(CADDYFILE)), mine)
                self.assertIsNone(self.state("Caddyfile.before"))

    def test_every_half_written_state_is_put_back(self):
        old, new = self.old.encode(), self.new.encode()
        for cut in (0, 1, 60, len(old), len(new) - 1, len(new)):
            for half in (new[:cut], new[:cut] + old[cut:]):  # cut off, or written over
                self.write(self.p(f"{upd.STATE}/Caddyfile.before"), self.old)
                with open(self.p(CADDYFILE), "wb") as handle:
                    handle.write(half)
                self.assertEqual(self.log_of(self.run_updater(now=DAY)), "waiting", (cut, half))
                self.assert_unchanged()

    def run_killed(self, now):
        try:
            self.run_updater(now=now, killed=True)
        except TypeError:  # no status was written
            pass

    def test_nothing_of_the_file_reaches_the_status(self):
        self.write(self.p(CADDYFILE), self.old.replace("a@example.test", "distinct-owner-value"))
        self.world["validate_fails"] = True
        self.save_world()
        status = self.run_updater(now=NIGHT)
        self.assertEqual(set(status["proxy_log"]), {"result", "at"})
        self.assertNotIn("distinct-owner-value", json.dumps(status))


class ProxyReplaceTest(UpdaterCase):
    """Once, and never in the run that added the settings: a new proxy container
    with a bounded log, right before core is replaced."""

    def setUp(self):
        super().setUp()
        self.today = upd.with_proxy_log(GLOBAL + SITE)[0]
        self.write(self.p(CADDYFILE), self.today)
        self.write(self.p("/opt/burrow/compose.yaml"), "services:\n  caddy:\n    image: x\n")
        self.registry.tags = {"core-stable": D_NEW}

    def ups(self):
        return [c["argv"] for c in self.compose_ups()]

    def of_proxy(self):
        return [a for a in self.ups() if a[-1] == "caddy"]

    def result(self, status):
        return status["proxy_log"]["result"]

    def back_to_old(self, **world):
        self.world = dict(self.load_world(), running="id-old", **world)
        self.save_world()
        self.registry.tags = {"core-stable": D_NEW}

    def capped(self):
        return '  caddy:\n    logging:\n      driver: "local"\n' in self.read(self.p(upd.OVERRIDE))

    def test_once_right_before_core_and_never_again(self):
        status = self.run_updater(now=DAY)
        self.assertEqual((status["last_result"], self.result(status)), ("ok", "replaced"))
        up = ["compose", "up", "-d", "--no-deps", "--pull", "never"]
        self.assertEqual(self.ups()[0], [*up, "--force-recreate", "-t", "3", "caddy"])
        self.assertEqual(self.ups()[1][-1], "core-platform")
        self.assertTrue(self.capped())
        for _ in range(2):  # later updates, also after the owner edited the file
            self.back_to_old()
            self.write(self.p(CADDYFILE), self.today + "# mine\n")
            os.utime(self.p(CADDYFILE), (5_000_000_000, 5_000_000_000))
            status = self.run_updater(now=DAY + 3600)
            self.assertEqual((status["last_result"], self.result(status)), ("ok", "current"))
        self.assertEqual(len(self.of_proxy()), 1)
        self.assertTrue(self.capped())  # so a plain `compose up` keeps it as it is

    def test_not_in_the_run_that_adds_the_settings(self):
        self.write(self.p(CADDYFILE), GLOBAL + SITE)
        status = self.run_updater(now=DAY)
        self.assertEqual((status["last_result"], self.result(status)), ("ok", "updated"))
        self.assertEqual(self.of_proxy(), [])
        self.assertFalse(self.capped())
        self.back_to_old()
        self.assertEqual(self.result(self.run_updater(now=DAY + 3600)), "replaced")

    def test_only_with_an_update_never_at_night_or_in_a_meeting(self):
        self.registry.tags = {"core-stable": D_OLD}
        for _ in range(2):
            self.assertEqual(self.result(self.run_updater(now=NIGHT)), "current")
        self.back_to_old(psql=[[0, "1"]])
        self.assertEqual(self.run_updater(now=NIGHT)["last_result"], "deferred_meeting_live")
        self.assertEqual(self.of_proxy(), [])

    def test_an_install_rendered_with_all_this_is_left_alone_for_good(self):
        capped = {"Type": "local", "Config": {}}
        self.back_to_old(caddy_created="2098-01-01T00:00:00Z", caddy_log=capped)
        self.assertEqual(self.result(self.run_updater(now=DAY)), "current")
        # The owner edits the file later: still nothing.
        self.back_to_old(caddy_created="2001-01-01T00:00:00Z")
        self.assertEqual(self.result(self.run_updater(now=DAY + 3600)), "current")
        self.assertEqual(self.of_proxy(), [])
        self.assertFalse(self.capped())

    def test_what_counts_as_needed(self):
        early, late = "2001-01-01T00:00:00Z", "2098-01-01T00:00:00Z"
        size = {"Type": "json-file", "Config": {"max-size": "10m"}}
        for created, log, want in (
            (late, {"Type": "json-file", "Config": {}}, "replaced"),  # no bound
            (late, {"Type": "json-file", "Config": None}, "replaced"),
            (late, size, "current"),
            (late, {"Type": "journald", "Config": {}}, "current"),
            (early, size, "replaced"),  # older than the settings
        ):
            with self.subTest(created=created, log=log):
                self.write(self.p(f"{upd.STATE}/meta.json"), "{}")
                self.back_to_old(caddy_created=created, caddy_log=log)
                self.assertEqual(self.result(self.run_updater(now=DAY)), want)

    def test_a_stopped_proxy_is_left_alone(self):
        self.back_to_old(caddy="down")
        status = self.run_updater(now=DAY)
        self.assertEqual((status["last_result"], self.result(status)), ("ok", "not_running"))
        self.assertEqual(self.of_proxy(), [])

    def test_a_file_the_proxy_refuses_is_not_restarted_into(self):
        self.back_to_old(validate_fails=True)
        status = self.run_updater(now=DAY)
        self.assertEqual((status["last_result"], self.result(status)), ("ok", "invalid"))
        self.assertEqual(self.of_proxy(), [])
        self.assertFalse(self.capped())
        self.back_to_old(validate_fails=False)
        self.assertEqual(self.result(self.run_updater(now=DAY + 3600)), "replaced")

    def test_a_replacement_that_fails_goes_back_and_core_still_updates(self):
        for fails in ({"caddy_up_fails": True}, {"caddy_dead": "capped"}):
            with self.subTest(fails):
                self.write(self.p(f"{upd.STATE}/meta.json"), "{}")
                self.back_to_old(caddy_created="2001-01-01T00:00:00Z", **fails)
                before = len(self.of_proxy())
                status = self.run_updater(now=DAY, extra_env={"BURROW_UPDATE_PROXY_WAIT_S": "0"})
                self.assertEqual(
                    (status["last_result"], self.result(status)), ("ok", "replace_failed")
                )
                self.assertEqual(len(self.of_proxy()) - before, 2)
                self.assertNotIn("--force-recreate", self.of_proxy()[-1])
                self.assertFalse(self.capped())
                # Not at every update from now on.
                self.back_to_old()
                again = self.run_updater(now=DAY + 3600)
                self.assertEqual(self.result(again), "replace_failed")
                self.assertEqual(len(self.of_proxy()) - before, 2)
                self.back_to_old(caddy_up_fails=False)

    def test_killed_right_after_the_replacement_does_not_do_it_again(self):
        self.back_to_old(up_kills_updater=True)
        try:
            self.run_updater(now=DAY, killed=True)
        except TypeError:  # no status was written
            pass
        self.assertTrue(self.capped())
        self.back_to_old(up_kills_updater=False)
        status = self.run_updater(now=DAY + 3600)
        self.assertEqual((status["last_result"], self.result(status)), ("ok", "current"))
        # Asked once whether it is up (compose changes nothing then), never replaced again.
        self.assertEqual(["--force-recreate" in a for a in self.of_proxy()], [True, False])
        self.back_to_old()
        self.run_updater(now=DAY + 7200)
        self.assertEqual(len(self.of_proxy()), 2)
        self.assertTrue(self.capped())

    def test_when_the_way_back_fails_too_every_run_tries_until_it_is_up(self):
        nowait = {"BURROW_UPDATE_PROXY_WAIT_S": "0"}
        for fails in ({"caddy_up_fails": "always"}, {"caddy_dead": True}):
            with self.subTest(fails):
                self.write(self.p(f"{upd.STATE}/meta.json"), "{}")
                self.back_to_old(caddy_created="2001-01-01T00:00:00Z", **fails)
                start = len(self.of_proxy())
                status = self.run_updater(now=DAY, extra_env=nowait)
                self.assertEqual((status["last_result"], self.result(status)), ("ok", "proxy_down"))
                self.assertIn("the proxy is down", self.stderr)
                self.assertEqual(len(self.of_proxy()) - start, 2)
                # No update of core, by day, in a meeting, started by a request, and
                # with a settings file the updater would leave alone: still one try.
                self.world = dict(self.load_world(), psql=[[0, "1"]])
                self.save_world()
                self.registry.tags = {"core-stable": D_NEW}
                self.write(self.p(CADDYFILE), "{\n\tlog\n}\n" + SITE)
                for n, mode in enumerate(("timer", "path", "timer"), start=3):
                    status = self.run_updater(mode=mode, now=DAY + n * 60, extra_env=nowait)
                    self.assertEqual(self.result(status), "proxy_down")
                    self.assertIn("the proxy is down", self.stderr)
                    self.assertEqual(len(self.of_proxy()) - start, n)
                self.assertNotIn("--force-recreate", self.of_proxy()[-1])
                self.world = dict(self.load_world(), caddy_up_fails=False, caddy_dead=False)
                self.save_world()
                self.write(self.p(CADDYFILE), self.today)
                status = self.run_updater(mode="path", now=DAY + 600)
                self.assertEqual(self.result(status), "replace_failed")
                self.assertNotIn("the proxy is down", self.stderr)
                self.assertEqual(len(self.of_proxy()) - start, 6)
                # Up again: from now on it is the owner's to stop.
                self.back_to_old(caddy="stopped", psql=[[0, "0"]])
                status = self.run_updater(now=NIGHT)
                self.assertEqual(
                    (status["last_result"], self.result(status)), ("ok", "replace_failed")
                )
                self.assertEqual(len(self.of_proxy()) - start, 6)
                self.back_to_old(caddy=None)

    def test_a_proxy_its_owner_stopped_stays_stopped(self):
        for meta in ({}, {"proxy_replace": "done", "proxy_cap": True}, {"proxy_replace": "failed"}):
            with self.subTest(meta):
                self.write(self.p(f"{upd.STATE}/meta.json"), json.dumps(meta))
                self.back_to_old(caddy="stopped")
                self.assertEqual(self.run_updater(now=DAY)["last_result"], "ok")
                self.run_updater(now=NIGHT)
                self.run_updater(mode="path", now=NIGHT)
                self.assertEqual(self.of_proxy(), [])

    def test_no_proxy_service_no_line_for_it(self):
        self.run_updater(now=DAY)
        self.assertTrue(self.capped())
        # An override for a service that is gone would stop every compose command.
        self.write(self.p("/opt/burrow/compose.yaml"), "services:\n  other:\n    image: x\n")
        self.back_to_old()
        self.assertEqual(self.run_updater(now=DAY + 3600)["last_result"], "ok")
        self.assertFalse(self.capped())


# (UPDATER_VERSION, sha256 of burrow_update.py). An edit to the updater
# without a version bump fails test_updater_version_is_bumped_with_every_change:
# bump UPDATER_VERSION, then put the new pair here.
UPDATER_PIN = (6, "aed83da5032247a038491a43aa7df73c7c2d24eb191f92be0697ba5a8251c68d")


class SelfUpdateTest(UpdaterCase):
    """The updater replaces itself from the channel release (core task 01a25c59 stage 4)."""

    REV = "fedcba9876543210fedcba9876543210fedcba98"
    CROSSING = "v1:20260101_a,20261101_b"

    def setUp(self):
        super().setUp()
        self.served = {}
        self.source_requests = []
        served, requests = self.served, self.source_requests

        class Source(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                requests.append(self.path)
                body = served.get(self.path)
                if body is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.source = ThreadingHTTPServer(("127.0.0.1", 0), Source)
        threading.Thread(target=self.source.serve_forever, daemon=True).start()
        self.addCleanup(self.source.server_close)
        self.addCleanup(self.source.shutdown)
        self.env = {"BURROW_UPDATE_SOURCE_URL": f"http://127.0.0.1:{self.source.server_address[1]}"}
        self.path = f"/{self.REV}/{upd.UPDATER_REPO_PATH}"
        with open(UPDATER, "rb") as h:
            self.ours = h.read()
        self.bin = self.p(upd.UPDATER_PATH)
        self.write(self.bin, self.ours.decode())
        os.chmod(self.bin, 0o755)
        self.world["images"]["id-old"]["irreversible"] = ["20260101_a"]
        self.save_world()

    def versioned(self, version, tail=""):
        text = self.ours.decode().replace(
            f"UPDATER_VERSION = {upd.UPDATER_VERSION}\n", f"UPDATER_VERSION = {version}\n", 1
        )
        self.assertIn(f"UPDATER_VERSION = {version}\n", text)
        return (text + tail).encode()

    def release(self, body, served=None, irreversible=None, sha=None):
        """A held release (label crossing) naming ``body`` as its updater."""
        self.served[self.path] = body if served is None else served
        labels = {
            upd.IRREVERSIBLE_LABEL: self.CROSSING if irreversible is None else irreversible,
            upd.REVISION_LABEL: self.REV,
            upd.UPDATER_SHA_LABEL: sha or hashlib.sha256(body).hexdigest(),
        }
        rel = self.registry.publish("core-stable", labels)
        ref = f"{REPO}@{rel['index']}"
        self.world.setdefault("remote", {})["id-rel"] = image(ref, "re1ea5e", ["20260101_a"])
        self.save_world()
        return ref

    def installed(self):
        with open(self.bin, "rb") as h:
            return h.read()

    def run_held(self, **kwargs):
        kwargs.setdefault("extra_env", self.env)
        return self.run_updater(**kwargs)

    def test_a_holding_install_replaces_its_own_updater(self):
        newer = self.versioned(upd.UPDATER_VERSION + 1)
        self.release(newer)
        status = self.run_held()
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(self.calls(["pull"]), [])
        self.assertEqual(self.installed(), newer)
        self.assertEqual(stat.S_IMODE(os.stat(self.bin).st_mode), 0o755)
        self.assertEqual([n for n in os.listdir(os.path.dirname(self.bin)) if ".tmp." in n], [])
        updater = status["updater"]
        self.assertEqual(updater["version"], upd.UPDATER_VERSION)
        self.assertEqual(updater["available_version"], upd.UPDATER_VERSION + 1)
        self.assertIsNotNone(updater["replaced_at"])
        self.assertIsNone(updater["error"])
        # The next run IS the replaced file: it reports the new version.
        status = self.run_held(script=self.bin, now=1_004_000)
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(status["updater"]["version"], upd.UPDATER_VERSION + 1)
        self.assertIsNone(status["updater"]["error"])
        self.assertEqual(self.source_requests, [self.path])  # fetched once

    def test_a_sha_mismatch_leaves_the_updater_untouched(self):
        newer = self.versioned(upd.UPDATER_VERSION + 1)
        self.release(newer, served=newer + b"# not the labelled bytes\n")
        status = self.run_held()
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(self.installed(), self.ours)
        self.assertIn("digest", status["updater"]["error"])
        self.assertEqual(self.source_requests, [self.path])  # positive control: it fetched

    def test_an_older_or_equal_version_is_never_installed(self):
        for case, body in (
            ("equal", self.versioned(upd.UPDATER_VERSION, "# same version, other bytes\n")),
            ("older", self.versioned(upd.UPDATER_VERSION - 1)),
        ):
            with self.subTest(case=case):
                self.registry.tags.clear()
                self.release(body)
                status = self.run_held()
                self.assertEqual(status["last_result"], "held_irreversible")
                self.assertEqual(self.installed(), self.ours)
                self.assertIn("not newer", status["updater"]["error"])

    def test_a_script_that_does_not_compile_is_never_installed(self):
        broken = self.versioned(upd.UPDATER_VERSION + 1, "def broken(:\n    pass\n")
        self.release(broken)
        status = self.run_held()
        self.assertEqual(status["last_result"], "held_irreversible")
        self.assertEqual(self.installed(), self.ours)
        self.assertIn("SyntaxError", status["updater"]["error"])

    def test_an_updater_that_fails_its_self_test_is_never_installed(self):
        # It compiles and is newer, but cannot start on this install.
        text = self.versioned(upd.UPDATER_VERSION + 1).decode()
        hook = "    if args.self_test:\n"
        self.assertEqual(text.count(hook), 1)
        broken = text.replace(hook, hook + "        sys.exit(3)\n").encode()
        self.release(broken)
        status = self.run_held()
        self.assertEqual(status["last_result"], "held_irreversible")  # unchanged
        self.assertEqual(self.installed(), self.ours)
        self.assertEqual(status["updater"]["error"], "self_test_failed: exit 3")
        self.assertEqual(status["updater"]["available_version"], upd.UPDATER_VERSION + 1)
        self.assertEqual([n for n in os.listdir(os.path.dirname(self.bin)) if ".tmp." in n], [])
        self.assertEqual(self.source_requests, [self.path])  # positive control: it fetched

    def test_self_test_reads_the_live_config_and_writes_nothing(self):
        env = {"BURROW_UPDATE_ROOT": self.root, "PATH": os.environ.get("PATH", "/usr/bin:/bin")}
        before = sorted(os.listdir(self.root))
        proc = subprocess.run([sys.executable, "-I", UPDATER, "--self-test"], env=env,
                              capture_output=True, text=True, timeout=30, check=False)  # fmt: skip
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(sorted(os.listdir(self.root)), before)
        self.assertFalse(os.path.exists(self.p(upd.LOCK)))
        self.assertEqual(self.calls(), [])
        self.write_env("CHANNEL=nightly\n")  # a config it cannot read: non-zero
        proc = subprocess.run([sys.executable, "-I", UPDATER, "--self-test"], env=env,
                              capture_output=True, text=True, timeout=30, check=False)  # fmt: skip
        self.assertEqual(proc.returncode, 2)

    def test_the_pinned_channel_never_self_updates(self):
        self.release(self.versioned(upd.UPDATER_VERSION + 1))
        self.write_env(env_text(channel="pinned"))
        status = self.run_held()
        self.assertEqual(status["last_result"], "pinned")
        self.request("update")
        status = self.run_held(mode="path", now=1_000_100)
        self.assertEqual(status["last_request"]["result"], "refused")
        self.assertEqual(self.installed(), self.ours)
        self.assertEqual(self.source_requests, [])
        self.assertEqual(self.registry.requests, [])
        self.assertEqual(status["updater"]["version"], upd.UPDATER_VERSION)

    def test_a_non_https_source_is_refused_outside_tests(self):
        for url, ok in (
            ("http://source.example.test/core", False),
            ("ftp://source.example.test/core", False),
            ("https://source.example.test/core", True),
        ):
            with self.subTest(url=url):
                self.write_env(env_text() + f"UPDATER_SOURCE_URL={url}\n")
                with mock.patch.dict(os.environ, {"BURROW_UPDATE_ROOT": self.root}):
                    if ok:
                        cfg = upd.load_config()
                        self.assertEqual(upd.updater_source_base(cfg), url)
                    else:
                        with self.assertRaises(upd.ConfigError):
                            upd.load_config()
        cfg = {"repo": "ghcr.io/acme/core", "updater_source": None}
        clean = {k: v for k, v in os.environ.items() if k != "BURROW_UPDATE_SOURCE_URL"}
        with mock.patch.dict(os.environ, clean, clear=True):
            self.assertEqual(
                upd.updater_source_base(cfg), "https://raw.githubusercontent.com/acme/core"
            )
            self.assertIsNone(upd.updater_source_base(dict(cfg, repo=REPO)))
        # The test-only override is loopback http or https, nothing else.
        for url, want in (
            ("http://source.example.test", None),
            ("http://127.0.0.1:8000", "http://127.0.0.1:8000"),
            ("https://source.example.test", "https://source.example.test"),
        ):
            with mock.patch.dict(os.environ, {"BURROW_UPDATE_SOURCE_URL": url}):
                self.assertEqual(upd.updater_source_base(cfg), want)

    def test_self_update_failure_does_not_change_the_result(self):
        # A release that does not cross: the run switches whatever self-update does.
        results = {}
        for case in ("updater 404", "updater fine", "no updater labels"):
            with self.subTest(case=case):
                self.registry.close()
                shutil.rmtree(self.tmp, ignore_errors=True)
                self.setUp()
                newer = self.versioned(upd.UPDATER_VERSION + 1)
                ref = self.release(newer, irreversible="v1:20260101_a")
                if case == "updater 404":
                    self.served.clear()
                if case == "no updater labels":
                    rel = self.registry.publish(
                        "core-stable", {upd.IRREVERSIBLE_LABEL: "v1:20260101_a"}
                    )
                    ref = f"{REPO}@{rel['index']}"
                    self.world["remote"]["id-rel"] = image(ref, "re1ea5e", ["20260101_a"])
                    self.save_world()
                status = self.run_held()
                results[case] = (status["last_result"], self.load_world()["running"])
                self.assertEqual(results[case], ("ok", "id-rel"))
                if case == "updater 404":
                    self.assertIn("404", status["updater"]["error"])
                    self.assertEqual(self.installed(), self.ours)

    def test_updater_version_is_bumped_with_every_change(self):
        sha = hashlib.sha256(self.ours).hexdigest()
        self.assertEqual(
            (upd.UPDATER_VERSION, sha),
            UPDATER_PIN,
            "burrow_update.py changed: bump UPDATER_VERSION, then update UPDATER_PIN",
        )


class PruneOnlyTest(UpdaterCase):
    """``burrow-update --prune-only`` (core task 01a25c59 stage 5): what bootstrap.sh
    runs once after a refresh. The prune and the disk measurement, nothing else."""

    def test_prune_only_never_reads_the_registry_or_pulls(self):
        prev = f"{REPO}@{digest('9')}"
        self.world["images"]["id-prev"] = image(prev, "9rev000")
        self.world["images"]["id-stale"] = image(STALE, "57a1e00")
        self.save_world()
        self.write(self.p(f"{upd.STATE}/previous_digest"), prev + "\n")
        self.drop("settings.json", {"auto_update": False})  # the inbox is not read
        self.request("update")
        status = self.run_updater(mode=None, args=["--prune-only"])
        self.assertEqual(self.registry.requests, [])
        self.assertEqual(self.calls(["pull"]), [])
        self.assertEqual(self.compose_ups(), [])
        self.assertEqual([c for c in self.calls() if c["tool"] == "systemctl"], [])
        self.assertEqual(sorted(os.listdir(self.p(upd.INBOX))), ["request.json", "settings.json"])
        removed = sorted(c["argv"][2] for c in self.calls(["image", "rm"]))
        self.assertEqual(removed, sorted([NEW, OTHER, STALE]))
        local = {r for img in self.load_world()["images"].values() for r in img["refs"]}
        self.assertEqual(local, {OLD, prev})
        self.assertEqual(status["last_prune"], {"removed": 3, "kept": 2, "error": None})
        self.assertEqual(status["last_result"], "never_run")  # no run happened
        self.assertEqual(status["updater"]["version"], upd.UPDATER_VERSION)
        self.assertIn("disk", status)


T1, T2, T3 = "1" * 40, "2" * 40, "3" * 40
AH_REPO = "registry.example.test/acme/burrow-agent-host"
AH_UNIT_TEXT = "[Service]\nExecStart=/usr/local/bin/bun run /opt/burrow/agent-host/src/main.ts\n"
# A setup script as burrow_install rendered it before this updater (agents.py
# setup_script since the Burrow rename), with a head trimmed to what a test
# may run: the copy block the updater replaces is exactly as rendered.
OLD_SETUP_HEAD = f"""#!/bin/sh
set -eu
image='{AH_REPO}:stable'
dest=/opt/burrow/agent-host
# The daemon ships in the agent-host image, the artefact `contained` runs.
"""


class AgentHostTest(UpdaterCase):
    """A full_machine install's agent-host files follow core (core task 01a27828 stage 2).

    The fixture is the full_machine layout under the temp root: the daemon
    (src/main.ts, BUILD_TREE T1), its unit and drop-in, the setup script
    with its image line, versions.env. The release labels its agent-host
    tree T2; the registry (the fake docker's "remote") holds
    <AH_REPO>:tree-T2 whose copied BUILD_TREE says T2.
    """

    def setUp(self):
        super().setUp()
        ah = self.p("/opt/burrow/agent-host")
        self.write(ah + "/src/main.ts", "// agent host T1\n")
        self.write(ah + "/BUILD_TREE", T1 + "\n")
        self.write(ah + "/packaging/burrow-agent-host.service", AH_UNIT_TEXT)
        self.write(self.p(upd.AH_UNIT), AH_UNIT_TEXT)
        self.dropin = self.p(upd.AH_UNIT + ".d/10-full-machine.conf")
        self.write(self.dropin, "[Unit]\nRequires=burrow-agent-host-setup.service\n")
        self.write(self.p(upd.AH_VERSIONS), "NODE_VERSION=old\n")
        self.write(self.p(upd.AH_SETUP), self.old_setup("missing", pull_line=True))
        os.chmod(self.p(upd.AH_SETUP), 0o755)
        self.world["unit"] = AH_UNIT_TEXT
        self.world["remote"] = {"id-ah2": self.ah_image(T2)}
        self.save_world()
        _, self.rel = self.release({upd.AH_TREE_LABEL: T2})

    # -- fixture helpers -------------------------------------------------------

    def ah_image(self, tree, label=None, **extra):
        img = image(f"{AH_REPO}:tree-{label or tree}", None)
        img.update(build_tree=tree, **extra)
        return img

    def old_setup(self, pull, pull_line):
        refresh = upd._OLD_PULL if pull_line else ""
        return OLD_SETUP_HEAD + refresh + upd._OLD_TAIL.format(pull)

    def release(self, labels):
        """Publish a core release labelled ``labels``; its image is remote."""
        rel = self.registry.publish("core-stable", labels)
        ref = f"{REPO}@{rel['index']}"
        self.rel_id = "id-rel-" + rel["index"][-8:]
        self.world.setdefault("remote", {})[self.rel_id] = image(ref, "re1ea5e")
        self.save_world()
        return rel, ref

    def make_current(self):
        """Core already runs the release (up_to_date on the next run)."""
        self.world["images"][self.rel_id] = self.world["remote"].pop(self.rel_id)
        self.world["running"] = self.rel_id
        self.save_world()

    def update(self, **kw):
        env = {"BURROW_UPDATE_AGENT_HOST_POLL_S": "0"}
        env.update(kw.pop("extra_env", {}))
        return self.run_updater(extra_env=env, **kw)

    def build_tree(self, suffix=""):
        return (self.read(self.p("/opt/burrow/agent-host" + suffix + "/BUILD_TREE")) or "").strip()

    def systemctl_calls(self, verb):
        return [
            c["argv"] for c in self.calls() if c["tool"] == "systemctl" and c["argv"][0] == verb
        ]

    def host_restarts(self):
        return [a for a in self.systemctl_calls("restart") if a == ["restart", upd.AH_SERVICE]]

    def tools_runs(self):
        return (self.read(self.log_path + ".tools") or "").splitlines()

    # -- the refresh -----------------------------------------------------------

    def test_stale_host_is_refreshed_and_only_the_host_service_restarts(self):
        status = self.update()
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual(self.build_tree(), T2)
        self.assertEqual(self.build_tree(".previous"), T1)
        self.assertEqual(self.host_restarts(), [["restart", upd.AH_SERVICE]])
        # No native agent is touched: no burrow-agent@ unit in any systemctl argv.
        sysargv = [" ".join(c["argv"]) for c in self.calls() if c["tool"] == "systemctl"]
        self.assertFalse([a for a in sysargv if "burrow-agent@" in a], sysargv)
        ah = status["agent_host"]
        self.assertEqual(
            {k: ah[k] for k in ("result", "tree", "previous_tree", "expected", "error")},
            {"result": "refreshed", "tree": T2, "previous_tree": T1, "expected": T2,
             "error": None},
        )  # fmt: skip
        self.assertEqual(ah["agents_restart_pending"], T2)
        self.assertEqual(ah["refreshed_at"], upd.iso(1_000_000))
        self.assertEqual(self.read(self.p(upd.AH_TREE_FILE)), T2 + "\n")
        self.assertEqual(self.read(self.p(upd.AH_VERSIONS)), "NODE_VERSION=222222\n")
        self.assertEqual(
            self.tools_runs(),
            [f"{self.p('/opt/burrow/agent-host.incoming/packaging')} {self.p(upd.AH_VERSIONS)}"],
        )
        self.assertEqual(self.read(self.p(upd.AH_INSTALL)), upd.AGENT_HOST_INSTALL_SH)
        # Every docker argv of the run, the routine's included, passes db_safe.
        argvs = [c["argv"] for c in self.calls() if c["tool"] == "docker"]
        self.assertIn(["pull", f"{AH_REPO}:tree-{T2}"], argvs)
        self.assertIn(["create", "--pull", "never", f"{AH_REPO}:tree-{T2}"], argvs)
        with mock.patch.object(upd, "_AGENT_HOST_REPO", AH_REPO):
            for argv in argvs:
                self.assertTrue(upd.db_safe(argv, REPO), argv)
        # The drop-in is never touched; the unit is unchanged (same bytes).
        self.assertEqual(self.systemctl_calls("daemon-reload"), [])
        self.assertTrue(os.path.isfile(self.dropin))

    def test_a_current_host_is_not_touched_on_any_run(self):
        # THE TEMPTING WRONG IMPLEMENTATION (restart on every run) fails here.
        self.write(self.p("/opt/burrow/agent-host/BUILD_TREE"), T2 + "\n")
        for now in (1_000_000, 1_004_000, 1_008_000):  # a switch, then up_to_date twice
            status = self.update(now=now)
            self.assertIn(status["last_result"], ("ok", "up_to_date"))
            self.assertEqual(status["agent_host"]["result"], "current")
        self.assertEqual(self.host_restarts(), [])
        self.assertEqual(self.systemctl_calls("is-active"), [])
        docker = [c["argv"] for c in self.calls() if c["tool"] == "docker"]
        self.assertFalse([a for a in docker if AH_REPO in " ".join(a)], docker)
        self.assertEqual(self.calls(["create"]) + self.calls(["cp"]), [])
        self.assertEqual(self.tools_runs(), [])
        # A current run still pins the tree for the next boot (stage 3).
        self.assertEqual(self.read(self.p(upd.AH_TREE_FILE)), T2 + "\n")
        self.assertEqual(
            self.read(self.p(upd.AH_SETUP)),
            upd.rewrite_setup_script(self.old_setup("missing", True)),
        )
        self.assertTrue(status["agent_host"]["setup_rewritten"])
        self.assertIsNone(status["agent_host"]["agents_restart_pending"])

    def test_a_current_run_writes_a_missing_tree_file_without_a_restart(self):
        # A run that died after the daemon restart left the tree file and the
        # setup script unwritten; the next (current) run writes both.
        self.write(self.p("/opt/burrow/agent-host/BUILD_TREE"), T2 + "\n")
        self.make_current()
        self.assertIsNone(self.read(self.p(upd.AH_TREE_FILE)))
        status = self.update()
        self.assertEqual(status["agent_host"]["result"], "current")
        self.assertEqual(self.read(self.p(upd.AH_TREE_FILE)), T2 + "\n")
        self.assertIn(f"exec sh {upd.AH_INSTALL} ", self.read(self.p(upd.AH_SETUP)))
        self.assertTrue(status["agent_host"]["setup_rewritten"])
        self.assertEqual(self.host_restarts(), [])
        self.assertEqual(self.systemctl_calls("is-active"), [])
        self.write(self.p(upd.AH_TREE_FILE), T1 + "\n")  # stale
        self.update(now=1_004_000)
        self.assertEqual(self.read(self.p(upd.AH_TREE_FILE)), T2 + "\n")
        self.assertEqual(self.host_restarts(), [])

    def test_an_unmatched_setup_script_reports_setup_rewritten_false(self):
        hand = self.old_setup("missing", True) + "echo hand edited\n"
        self.write(self.p(upd.AH_SETUP), hand)
        status = self.update()
        self.assertEqual(status["agent_host"]["result"], "refreshed")
        self.assertIs(status["agent_host"]["setup_rewritten"], False)
        self.assertEqual(self.read(self.p(upd.AH_SETUP)), hand)  # a root boot script left alone
        self.assertEqual(self.read(self.p(upd.AH_TREE_FILE)), T2 + "\n")

    def test_an_install_without_build_tree_is_refreshed(self):
        os.unlink(self.p("/opt/burrow/agent-host/BUILD_TREE"))  # every install before v3
        status = self.update()
        self.assertEqual(status["agent_host"]["result"], "refreshed")
        self.assertEqual(status["agent_host"]["previous_tree"], "unknown")
        self.assertEqual(self.build_tree(), T2)
        self.assertEqual(len(self.host_restarts()), 1)

    def test_a_refresh_is_retried_on_an_up_to_date_run(self):
        self.make_current()
        remote = self.world["remote"].pop("id-ah2")
        self.save_world()
        status = self.update()
        self.assertEqual(status["last_result"], "up_to_date")
        self.assertEqual(status["agent_host"]["result"], "image_missing")
        self.assertIn("manifest unknown", status["agent_host"]["error"])
        self.assertEqual(self.build_tree(), T1)
        self.assertEqual(self.host_restarts(), [])
        self.assertEqual(self.calls(["create"]), [])
        world = self.load_world()
        world["remote"]["id-ah2"] = remote  # the tag is published later
        self.world = world
        self.save_world()
        status = self.update(now=1_004_000)
        self.assertEqual(status["agent_host"]["result"], "refreshed")
        self.assertEqual(self.build_tree(), T2)

    def test_a_copy_whose_build_tree_is_not_the_label_is_refused(self):
        self.world["remote"]["id-ah2"] = self.ah_image(T3, label=T2)
        self.save_world()
        status = self.update()
        self.assertEqual(status["last_result"], "ok")  # core is not affected
        self.assertEqual(status["agent_host"]["result"], "tree_mismatch")
        self.assertEqual(
            status["agent_host"]["error"], "copied tree did not match the release label"
        )
        self.assertEqual(self.build_tree(), T1)
        self.assertFalse(os.path.exists(self.p("/opt/burrow/agent-host.incoming")))
        self.assertFalse(os.path.exists(self.p("/opt/burrow/agent-host.previous")))
        self.assertEqual(self.host_restarts(), [])
        self.assertEqual(self.tools_runs(), [])
        self.assertEqual(self.read(self.p(upd.AH_VERSIONS)), "NODE_VERSION=old\n")

    def test_failed_tools_install_swaps_nothing(self):
        self.world["remote"]["id-ah2"] = self.ah_image(T2, tools_rc=1)
        self.save_world()
        status = self.update()
        self.assertEqual(status["agent_host"]["result"], "tools_failed")
        self.assertEqual(self.build_tree(), T1)
        self.assertEqual(self.read(self.p(upd.AH_VERSIONS)), "NODE_VERSION=old\n")
        self.assertEqual(self.host_restarts(), [])

    def test_a_daemon_that_does_not_come_up_is_rolled_back(self):
        new_unit = AH_UNIT_TEXT + "Environment=NEW=1\n"
        self.world["remote"]["id-ah2"] = self.ah_image(T2, unit=new_unit)
        # Active once, then failed: the streak of three is never reached. After
        # the rollback's restart it is active again.
        self.world["host_active"] = ["active", "failed"] * 10 + ["active"] * 3
        self.save_world()
        status = self.update()
        self.assertEqual(status["last_result"], "ok")
        ah = status["agent_host"]
        self.assertEqual(ah["result"], "rolled_back")
        self.assertEqual(ah["tree"], T1)
        self.assertEqual(ah["bad_tree"], T2)
        self.assertIsNone(ah["agents_restart_pending"])
        self.assertEqual(self.build_tree(), T1)
        self.assertFalse(os.path.exists(self.p("/opt/burrow/agent-host.previous")))
        self.assertEqual(len(self.host_restarts()), 2)
        self.assertEqual(self.read(self.p(upd.AH_UNIT)), AH_UNIT_TEXT)  # put back
        self.assertEqual(len(self.systemctl_calls("daemon-reload")), 2)
        self.assertEqual(self.read(self.p(upd.AH_VERSIONS)), "NODE_VERSION=old\n")
        self.assertIsNone(self.read(self.p(upd.AH_TREE_FILE)))
        # The same tree is not tried again (no restart every hour) ...
        world = self.load_world()
        world["host_active"] = "active"
        self.world = world
        self.save_world()
        status = self.update(now=1_004_000)
        self.assertEqual(status["agent_host"]["result"], "skipped_bad_tree")
        self.assertEqual(len(self.host_restarts()), 2)
        # ... until the release names another one.
        self.world = self.load_world()
        self.world["remote"]["id-ah3"] = self.ah_image(T3)
        self.save_world()
        self.registry.tags = {}
        self.release({upd.AH_TREE_LABEL: T3})
        status = self.update(now=1_008_000)
        self.assertEqual(status["agent_host"]["result"], "refreshed")
        self.assertEqual(self.build_tree(), T3)

    def test_a_changed_unit_is_installed_and_reloaded(self):
        new_unit = AH_UNIT_TEXT + "Environment=NEW=1\n"
        self.world["remote"]["id-ah2"] = self.ah_image(T2, unit=new_unit)
        self.save_world()
        status = self.update()
        self.assertEqual(status["agent_host"]["result"], "refreshed")
        self.assertEqual(self.read(self.p(upd.AH_UNIT)), new_unit)
        self.assertEqual(self.systemctl_calls("daemon-reload"), [["daemon-reload"]])
        self.assertEqual(
            self.read(self.dropin), "[Unit]\nRequires=burrow-agent-host-setup.service\n"
        )

    def test_not_full_machine_is_left_alone(self):
        for missing in ("/opt/burrow/agent-host/src/main.ts", upd.AH_UNIT):
            with self.subTest(missing=missing):
                self.fresh()
                os.unlink(self.p(missing))
                status = self.update()
                self.assertEqual(status["last_result"], "ok")
                self.assertNotIn("agent_host", status)
                self.assertEqual(self.host_restarts(), [])
                self.assertEqual(self.build_tree(), T1)

    def fresh(self):
        self.registry.close()
        shutil.rmtree(self.tmp, ignore_errors=True)
        self.setUp()

    def test_no_agent_host_action_when_core_does_not_switch(self):
        cases = {
            "core unhealthy, rolled back": lambda: self.world["remote"][self.rel_id].update(
                health="unhealthy"
            ),
            "pinned channel": lambda: self.write_env(env_text(channel="pinned")),
            "auto update off": lambda: self.drop("settings.json", {"auto_update": False}),
            "meeting live": lambda: self.world.update(psql=[[0, "1"]]),
        }
        for name, arrange in cases.items():
            with self.subTest(name):
                self.fresh()
                arrange()
                self.save_world()
                status = self.update()
                self.assertNotEqual(status["last_result"], "ok")
                self.assertNotIn("agent_host", status)
                self.assertEqual(self.build_tree(), T1)
                self.assertEqual(self.host_restarts(), [])
                self.assertEqual(self.calls(["create"]), [])

    def test_a_check_request_does_not_refresh(self):
        self.make_current()
        self.request("check")
        status = self.update(mode="path")
        self.assertEqual(status["last_result"], "up_to_date")
        self.assertNotIn("agent_host", status)
        self.assertEqual(self.build_tree(), T1)

    def test_no_label_or_no_image_line_touches_nothing(self):
        for name in ("no label", "no image line", "digest-pinned image"):
            with self.subTest(name):
                self.fresh()
                if name == "no label":
                    self.registry.tags = {}
                    self.release({upd.REVISION_LABEL: "x"})
                elif name == "no image line":
                    self.write(self.p(upd.AH_SETUP), "#!/bin/sh\n")
                else:
                    self.write(
                        self.p(upd.AH_SETUP),
                        self.old_setup("missing", True).replace(
                            f"{AH_REPO}:stable", f"{AH_REPO}@{D_NEW}"
                        ),
                    )
                status = self.update()
                self.assertEqual(status["last_result"], "ok")
                want = "no_label" if name == "no label" else "no_image"
                self.assertEqual(status["agent_host"]["result"], want)
                self.assertEqual(self.calls(["pull", f"{AH_REPO}:tree-{T2}"]), [])
                self.assertEqual(self.host_restarts(), [])

    def test_low_disk_pulls_nothing(self):
        self.make_current()
        status = self.update(extra_env={"BURROW_UPDATE_FREE_BYTES": "1"})
        self.assertEqual(status["agent_host"]["result"], "low_disk")
        self.assertEqual(self.calls(["pull"]), [])

    # -- a reboot after the refresh ---------------------------------------------

    def boot(self, extra=None):
        """Run the install's setup script as its boot unit would, against the
        temp root (its absolute /opt/burrow/bin paths pointed there)."""
        text = self.read(self.p(upd.AH_SETUP))
        text = text.replace("/opt/burrow/bin/", self.p("/opt/burrow/bin/"))
        script = os.path.join(self.tmp, "boot-setup")
        with open(script, "w") as h:
            h.write(text)
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "BURROW_UPDATE_ROOT": self.root,
            "BURROW_UPDATE_DOCKER": self.docker,
            "FAKE_WORLD": self.world_path,
            "FAKE_LOG": self.log_path,
        }
        env.update(extra or {})
        return subprocess.run(
            ["/bin/sh", script], env=env, capture_output=True, text=True, timeout=60, check=False
        )

    def test_a_reboot_after_a_refresh_keeps_the_refreshed_tree(self):
        # The floating tag still names the OLD build (T1) on the host.
        self.world["images"]["id-ah1"] = self.ah_image(T1)
        self.world["images"]["id-ah1"]["refs"] = [f"{AH_REPO}:stable"]
        self.save_world()
        status = self.update()
        self.assertEqual(status["agent_host"]["result"], "refreshed")
        setup = self.read(self.p(upd.AH_SETUP))
        self.assertTrue(setup.endswith(upd.setup_script_tail("always")), setup)
        self.assertTrue(setup.startswith(OLD_SETUP_HEAD), setup)
        proc = self.boot()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.build_tree(), T2)
        boot_creates = [c["argv"] for c in self.calls(["create"])]
        self.assertEqual(boot_creates[-1], ["create", "--pull", "missing", f"{AH_REPO}:tree-{T2}"])
        # Positive control: without the tree file the same boot installs the
        # floating tag, which is what an un-refreshed install's reboot does.
        os.unlink(self.p(upd.AH_TREE_FILE))
        proc = self.boot()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.build_tree(), T1)

    def test_a_reboot_keeps_the_refreshed_tree_when_the_floating_tag_moves_on(self):
        # The floating tag names T1 here only while the updater runs; it then
        # moves to T3 in the registry, so "kept T2" differs from "fell back".
        self.world["images"]["id-ah1"] = self.ah_image(T1)
        self.world["images"]["id-ah1"]["refs"] = [f"{AH_REPO}:stable"]
        self.save_world()
        status = self.update()
        self.assertEqual(status["agent_host"]["result"], "refreshed")
        self.assertEqual(self.read(self.p(upd.AH_TREE_FILE)), T2 + "\n")
        self.world = self.load_world()
        self.world["images"]["id-ah1"]["refs"] = []
        self.world["remote"]["id-ah3"] = self.ah_image(T3)
        self.world["remote"]["id-ah3"]["refs"] = [f"{AH_REPO}:stable"]
        self.save_world()
        before = len(self.calls())
        proc = self.boot()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.build_tree(), T2)
        boot = [c["argv"] for c in self.calls()[before:] if c["tool"] == "docker"]
        self.assertIn(["create", "--pull", "missing", f"{AH_REPO}:tree-{T2}"], boot)
        self.assertFalse([a for a in boot if f"{AH_REPO}:stable" in a], boot)
        # Control: without the tree file the same boot installs T3.
        os.unlink(self.p(upd.AH_TREE_FILE))
        before = len(self.calls())
        proc = self.boot()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.build_tree(), T3)
        boot = [c["argv"] for c in self.calls()[before:] if c["tool"] == "docker"]
        self.assertIn(["pull", f"{AH_REPO}:stable"], boot)

    def test_a_boot_whose_tree_image_is_gone_falls_back_to_the_floating_tag(self):
        self.world["images"]["id-ah1"] = self.ah_image(T1)
        self.world["images"]["id-ah1"]["refs"] = [f"{AH_REPO}:stable"]
        self.save_world()
        self.write(self.p(upd.AH_TREE_FILE), T3 + "\n")  # no such image anywhere
        self.write(self.p(upd.AH_SETUP), OLD_SETUP_HEAD + upd.setup_script_tail("always"))
        upd_root = {"BURROW_UPDATE_ROOT": self.root}
        with mock.patch.dict(os.environ, upd_root):
            upd.write_agent_host_install()
        proc = self.boot()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.build_tree(), T1)

    def test_a_boot_with_no_routine_has_the_updater_write_it(self):
        # A full-updater render ships no routine file: the setup script has
        # bin/burrow-update write it (--write-agent-host-install).
        self.world["images"]["id-ah1"] = self.ah_image(T1)
        self.world["images"]["id-ah1"]["refs"] = [f"{AH_REPO}:stable"]
        self.save_world()
        os.makedirs(self.p("/opt/burrow/bin"), exist_ok=True)
        launcher = self.p(upd.UPDATER_PATH)
        with open(launcher, "w") as h:
            h.write(f'#!/bin/sh\nexec {sys.executable} -I {UPDATER} "$@"\n')
        os.chmod(launcher, 0o755)
        self.write(self.p(upd.AH_SETUP), OLD_SETUP_HEAD + upd.setup_script_tail("never"))
        self.assertFalse(os.path.exists(self.p(upd.AH_INSTALL)))
        proc = self.boot()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.read(self.p(upd.AH_INSTALL)), upd.AGENT_HOST_INSTALL_SH)
        self.assertEqual(self.build_tree(), T1)
        self.assertEqual(self.calls(["pull"]), [])  # never: a preloaded install

    # -- the setup script rewrite -----------------------------------------------

    def test_rewrite_turns_every_rendered_shape_into_the_current_render(self):
        for preloaded in (False, True):
            with self.subTest(preloaded=preloaded):
                current = render_setup_script(preloaded)
                pull = "never" if preloaded else "always"
                tail = upd.setup_script_tail(pull)
                self.assertTrue(current.endswith(tail))
                head = current[: -len(tail)]
                old = head + (
                    upd._OLD_PULL + upd._OLD_TAIL.format("missing")
                    if not preloaded
                    else upd._OLD_TAIL.format("never")
                )
                self.assertEqual(upd.rewrite_setup_script(old), current)
                self.assertIsNone(upd.rewrite_setup_script(current))  # already current
                # The pre-pull shape (--pull missing alone) is upgraded to pull first.
                if not preloaded:
                    old = head + upd._OLD_TAIL.format("missing")
                    self.assertEqual(upd.rewrite_setup_script(old), current)
        # Anything else is left alone.
        self.assertIsNone(upd.rewrite_setup_script("#!/bin/sh\necho hand edited\n"))
        self.assertIsNone(upd.rewrite_setup_script(None))

    def test_db_safe_lets_a_pull_name_only_the_agent_host_tree_tag(self):
        with mock.patch.object(upd, "_AGENT_HOST_REPO", AH_REPO):
            self.assertTrue(upd.db_safe(["pull", f"{AH_REPO}:tree-{T2}"], REPO))
            for bad in (f"{AH_REPO}:stable", f"{AH_REPO}:tree-abc", f"{AH_REPO}@{D_NEW}"):
                self.assertFalse(upd.db_safe(["pull", bad], REPO), bad)
        self.assertFalse(upd.db_safe(["pull", f"{AH_REPO}:tree-{T2}"], REPO))  # before it is read

    def test_agent_units_do_not_follow_the_host_service(self):
        # Why restarting burrow-agent-host.service leaves agents running: in
        # systemd only PartOf=, BindsTo= or Requires= on a unit propagate its
        # restart or stop, and neither the agent template nor the per-agent
        # drop-in the daemon writes names the host service.
        from burrow_install import agents

        units = os.path.join(REPO_ROOT, "services", "agent-host", "src", "units.ts")
        with open(units, encoding="utf-8") as h:
            units_ts = h.read()
        for text in (agents.AGENT_TEMPLATE_UNIT, units_ts):
            for line in text.splitlines():
                if re.match(r"\s*\"?(PartOf|BindsTo|Requires|Requisite)=", line):
                    self.assertNotIn("burrow-agent-host", line)
        self.assertNotIn("burrow-agent-host.service", agents.AGENT_TEMPLATE_UNIT)
        # Positive control: the host unit's own drop-in does use Requires=.
        self.assertIn("Requires=", agents.host_unit_dropin(droplet_plan()))


def render_setup_script(preloaded):
    from burrow_install import agents

    plan = droplet_plan()
    plan.images_preloaded = preloaded
    return agents.setup_script(plan, f"{AH_REPO}:stable")


def droplet_plan():
    from burrow_install.render import plan as make_plan

    return make_plan(valid(load(DROPLET)))


class AtomicWriteTest(unittest.TestCase):
    def test_a_failed_atomic_write_leaves_no_temp_file(self):
        # A full disk (ENOSPC) injected at each step of the write path, not a
        # real full disk: the target keeps its bytes and no *.tmp.* remains.
        tmp = tempfile.mkdtemp(prefix="burrow-update-atomic-")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        enospc = OSError(errno.ENOSPC, os.strerror(errno.ENOSPC))
        steps = {
            "write": ("write", enospc),
            "short write, then ENOSPC": ("write", [3, enospc]),
            "fsync": ("fsync", enospc),
            "rename": ("replace", enospc),
        }
        for name in ("meta.json", "compose.override.yaml"):
            target = os.path.join(tmp, name)
            with open(target, "w") as h:
                h.write("old\n")
            for step, (func, effect) in steps.items():
                with self.subTest(target=name, step=step):
                    with (
                        mock.patch.object(upd.os, func, side_effect=effect),
                        self.assertRaises(OSError) as caught,
                    ):
                        upd.write_atomic(target, '{"new": "contents"}\n', 0o600)
                    self.assertEqual(caught.exception.errno, errno.ENOSPC)
                    with open(target) as h:
                        self.assertEqual(h.read(), "old\n")
                    self.assertEqual([n for n in os.listdir(tmp) if ".tmp." in n], [])
        # Positive control: the same call without the fault replaces the file.
        upd.write_atomic(os.path.join(tmp, "meta.json"), "new\n", 0o600)
        with open(os.path.join(tmp, "meta.json")) as h:
            self.assertEqual(h.read(), "new\n")
        self.assertEqual(sorted(os.listdir(tmp)), ["compose.override.yaml", "meta.json"])


def at(hour, minute=0, day=12):
    """BURROW_UPDATE_NOW for ``hour:minute`` UTC (run_updater sets TZ=UTC)."""
    return (day - 1) * 86400 + hour * 3600 + minute * 60


AGENT_UNITS = ["burrow-agent@a1.service", "burrow-agent@b2.service"]


class AgentRestartTest(UpdaterCase):
    """Native agents restart once per refreshed agent-host tree, in a quiet window
    (core task 01a27828 stage 3).

    The fixture: core already runs the channel release (every timer run is
    up_to_date), status.json carries agent_host.agents_restart_pending = T2
    as a refresh leaves it, AGENT_RESTART_HOUR is the default 4 (window
    04:00-06:59), and the fake systemctl lists two active agent units.
    """

    def setUp(self):
        super().setUp()
        self.registry.tags = {"core-stable": D_OLD}
        self.world["agent_units"] = list(AGENT_UNITS)
        self.save_world()
        self.seed(agents_restart_pending=T2)

    def seed(self, **agent_host):
        status = json.loads(upd.initial_status("stable", True))
        status["agent_host"] = {"result": "refreshed", "tree": T2, **agent_host}
        self.write(self.p(upd.STATE + "/status.json"), json.dumps(status))

    def agent_restarts(self):
        return [
            c["argv"][1] for c in self.calls()
            if c["tool"] == "systemctl" and c["argv"][:1] == ["restart"]
        ]  # fmt: skip

    def list_calls(self):
        return [
            c for c in self.calls() if c["tool"] == "systemctl" and c["argv"][0] == "list-units"
        ]

    def test_a_timer_run_outside_the_window_restarts_nothing(self):
        # THE TEMPTING WRONG IMPLEMENTATION (ignore the window) fails here.
        for now in (at(13), at(3, 59), at(7), at(23, 30)):
            status = self.run_updater(now=now)
            self.assertEqual(status["last_result"], "up_to_date")
            self.assertEqual(status["agent_host"]["agents_restart_pending"], T2, now)
        self.assertEqual(self.agent_restarts(), [])
        self.assertEqual(self.list_calls(), [])

    def test_in_the_window_each_active_unit_restarts_exactly_once(self):
        status = self.run_updater(now=at(5, 10))
        self.assertEqual(status["last_result"], "up_to_date")  # core's result untouched
        self.assertEqual(self.agent_restarts(), AGENT_UNITS)
        self.assertEqual(
            self.list_calls()[0]["argv"],
            ["list-units", "burrow-agent@*.service", "--state=active", "--plain", "--no-legend"],
        )
        ah = status["agent_host"]
        self.assertIsNone(ah["agents_restart_pending"])
        self.assertEqual(ah["agents_restarted_tree"], T2)
        self.assertEqual(ah["agents_restarted"], 2)
        self.assertEqual(ah["agents_restarted_at"], upd.iso(at(5, 10)))
        self.assertEqual(ah["agents_restart_failed"], [])
        # The next in-window run, and the one after the window opened again: nothing.
        self.run_updater(now=at(6, 10))
        self.run_updater(now=at(4, 5, day=13))
        self.assertEqual(self.agent_restarts(), AGENT_UNITS)
        self.assertEqual(len(self.list_calls()), 1)

    def test_the_same_tree_pending_again_restarts_nothing(self):
        self.seed(agents_restart_pending=T2, agents_restarted_tree=T2)
        status = self.run_updater(now=at(5))
        self.assertIsNone(status["agent_host"]["agents_restart_pending"])
        self.assertEqual(self.agent_restarts(), [])
        self.assertEqual(self.list_calls(), [])
        self.seed(agents_restart_pending=T3, agents_restarted_tree=T2)  # a new tree does
        self.assertEqual(self.run_updater(now=at(5))["agent_host"]["agents_restarted_tree"], T3)
        self.assertEqual(self.agent_restarts(), AGENT_UNITS)

    def test_a_live_meeting_defers_the_restart_and_keeps_pending(self):
        for answer in ([0, "1"], [2, ""]):  # live, and unknowable
            with self.subTest(answer=answer):
                self.world = self.load_world()
                self.world["psql"] = [answer]
                self.save_world()
                status = self.run_updater(now=at(4, 20))
                self.assertEqual(status["last_result"], "up_to_date")
                self.assertIsNone(status["deferred_since"])
                self.assertEqual(status["agent_host"]["agents_restart_pending"], T2)
                self.assertEqual(self.agent_restarts(), [])
                self.assertEqual(self.list_calls(), [])
        self.world = self.load_world()
        self.world["psql"] = [[0, "0"]]
        self.save_world()
        self.run_updater(now=at(5, 10))
        self.assertEqual(self.agent_restarts(), AGENT_UNITS)

    def test_one_failed_unit_does_not_stop_the_others(self):
        units = ["burrow-agent@a1.service", "burrow-agent@b2.service", "burrow-agent@c3.service"]
        self.world.update(agent_units=units, restart_fails=[units[0]])
        self.save_world()
        ah = self.run_updater(now=at(5))["agent_host"]
        self.assertEqual(self.agent_restarts(), units)
        self.assertEqual(ah["agents_restart_failed"], [units[0]])
        self.assertEqual(ah["agents_restarted"], 2)
        self.assertIsNone(ah["agents_restart_pending"])  # the list was read

    def test_an_unreadable_unit_list_keeps_pending(self):
        self.world["list_fails"] = True
        self.save_world()
        ah = self.run_updater(now=at(5))["agent_host"]
        self.assertEqual(ah["agents_restart_pending"], T2)
        self.assertIn("Failed to connect", ah["agents_restart_error"])
        self.assertEqual(self.agent_restarts(), [])
        self.world = self.load_world()
        self.world["list_fails"] = False
        self.save_world()
        ah = self.run_updater(now=at(5, 30))["agent_host"]
        self.assertIsNone(ah["agents_restart_error"])
        self.assertEqual(self.agent_restarts(), AGENT_UNITS)

    def test_nothing_pending_makes_no_list_call(self):
        for agent_host in ({"agents_restart_pending": None}, None):
            with self.subTest(agent_host=agent_host):
                if agent_host is None:
                    self.write(
                        self.p(upd.STATE + "/status.json"), upd.initial_status("stable", True)
                    )
                else:
                    self.seed(**agent_host)
                status = self.run_updater(now=at(5))
                self.assertEqual(status["last_result"], "up_to_date")
                self.assertEqual(self.list_calls(), [])
                self.assertEqual(self.agent_restarts(), [])
                self.assertEqual(status.get("agent_host") is None, agent_host is None)

    def test_update_now_never_restarts_agents(self):
        for now in (at(5), at(13)):  # inside, and outside, the window
            self.request("update", request_id=f"r{now}")
            status = self.run_updater(mode="path", now=now)
            self.assertEqual(status["last_request"]["request_id"], f"r{now}")
            self.assertEqual(status["agent_host"]["agents_restart_pending"], T2)
        self.assertEqual(self.agent_restarts(), [])
        self.assertEqual(self.list_calls(), [])

    def test_agents_restart_after_a_core_switch_in_the_window(self):
        self.registry.tags = {"core-stable": D_NEW}
        status = self.run_updater(now=at(4, 1))
        self.assertEqual(status["last_result"], "ok")
        self.assertEqual(len(self.compose_ups()), 1)
        self.assertEqual(self.agent_restarts(), AGENT_UNITS)

    def test_agent_restart_hour_moves_and_wraps_the_window(self):
        self.write_env(env_text() + "AGENT_RESTART_HOUR=23\n")
        for now, restarts in ((at(22, 59), 0), (at(2), 0), (at(1, 59), 2)):
            with self.subTest(now=now):
                self.seed(agents_restart_pending=T2)
                self.run_updater(now=now)
                self.assertEqual(len(self.agent_restarts()), restarts)

    def test_agent_restart_hour_out_of_range_is_a_config_error(self):
        def load(value):
            self.write_env(env_text() + f"AGENT_RESTART_HOUR={value}\n")
            with mock.patch.dict(os.environ, {"BURROW_UPDATE_ROOT": self.root}):
                return upd.load_config()["restart_hour"]

        for value in ("24", "-1", "x", "4.5", "007"):
            with self.subTest(value=value), self.assertRaises(upd.ConfigError):
                load(value)
        self.assertEqual([load(v) for v in ("0", "23", "04", "")], [0, 23, 4, 4])
        self.write_env(env_text())
        with mock.patch.dict(os.environ, {"BURROW_UPDATE_ROOT": self.root}):
            self.assertEqual(upd.load_config()["restart_hour"], 4)  # absent: the default
        self.write_env(env_text() + "AGENT_RESTART_HOUR=24\n")
        proc = subprocess.run(
            [sys.executable, "-I", UPDATER, "--self-test"],
            env={"PATH": os.environ.get("PATH", ""), "BURROW_UPDATE_ROOT": self.root},
            capture_output=True, text=True, timeout=60, check=False,
        )  # fmt: skip
        self.assertEqual(proc.returncode, 2, proc.stderr)
        self.assertIn("AGENT_RESTART_HOUR", proc.stderr)


SETUP_UNIT_TEXT = "[Service]\nType=oneshot\nRemainAfterExit=yes\n"


class SetupHealTest(UpdaterCase):
    """A failed boot setup is healed by the hourly timer run (core task 01a27d6c stage 2).

    The fixture: core already runs the channel release (every timer run is
    up_to_date) and AH_SETUP_UNIT exists, as on a full_machine install whose
    units predate the setup timer. The fake systemctl answers ``show`` from
    world["units"].
    """

    def setUp(self):
        super().setUp()
        self.registry.tags = {"core-stable": D_OLD}
        self.write(self.p(upd.AH_SETUP_UNIT), SETUP_UNIT_TEXT)
        self.units(setup="failed", host="inactive")

    def units(self, setup, host, host_file="enabled"):
        self.world["units"] = {
            upd.AH_SETUP_SERVICE: {"ActiveState": setup, "UnitFileState": "enabled"},
            upd.AH_SERVICE: {"ActiveState": host, "UnitFileState": host_file},
        }
        self.save_world()

    def heal_calls(self):
        """systemctl calls naming the setup or host unit, in order."""
        names = (upd.AH_SETUP_SERVICE, upd.AH_SERVICE)
        return [
            c["argv"] for c in self.calls()
            if c["tool"] == "systemctl" and c["argv"][-1] in names
        ]  # fmt: skip

    def starts(self):
        return [a for a in self.heal_calls() if a[0] in ("start", "restart")]

    def show(self, unit):
        return ["show", "-p", "ActiveState", "-p", "UnitFileState", unit]

    def assert_never_blocks(self):
        for argv in self.starts():
            self.assertIn("--no-block", argv)

    def test_a_failed_setup_is_reset_then_started_without_blocking(self):
        status = self.run_updater()
        self.assertEqual(status["last_result"], "up_to_date")
        self.assertEqual(
            self.heal_calls(),
            [
                self.show(upd.AH_SETUP_SERVICE),
                self.show(upd.AH_SERVICE),
                ["reset-failed", upd.AH_SETUP_SERVICE],
                ["start", "--no-block", upd.AH_SETUP_SERVICE],
            ],
        )
        self.assert_never_blocks()
        self.assertEqual(status["agent_host"]["setup_heal"], "setup_restarted")
        self.assertIsNone(status["agent_host"]["setup_heal_error"])
        # The heal runs before the prune (run's finally).
        tools = [(c["tool"], c["argv"][:2]) for c in self.calls()]
        heal = tools.index(("systemctl", ["start", "--no-block"]))
        prune = tools.index(("docker", ["image", "ls"]))
        self.assertLess(heal, prune)

    def test_b_active_setup_with_an_enabled_inactive_host_starts_the_host(self):
        self.units(setup="active", host="inactive")
        status = self.run_updater()
        self.assertEqual(self.starts(), [["start", "--no-block", upd.AH_SERVICE]])
        self.assertEqual([a for a in self.heal_calls() if a[0] == "reset-failed"], [])
        self.assertEqual(status["agent_host"]["setup_heal"], "host_started")

    def test_c_active_setup_and_active_host_start_nothing(self):
        self.units(setup="active", host="active")
        status = self.run_updater()
        self.assertEqual(
            self.heal_calls(), [self.show(upd.AH_SETUP_SERVICE), self.show(upd.AH_SERVICE)]
        )
        self.assertEqual(status["agent_host"]["setup_heal"], "ok")

    def test_c_a_setup_still_running_or_skipped_is_left_alone(self):
        for setup in ("activating", "inactive"):
            with self.subTest(setup=setup):
                self.units(setup=setup, host="inactive")
                status = self.run_updater()
                self.assertEqual(self.starts(), [])
                self.assertEqual(status["agent_host"]["setup_heal"], "ok")

    def test_d_a_disabled_host_is_not_started(self):
        for host_file in ("disabled", "masked"):
            with self.subTest(host_file=host_file):
                self.units(setup="active", host="inactive", host_file=host_file)
                status = self.run_updater()
                self.assertEqual(self.starts(), [])
                self.assertEqual(status["agent_host"]["setup_heal"], "ok")

    def test_e_no_setup_unit_means_no_systemctl_call(self):
        # contained and off installs: no setup unit file.
        os.remove(self.p(upd.AH_SETUP_UNIT))
        status = self.run_updater()
        self.assertEqual(status["last_result"], "up_to_date")
        self.assertEqual(self.heal_calls(), [])
        self.assertNotIn("setup_heal", status.get("agent_host") or {})

    def test_f_a_path_run_does_not_heal(self):
        self.request("check")
        self.run_updater(mode="path")
        self.assertTrue(self.calls(["inspect", "--format"]))  # positive control: it ran
        self.assertEqual(self.heal_calls(), [])

    def test_g_heal_runs_when_run_once_raises_and_on_the_pinned_channel(self):
        # run_once raises Refused: the running image is in a rollback repo whose
        # name db_safe reads as the database's (PruneTest's recipe), on a forward.
        self.registry.tags = {"core-stable": D_NEW}
        legacy = "registry.example.test/acme/pgvector-legacy"
        self.world["images"]["id-old"]["refs"] = [f"{legacy}@{D_OLD}"]
        self.save_world()
        self.write_env(env_text(rollback=legacy))
        status = self.run_updater(rc=1)
        self.assertEqual(status["error"], "database_untouchable")
        self.assertEqual(self.starts(), [["start", "--no-block", upd.AH_SETUP_SERVICE]])
        self.assertEqual(status["agent_host"]["setup_heal"], "setup_restarted")

        os.remove(self.log_path)
        self.world["images"]["id-old"]["refs"] = [OLD]
        self.save_world()
        self.write_env(env_text(channel="pinned"))
        status = self.run_updater()
        self.assertEqual(status["last_result"], "pinned")
        self.assertEqual(self.starts(), [["start", "--no-block", upd.AH_SETUP_SERVICE]])

    def test_h_a_systemctl_error_is_recorded_never_raised(self):
        for verb in ("show", "reset-failed", "start"):
            with self.subTest(verb=verb):
                self.world["systemctl_fails"] = [verb]
                self.save_world()
                status = self.run_updater()
                self.assertEqual(status["last_result"], "up_to_date")
                self.assertEqual(status["agent_host"]["setup_heal"], "failed")
                self.assertIn(verb, status["agent_host"]["setup_heal_error"])
                self.assertIn("Failed to connect to bus", status["agent_host"]["setup_heal_error"])
                self.assertIn("last_prune", status)  # the prune still ran
        self.world["systemctl_fails"] = []
        self.save_world()
        status = self.run_updater()
        self.assertEqual(status["agent_host"]["setup_heal"], "setup_restarted")
        self.assertIsNone(status["agent_host"]["setup_heal_error"])  # cleared on success


class ScriptHygieneTest(unittest.TestCase):
    def test_stdlib_only(self):
        with open(UPDATER, encoding="utf-8") as h:
            source = h.read()
        imports = set(re.findall(r"^(?:import|from) ([a-z_.]+)", source, re.MULTILINE))
        allowed = {
            "argparse", "fcntl", "hashlib", "json", "os", "platform", "re", "shutil", "stat",
            "subprocess", "sys", "time", "urllib.error", "urllib.parse", "urllib.request",
        }  # fmt: skip
        self.assertEqual(imports - allowed, set())

    def test_every_result_is_named(self):
        self.assertEqual(len(upd.RESULTS), 15)
        with open(UPDATER, encoding="utf-8") as h:
            used = set(re.findall(r'self\.result\("([a-z_]+)"', h.read()))
        self.assertTrue(used <= set(upd.RESULTS), used - set(upd.RESULTS))

    def test_gz_b64_roundtrip(self):
        text = "hello\nworld\n"
        self.assertEqual(gzip.decompress(base64.b64decode(templates.gzip_b64(text))).decode(), text)
        self.assertEqual(templates.gzip_b64(text), templates.gzip_b64(text))


if __name__ == "__main__":
    unittest.main()
