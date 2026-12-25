"""deployment/release/release_tags.py, scripts/retry-download.sh and the retries
in the agent host's install-tools.sh (task 01a2accc).

The script runs for real, in a subprocess, against a registry on 127.0.0.1
that lives in this file, a real git repository, and a stand-in for `docker
buildx imagetools create`. No real tag, no docker, no network.
"""

import hashlib
import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPT = os.path.join(REPO, "deployment", "release", "release_tags.py")
RETRY = os.path.join(REPO, "scripts", "retry-download.sh")
INSTALL_TOOLS = os.path.join(REPO, "services", "agent-host", "packaging", "install-tools.sh")
CI = os.path.join(REPO, ".github", "workflows", "ci.yml")
DOCKERFILES = [
    os.path.join(REPO, "apps", app, "Dockerfile") for app in ("platform", "burrow_release")
]
INDEX = "application/vnd.oci.image.index.v1+json"
MOVED = [  # literal, not read from the script
    "burrow-agent-host:latest",
    "suite-agent-host:latest",
    "core:core",
    "core:core-edge",
    "core:play",
    "core:play-edge",
    "core:latest",
]
NEEDS = [
    "test",
    "test-with-play",
    "test-with-social-checks",
    "test-with-social-shard",
    "test-with-social",
    "test-with-goals",
    "build-and-push",
    "publish-manifest",
    "build-and-push-play",
    "tag-play",
    "build-and-push-agent-host",
]

# Whatever must be green before any tag says "tested".
TESTS = {"test", "test-with-play", "test-with-social", "test-with-goals"}

IMAGETOOLS = r"""
import sys, urllib.request
_, create, t, dst, src = sys.argv
assert (create, t) == ("create", "-t")
def url(ref):
    host, owner, rest = ref.split("/", 2)
    name, _, tag = rest.partition("@") if "@" in rest else rest.partition(":")
    return f"http://{host}/v2/{owner}/{name}/manifests/{tag}"
try:
    body = urllib.request.urlopen(url(src)).read()
    urllib.request.urlopen(urllib.request.Request(url(dst), data=body, method="PUT"))
except OSError as err:
    sys.exit(f"ERROR: {err}")
"""


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def fixed(sha):
    """The agent host's own fixed tags for a commit, set before anything moves."""
    return [f"burrow-agent-host:{sha}", f"suite-agent-host:{sha}"]


def sha256(body):
    return "sha256:" + hashlib.sha256(body).hexdigest()


class FakeRegistry:
    def __init__(self):
        self.blobs, self.tags = {}, {}  # digest -> bytes, "name:tag" -> digest
        self.puts = []  # every tag write that succeeded, in order
        self.put_faults, self.get_faults = {}, {}  # "name:tag" -> [status, ...]
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def answer(self, code, body=b"", digest=None):
                self.send_response(code)
                if digest:
                    self.send_header("Docker-Content-Digest", digest)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def ref(self):
                _, _, _owner, name, _kind, what = self.path.split("/")
                return name, what

            def do_GET(self):
                name, what = self.ref()
                key = f"{name}:{what}"
                if fake.get_faults.get(key):
                    return self.answer(fake.get_faults[key].pop(0))
                digest = what if what.startswith("sha256:") else fake.tags.get(key)
                if digest not in fake.blobs:
                    return self.answer(404)
                self.answer(200, fake.blobs[digest], digest)

            def do_PUT(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                key = ":".join(self.ref())
                if fake.put_faults.get(key):
                    return self.answer(fake.put_faults[key].pop(0))
                fake.tags[key] = fake.store(body)
                fake.puts.append(key)
                self.answer(201)

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.images = f"127.0.0.1:{self.server.server_address[1]}/acme"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def store(self, body):
        self.blobs[sha256(body)] = body
        return sha256(body)

    def image(self, labels, packages="2026-12-25T14:10:16.123456789Z"):
        """An index with one image and an attestation, as buildx pushes it."""
        history = [
            {"created": "2026-11-01T00:00:00Z", "created_by": "# debian.sh"},
            {"created": packages, "created_by": "RUN apt-get update && apt-get install -y tmux"},
            {"created": "2027-06-01T00:00:00Z", "created_by": "COPY src ./src"},
        ]
        config = self.store(json.dumps({"config": {"Labels": labels}, "history": history}).encode())
        manifest = self.store(json.dumps({"config": {"digest": config}}).encode())
        index = {
            "mediaType": INDEX,
            "manifests": [
                {"digest": "sha256:" + "0" * 64, "platform": {"os": "unknown"}},
                {"digest": manifest, "platform": {"os": "linux", "architecture": "amd64"}},
            ],
        }
        return self.store(json.dumps(index).encode())


@unittest.skipIf(shutil.which("git") is None and not os.environ.get("CI"), "needs git")
class ReleaseTagsTest(unittest.TestCase):
    def setUp(self):
        self.registry = FakeRegistry()
        self.addCleanup(self.registry.close)
        self.dir = tempfile.mkdtemp(prefix="release-tags-")
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.tool = os.path.join(self.dir, "imagetools.py")
        with open(self.tool, "w", encoding="utf-8") as handle:
            handle.write(IMAGETOOLS)
        self.repo = os.path.join(self.dir, "repo")
        self.git("init", "-q", "-b", "main", self.repo, cwd=self.dir)
        self.a, self.b, self.c = (self.commit(n) for n in "abc")
        self.host_image = {}  # commit -> what its agent-host job chose
        self.packages = os.path.join(self.dir, "packages.txt")
        self.by_hand("2026-12-21T00:00Z")
        self.now = "2026-12-25T18:00Z"

    def by_hand(self, moment):
        with open(self.packages, "w", encoding="utf-8") as handle:
            handle.write(f"# why\n{moment}\n")

    def git(self, *args, cwd=None):
        base = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        return subprocess.run(
            [*base, *args], cwd=cwd or self.repo, check=True, capture_output=True, text=True
        ).stdout.strip()

    def commit(self, name):
        self.git("commit", "-q", "--allow-empty", "-m", name)
        return self.git("rev-parse", "HEAD")

    def tree(self, name):
        return hashlib.sha1(name.encode()).hexdigest()

    def publish_core(self, sha, tree, flavours=("core", "play"), revision=None):
        self.host_image[sha] = f"tree-{self.tree(tree)}"
        for flavour in flavours:
            self.registry.tags[f"core:{flavour}-{sha}"] = self.registry.image(
                {
                    "org.opencontainers.image.revision": revision or sha,
                    "burrow.agent-host.tree": self.tree(tree),
                    "flavour": flavour,
                }
            )

    def publish_host(self, tree):
        digest = self.registry.image({"tree": self.tree(tree)})
        self.registry.tags[f"burrow-agent-host:tree-{self.tree(tree)}"] = digest
        return digest

    def release(self, sha, tree):
        """Everything a green build leaves behind before the tags move."""
        self.publish_core(sha, tree)
        self.publish_host(tree)

    def run_script(self, *args, needs=None, cwd=None):
        needs = {n: {"result": "success", "outputs": {}} for n in NEEDS} | (needs or {})
        env = os.environ | {
            "RELEASE_IMAGES": self.registry.images,
            "RELEASE_IMAGETOOLS": f"{sys.executable} {self.tool}",
            "RELEASE_BACKOFF": "0.01",
            "NEEDS_JSON": json.dumps(needs),
            "RELEASE_NOW": self.now,
            "RELEASE_PACKAGES_FILE": self.packages,
        }
        proc = subprocess.run(
            [sys.executable, SCRIPT, *args],
            cwd=cwd or self.repo, env=env, capture_output=True, text=True, timeout=60,
        )  # fmt: skip
        self.out, self.err = proc.stdout, proc.stderr
        return proc.returncode

    def move(self, sha, needs=None, **kwargs):
        self.registry.puts.clear()
        host = {"result": "success", "outputs": {"agent_host_tag": self.host_image.get(sha, "")}}
        return self.run_script(
            "move", sha, needs={"build-and-push-agent-host": host} | (needs or {}), **kwargs
        )

    def host_needed(self, tree):
        """The script's answer for a tree, as {name: value}."""
        self.assertEqual(self.run_script("agent-host-needed", self.tree(tree)), 0, self.err)
        return dict(line.split("=", 1) for line in self.out.splitlines())

    def moving(self):
        return {tag: self.registry.tags.get(tag) for tag in MOVED}

    def assert_released(self, sha, tree):
        tags = self.registry.tags
        host = tags[f"burrow-agent-host:tree-{self.tree(tree)}"]
        core, play = tags[f"core:core-{sha}"], tags[f"core:play-{sha}"]
        self.assertEqual(list(self.moving().values()), [host, host, core, core, play, play, play])

    # --- the order, and what moves ---------------------------------------------

    def test_every_moving_tag_moves_and_latest_is_the_last(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.assertEqual(self.registry.puts, fixed(self.a) + MOVED)
        self.assert_released(self.a, "one")

    def test_the_tags_the_updaters_follow_move_only_here_and_only_after_everything(self):
        # Installs' updaters follow core-edge and play-edge.
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.release(self.b, "two")
        failed = {"build-and-push-agent-host": {"result": "failure"}}
        self.assertEqual(self.move(self.b, needs=failed), 1)
        for flavour in ("core", "play"):
            with self.subTest(tag=f"{flavour}-edge"):
                self.assertEqual(
                    self.registry.tags[f"core:{flavour}-edge"],
                    self.registry.tags[f"core:{flavour}-{self.a}"],
                )
        self.assertEqual(self.move(self.b), 0, self.err)
        for flavour in ("core", "play"):
            with self.subTest(tag=f"{flavour}-edge"):
                self.assertEqual(
                    self.registry.tags[f"core:{flavour}-edge"],
                    self.registry.tags[f"core:{flavour}-{self.b}"],
                )

    def test_the_old_agent_host_name_moves_along(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.release(self.b, "two")
        self.assertEqual(self.move(self.b), 0, self.err)
        host = self.registry.tags[f"burrow-agent-host:tree-{self.tree('two')}"]
        self.assertEqual(self.registry.tags["suite-agent-host:latest"], host)

    def test_an_unchanged_agent_host_is_not_pushed_again(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.publish_core(self.b, "one")
        self.assertEqual(self.host_needed("one")["needed"], "false")
        self.assertEqual(self.move(self.b), 0, self.err)
        self.assertEqual(self.registry.puts, fixed(self.b) + MOVED[2:])
        self.assert_released(self.b, "one")

    def test_a_revert_points_latest_at_the_older_image_without_a_build(self):
        for sha, tree in ((self.a, "one"), (self.b, "two")):
            self.release(sha, tree)
            self.assertEqual(self.move(sha), 0, self.err)
        self.publish_core(self.c, "one")
        self.assertEqual(self.host_needed("one")["needed"], "false")
        self.assertEqual(self.move(self.c), 0, self.err)
        self.assert_released(self.c, "one")

    # --- the incident ----------------------------------------------------------

    def test_a_failed_agent_host_build_moves_nothing_and_the_next_push_repairs_it(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        before = self.moving()

        self.publish_core(self.b, "two")  # its agent-host build failed
        failed = {"build-and-push-agent-host": {"result": "failure"}}
        self.assertEqual(self.move(self.b, needs=failed), 1)
        self.assertEqual(self.moving(), before)
        self.assertIn("::error", self.err)
        self.assertIn("no release tag moved", self.err)
        self.assertIn("build-and-push-agent-host (failure)", self.err)

        # The next push does not touch the agent host: same tree, still missing.
        self.assertEqual(self.host_needed("two")["needed"], "true")
        self.release(self.c, "two")
        self.assertEqual(self.move(self.c), 0, self.err)
        self.assert_released(self.c, "two")

    def test_the_named_agent_host_must_exist_even_if_every_job_was_green(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        before = self.moving()
        self.publish_core(self.b, "two")
        self.assertEqual(self.move(self.b), 1)
        self.assertEqual(self.moving(), before)
        self.assertIn(
            f"tree-{self.tree('two')}, which this release names, does not exist", self.err
        )

    def test_a_missing_or_foreign_core_image_moves_nothing(self):
        self.publish_host("one")
        self.publish_core(self.a, "one", flavours=("core",))
        self.assertEqual(self.move(self.a), 1)
        self.assertIn(f"core:play-{self.a} does not exist", self.err)
        self.publish_core(self.a, "one", flavours=("play",), revision=self.b)
        self.assertEqual(self.move(self.a), 1)
        self.assertIn(f"was built from {self.b}", self.err)
        self.assertEqual(self.registry.puts, [])

    def test_the_failed_job_is_named_before_the_ones_it_skipped(self):
        needs = {
            "test": {"result": "failure"},
            "build-and-push": {"result": "skipped"},
            "publish-manifest": {"result": "skipped"},
        }
        self.assertEqual(self.move(self.a, needs=needs), 1)
        self.assertIn("not finished: test (failure).", self.err)

    def test_a_red_test_sets_no_tag_at_all(self):
        # Every image is there, the builds ran beside the tests.
        self.release(self.a, "one")
        before = dict(self.registry.tags)
        for job in ("test", "test-with-social-shard", "test-with-social-checks"):
            with self.subTest(red=job):
                self.assertEqual(self.move(self.a, needs={job: {"result": "failure"}}), 1)
                self.assertEqual(self.registry.tags, before)
                self.assertIn(f"{job} (failure)", self.err)

    # --- only forward ------------------------------------------------------------

    def test_an_older_run_that_ends_late_moves_nothing_back(self):
        self.release(self.a, "one")
        self.release(self.b, "two")
        self.assertEqual(self.move(self.b), 0, self.err)
        self.assertEqual(self.move(self.a), 0, self.err)
        self.assertEqual(self.registry.puts, fixed(self.a))
        self.assert_released(self.b, "two")
        self.assertIn("a newer commit's release is already out", self.err)

    def test_a_commit_git_cannot_find_is_red_and_moves_nothing(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.release(self.c, "two")
        before = self.moving()
        shallow = os.path.join(self.dir, "shallow")
        self.git("clone", "-q", "--depth", "1", f"file://{self.repo}", shallow, cwd=self.dir)
        self.assertEqual(self.move(self.c, cwd=shallow), 1)
        self.assertEqual(self.moving(), before)
        self.assertIn(f"commit {self.a} is not in this checkout's history", self.err)
        # The control: with the whole history the same move is fine.
        self.assertEqual(self.move(self.c), 0, self.err)

    def test_a_commit_on_another_line_is_red_and_moves_nothing(self):
        self.git("checkout", "-q", "-b", "side", self.a)
        side = self.commit("side")
        self.release(side, "one")
        self.assertEqual(self.move(side), 0, self.err)
        before = self.moving()
        self.release(self.c, "one")
        self.assertEqual(self.move(self.c), 1)
        self.assertEqual(self.moving(), before)
        self.assertIn("is on another line than", self.err)

    def test_one_tag_that_cannot_be_judged_keeps_all_of_them(self):
        # latest is judged last: nothing may have moved by then.
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.registry.tags["core:latest"] = self.registry.image({})
        before = self.moving()
        self.release(self.b, "two")
        self.assertEqual(self.move(self.b), 1)
        self.assertEqual(self.moving(), before)

    # --- breaking off halfway ------------------------------------------------------

    def test_a_move_that_fails_is_tried_again(self):
        self.release(self.a, "one")
        self.registry.put_faults["core:play-edge"] = [503, 503]
        self.assertEqual(self.move(self.a), 0, self.err)
        self.assertEqual(self.registry.puts, fixed(self.a) + MOVED)
        self.assertEqual(self.err.count("trying again"), 2)

    def test_after_breaking_off_halfway_the_same_job_finishes_the_rest(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.release(self.b, "two")
        self.registry.put_faults["core:core-edge"] = [503] * 5
        self.assertEqual(self.move(self.b), 1)
        self.assertEqual(self.registry.puts, fixed(self.b) + MOVED[:3])
        self.assertIn("Moved: " + ", ".join(fixed(self.b) + MOVED[:3]), self.err)
        self.assertIn("Not moved: " + ", ".join(MOVED[3:]), self.err)
        self.assertIn("Run this job again", self.err)
        # The tags that already carry this commit are done, not an error.
        self.assertEqual(self.move(self.b), 0, self.err)
        self.assertEqual(self.registry.puts, MOVED[3:])
        self.assert_released(self.b, "two")
        # And once more: nothing left.
        self.assertEqual(self.move(self.b), 0, self.err)
        self.assertEqual(self.registry.puts, [])

    def test_the_next_commit_finishes_a_half_moved_release(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        self.release(self.b, "two")
        self.registry.put_faults["core:play"] = [503] * 5
        self.assertEqual(self.move(self.b), 1)
        self.publish_core(self.c, "two")
        self.assertEqual(self.move(self.c), 0, self.err)
        self.assert_released(self.c, "two")

    # --- "is it missing?" ------------------------------------------------------------

    def test_a_registry_that_does_not_answer_is_not_a_missing_image(self):
        ref = f"burrow-agent-host:tree-{self.tree('one')}"
        for faults, code, out in (
            ([503, 503], 0, "needed=true"),  # answered in the end: 404
            ([503] * 5, 1, ""),
            ([403], 1, ""),
        ):
            with self.subTest(faults=faults):
                self.registry.get_faults[ref] = list(faults)
                self.assertEqual(self.run_script("agent-host-needed", self.tree("one")), code)
                self.assertEqual(self.out.split("\n")[0], out)

    def test_an_image_published_meanwhile_by_another_run_stays(self):
        mine = self.registry.image({"built": "by this run"})
        args = ("agent-host-tag", f"tree-{self.tree('one')}", mine, "2026-12-21T00:00Z")
        self.assertEqual(self.run_script(*args), 0, self.err)
        tree_tag = f"burrow-agent-host:tree-{self.tree('one')}"
        self.assertEqual(self.registry.puts, [tree_tag])
        theirs = self.publish_host("one")
        self.registry.puts.clear()
        self.assertEqual(self.run_script(*args), 0, self.err)
        self.assertEqual(self.registry.puts, [])
        self.assertEqual(self.registry.tags[tree_tag], theirs)

    # --- the agent host's packages, every two weeks ------------------------------------

    def test_a_new_moment_gives_a_new_image_with_the_same_fingerprint(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        first = self.registry.tags[f"burrow-agent-host:tree-{self.tree('one')}"]
        self.assertEqual(self.host_needed("one")["needed"], "false")

        self.by_hand("2026-12-25T17:30Z")  # an urgent update; services/agent-host is untouched
        answer = self.host_needed("one")
        tag = f"tree-{self.tree('one')}-20261225T1730"
        self.assertEqual(
            answer,
            {"needed": "true", "image": tag, "since": "2026-12-25T17:30Z", "no_cache": "true"},
        )
        fresh = self.registry.image({"tree": self.tree("one")}, "2026-12-25T18:01:00Z")
        self.assertEqual(
            self.run_script("agent-host-tag", tag, fresh, answer["since"]), 0, self.err
        )

        # The next release names the same tree. Installs that run the image get
        # the new one; the tag the others load stays where it was.
        self.publish_core(self.b, "one")
        self.host_image[self.b] = tag
        self.assertEqual(self.move(self.b), 0, self.err)
        self.assertEqual(self.registry.puts, fixed(self.b) + MOVED)
        tags = self.registry.tags
        self.assertEqual(tags["burrow-agent-host:latest"], fresh)
        self.assertEqual(tags["suite-agent-host:latest"], fresh)
        self.assertEqual(tags[f"burrow-agent-host:tree-{self.tree('one')}"], first)
        # And that was it: the image is there now.
        self.assertEqual(self.host_needed("one"), answer | {"needed": "false", "no_cache": "false"})

    def test_the_packages_are_renewed_every_two_weeks_from_a_monday(self):
        self.publish_host("one")  # packages from Friday, 25 December
        tag = f"tree-{self.tree('one')}"
        for now, needed, image in (
            ("2026-12-28T12:00Z", "false", tag),
            ("2027-01-03T23:59Z", "false", tag),
            ("2027-01-04T00:00Z", "true", f"{tag}-20270104T0000"),
            ("2027-01-17T12:00Z", "true", f"{tag}-20270104T0000"),
            ("2027-01-18T00:00Z", "true", f"{tag}-20270118T0000"),
        ):
            with self.subTest(now=now):
                self.now = now
                answer = self.host_needed("one")
                self.assertEqual((answer["needed"], answer["image"]), (needed, image))

    def test_a_new_tree_takes_the_last_images_layers_unless_they_are_too_old(self):
        self.release(self.a, "one")
        self.assertEqual(self.move(self.a), 0, self.err)
        answer = self.host_needed("two")
        self.assertEqual(
            (answer["image"], answer["no_cache"]), (f"tree-{self.tree('two')}", "false")
        )
        self.now = "2027-01-04T00:00Z"
        answer = self.host_needed("two")
        self.assertEqual(
            (answer["image"], answer["no_cache"]), (f"tree-{self.tree('two')}", "true")
        )

    def test_an_image_with_old_packages_gets_no_tag(self):
        old = self.registry.image({}, "2026-12-20T23:59:59Z")
        args = (f"tree-{self.tree('one')}", old, "2026-12-21T00:00Z")
        self.assertEqual(self.run_script("agent-host-tag", *args), 1)
        self.assertEqual(self.registry.puts, [])
        silent = self.registry.image({}, None)
        self.assertEqual(self.run_script("agent-host-tag", args[0], silent, args[2]), 1)
        self.assertIn("does not say when its packages were installed", self.err)

    def test_a_moment_to_come_or_garbage_is_red(self):
        for moment in (
            "2026-12-25T18:01Z",
            "2026-12-25",
            "",
            "2026-12-21T00:00Z\n2026-12-22T00:00Z",
        ):
            with self.subTest(moment=moment):
                self.by_hand(moment)
                self.assertEqual(self.run_script("agent-host-needed", self.tree("one")), 1)
                self.assertEqual(self.out, "")

    def test_an_image_of_another_tree_moves_nothing(self):
        self.release(self.a, "one")
        self.publish_host("two")
        for image in (f"tree-{self.tree('two')}", "latest", ""):
            with self.subTest(image=image):
                self.host_image[self.a] = image
                self.assertEqual(self.move(self.a), 1)
                self.assertEqual(self.registry.puts, [])

    def test_the_moment_stands_outside_the_agent_host(self):
        path = os.path.join(REPO, "deployment", "release", "agent-host-packages.txt")
        self.assertRegex(read(path), r"(?m)^[0-9-]{10}T[0-9:]{5}Z$")
        for folder, _, files in os.walk(os.path.join(REPO, "services", "agent-host")):
            if "node_modules" not in folder:
                self.assertNotIn("agent-host-packages.txt", files)


class WorkflowTest(unittest.TestCase):
    """What only ci.yml can hold; read as text."""

    def setUp(self):
        self.ci = "\n".join(
            line for line in read(CI).splitlines() if not line.lstrip().startswith("#")
        )
        self.job = re.split(
            r"^  [a-z]", self.ci.split("\n  release-tags:\n", 1)[1], maxsplit=1, flags=re.M
        )[0]

    def test_one_move_at_a_time_and_no_waiting_one_is_cancelled(self):
        self.assertIn(
            "    concurrency:\n"
            "      group: release-tags\n"
            "      cancel-in-progress: false\n"
            "      queue: max\n",
            self.job,
        )

    def test_it_has_the_whole_history_and_needs_every_image(self):
        self.assertIn("fetch-depth: 0\n", self.job)
        needs = re.search(r"^    needs:\n((?:      - \S+\n)+)", self.job, re.M)[1]
        self.assertEqual(re.findall(r"- (\S+)", needs), NEEDS)
        self.assertIn("NEEDS_JSON: ${{ toJSON(needs) }}", self.job)
        self.assertIn(
            "if: ${{ !cancelled() && github.event_name == 'push' "
            "&& github.ref == 'refs/heads/main' }}",
            self.job,
        )
        self.assertIn('release_tags.py move "$GITHUB_SHA"', self.job)

    def jobs(self):
        """{job id: text} of ci.yml, comments dropped."""
        parts = re.split(r"^  ([a-z][\w-]*):\n", self.ci.split("\njobs:\n", 1)[1], flags=re.M)
        return dict(zip(parts[1::2], parts[2::2], strict=True))

    def needs(self, job):
        inline = re.search(r"^    needs: \[?([^\]\n]+)\]?$", job, re.M)
        if inline:
            return set(re.split(r",\s*", inline[1]))
        listed = re.search(r"^    needs:\n((?:      - \S+\n)+)", job, re.M)
        return set(re.findall(r"- (\S+)", listed[1])) if listed else set()

    def test_every_job_that_sets_a_tag_waits_for_every_test(self):
        jobs = self.jobs()
        writers = {
            name
            for name, text in jobs.items()
            if re.search(r"imagetools create|release_tags\.py (?!agent-host-needed)", text)
            or re.search(r"^\s+tags:", text, re.M)
        }
        self.assertEqual(
            writers, {"publish-manifest", "tag-play", "release-tags", "build-and-push-agent-host"}
        )
        for name in ("publish-manifest", "tag-play", "release-tags"):
            with self.subTest(job=name):
                self.assertLessEqual(TESTS, self.needs(jobs[name]))
        # A failed need skips a job unless its `if` says otherwise. Only the last
        # job does, and the script refuses there.
        for name in ("publish-manifest", "tag-play"):
            self.assertRegex(jobs[name], r"(?m)^    if: github\.event_name == 'push'$")
        # The exception: the agent host's tree tag, and no other.
        host = jobs["build-and-push-agent-host"]
        self.assertEqual(
            re.findall(r"release_tags\.py (\S+)", host), ["agent-host-needed", "agent-host-tag"]
        )
        self.assertIn('agent-host-tag "$IMAGE" "$DIGEST" "$SINCE"\n', host)

    def test_the_images_are_built_beside_the_tests_and_by_digest_only(self):
        jobs = self.jobs()
        for name in ("build-and-push", "build-and-push-play"):
            with self.subTest(job=name):
                self.assertEqual(self.needs(jobs[name]), set())
                self.assertIn("push-by-digest=true", jobs[name])
                self.assertIn("deployment/release/boot_check.py", jobs[name])
        self.assertIn(
            "ghcr.io/getburrowing/core@${{ needs.build-and-push-play.outputs.digest }}",
            jobs["tag-play"],
        )

    def test_the_tags_are_on_ghcr(self):
        self.assertIn('or "ghcr.io/getburrowing")', read(SCRIPT))
        self.assertNotIn("docker.io", read(SCRIPT))
        self.assertNotIn("RELEASE_IMAGES", read(CI))

    def test_no_other_step_names_a_moving_tag(self):
        # Except to read: the builds take layers from the last release's image.
        read_only = (
            r"(?m)^ +(cache-from: )?type=registry,ref=ghcr\.io/getburrowing/"
            r"(core:(core|play)-edge|burrow-agent-host:latest)$"
        )
        rest, reads = re.subn(read_only, "", self.ci)
        self.assertEqual(reads, 3)
        for tag in MOVED:
            with self.subTest(tag=tag):
                self.assertNotRegex(rest, re.escape(tag) + r"(?![\w-])")


class RetryTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="retry-")
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.count = os.path.join(self.dir, "count")

    def flaky(self, failures, name="download"):
        """A command that fails ``failures`` times, exit 22, then succeeds."""
        path = os.path.join(self.dir, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(
                f'#!/bin/sh\necho x >> "{self.count}"\n'
                f'[ "$(wc -l < "{self.count}")" -gt {failures} ] || exit 22\n'
            )
        os.chmod(path, 0o755)
        return path

    def tries(self):
        return len(read(self.count).split())

    def test_a_download_is_tried_five_times_at_most(self):
        for failures, code, tries in ((0, 0, 1), (4, 0, 5), (9, 22, 5)):
            with self.subTest(failures=failures):
                if os.path.exists(self.count):
                    os.remove(self.count)
                proc = subprocess.run(
                    ["sh", RETRY, "the file", self.flaky(failures), "Bearer secret-token"],
                    env=os.environ | {"RETRY_DOWNLOAD_BACKOFF": "0"},
                    capture_output=True, text=True,
                )  # fmt: skip
                self.assertEqual((proc.returncode, self.tries()), (code, tries))
                self.assertNotIn("secret-token", proc.stdout + proc.stderr)
                self.assertEqual("::error::" in proc.stderr, code != 0)

    def helpers(self):
        """install-tools.sh's own retry, fetch and check_sha256."""
        text = read(INSTALL_TOOLS)
        start, end = text.index("retry() {"), text.index("\n# node\n")
        return f'set -eu\ntmp="{self.dir}"\n' + text[start:end]

    def test_install_tools_retries_a_download_but_never_a_checksum(self):
        self.flaky(2, "curl")
        env = os.environ | {
            "INSTALL_TOOLS_BACKOFF": "0",
            "PATH": self.dir + os.pathsep + os.environ["PATH"],
        }
        run = lambda code: subprocess.run(  # noqa: E731
            ["sh", "-c", self.helpers() + code], env=env, capture_output=True, text=True
        )
        self.assertEqual(run("\nfetch https://example.invalid/x x\n").returncode, 0)
        self.assertEqual(self.tries(), 3)
        with open(os.path.join(self.dir, "a.zip"), "wb") as handle:
            handle.write(b"right")
        for body, code in ((b"right", 0), (b"wrong", 1)):
            with open(os.path.join(self.dir, "SHASUMS256.txt"), "w", encoding="utf-8") as handle:
                handle.write(f"{hashlib.sha256(body).hexdigest()}  a.zip\n")
            proc = run("\ncheck_sha256 a.zip\necho reached\n")
            self.assertEqual((proc.returncode, "reached" in proc.stdout), (code, code == 0))
        self.assertEqual(self.tries(), 3)

    def test_no_image_build_downloads_without_a_retry(self):
        tools = read(INSTALL_TOOLS)
        code = [ln for ln in tools.splitlines() if not ln.lstrip().startswith("#")]
        self.assertEqual([ln for ln in code if "curl " in ln and "retry " not in ln], [])
        for name in ("$tarball", "bun-$bun_target.zip"):
            self.assertIn(f'check_sha256 "{name}"', tools)
        for path in DOCKERFILES:
            text = re.sub(r"^\s*#.*\n", "", read(path), flags=re.M).replace("\\\n", " ")
            found = [m.start() for m in re.finditer(r"curl -fsSL|mix local\.|mix deps\.get", text)]
            self.assertEqual(len(found), 7, path)
            for at in found:
                self.assertRegex(text[:at], r'retry-download\.sh "[^"]+"\s+$')
            self.assertNotRegex(text, r"\|\s*(ba)?sh\b")


if __name__ == "__main__":
    unittest.main()
