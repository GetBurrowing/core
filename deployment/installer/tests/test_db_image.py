"""An existing install never recreates its database on another image (core task 01a2557e stage 3).

burrow_install/db_image.py is the rule; every path that brings an existing
install's services up from a compose.yaml calls it first. Each path below is
driven with a FAKE docker (no daemon is touched, no image is pulled or run) in
a world where a core-postgres container already runs, and shows: a running
image that is not the one compose.yaml names refuses with
``db_image_would_change`` and records NO compose up (nor down); the same image,
no container, or an images.refs override naming the running image proceeds.

Paths (the enable-host path is in test_support.EnableHostTest):
- ``setup run up``             burrow_install/setup/steps.py up -> guard_db_image
- ``setup run migrate``        burrow_install/setup/migrate.py run -> steps.guard_db_image
- ``burrow-migrate`` (sh)      migrate/suite-to-burrow.sh preflight -> db_image_guard
"""

import copy
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALLER = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(INSTALLER))
sys.path.insert(0, INSTALLER)
sys.path.insert(0, HERE)

from setup_fakes import MAC_LITE, FakeHost, FakeKeychain, run_cli  # noqa: E402

from burrow_install import db_image, registry  # noqa: E402
from burrow_install.manifest import load  # noqa: E402
from burrow_install.render import build  # noqa: E402
from burrow_install.setup import cli, state, steps  # noqa: E402
from burrow_install.setup.host import Result  # noqa: E402
from burrow_install.validate import validate  # noqa: E402

MIGRATE_SH = os.path.join(INSTALLER, "migrate", "suite-to-burrow.sh")
MAC = os.path.join(REPO, "deployment", "examples", "mac.install.toml")
MAC_SECRETS = os.path.join(HERE, "render_fixtures", "mac-customer.env")
MAC_AUTH = os.path.join(HERE, "render_fixtures", "mac-registry-auth.json")

PIN = registry.POSTGRES_IMAGE
PIN_DIGEST = PIN.rpartition("@")[2]
# An older pg16 index digest an install could be running (a fixture value).
OLD_DIGEST = "sha256:" + "0d" * 32
OLD_REPO_DIGEST = f"pgvector/pgvector@{OLD_DIGEST}"
TAG = "docker.io/pgvector/pgvector:pg16"
CID = "c0ffee0000000000000000000000000000000000000000000000000000000001"
IMG = "sha256:" + "ab" * 32
OTHER_IMG = "sha256:" + "cd" * 32


def world(container=True, digests=(OLD_REPO_DIGEST,), local=None, inspect_fails=False):
    """A fake docker's view: one core-postgres container (or none) and local tags."""
    return {
        "ps": CID + "\n" if container else "",
        "image_id": None if inspect_fails else IMG,
        "repo_digests": list(digests),
        "local": dict(local or {}),  # {tag ref: image id}
    }


def py_docker(w):
    def docker(*args):
        if args[:3] == ("inspect", "--format", "{{.Image}}"):
            return (0, w["image_id"] + "\n") if w["image_id"] else (1, "")
        if args[:2] == ("image", "inspect") and args[3] == "{{json .RepoDigests}}":
            return 0, json.dumps(w["repo_digests"]) + "\n"
        if args[:2] == ("image", "inspect") and args[3] == "{{.Id}}":
            ref = args[4]
            return (0, w["local"][ref] + "\n") if ref in w["local"] else (1, "")
        raise AssertionError(f"unexpected docker {args}")

    return docker


def compose_with(ref):
    """A compose.yaml in the renderer's shape whose core-postgres runs ``ref``."""
    return (
        'name: "db-guard-01a2557e"\nservices:\n'
        '  core-platform:\n    container_name: "core-platform"\n    image: "x/core:core"\n'
        f'  core-postgres:\n    container_name: "core-postgres"\n    image: "{ref}"\n'
        '    volumes:\n      - "core-postgres-data:/var/lib/postgresql/data"\n'
    )


# (name, compose ref, world, expected verdict or None for a refusal)
CASES = [
    ("fresh install, no container", PIN, world(container=False), "no_container"),
    ("running the pinned digest", PIN, world(digests=[f"pgvector/pgvector@{PIN_DIGEST}"]), "same"),
    ("old digest under a new pin", PIN, world(), None),
    (
        "override names the running digest",
        f"docker.io/pgvector/pgvector@{OLD_DIGEST}",
        world(),
        "same",
    ),  # fmt: skip
    ("tag resolving to the running image", TAG, world(local={TAG: IMG}), "same"),
    ("tag moved to another local image", TAG, world(local={TAG: OTHER_IMG}), None),
    ("tag not on this host (compose would pull)", TAG, world(local={}), None),
    ("running image unreadable", PIN, world(inspect_fails=True), None),
    ("running image without a repo digest", PIN, world(digests=[]), None),
]


class CheckTest(unittest.TestCase):
    def test_verdicts(self):
        for name, ref, w, want in CASES:
            with self.subTest(case=name):
                ps = lambda w=w: w["ps"]  # noqa: E731
                if want is None:
                    with self.assertRaises(db_image.DbImageWouldChange) as caught:
                        db_image.check(ref, ps, py_docker(w))
                    self.assertEqual(caught.exception.code, "db_image_would_change")
                    self.assertIn(db_image.RUNBOOK, caught.exception.message)
                else:
                    self.assertEqual(db_image.check(ref, ps, py_docker(w)), want)

    def test_the_refusal_names_the_running_digest_and_the_line_that_keeps_it(self):
        with self.assertRaises(db_image.DbImageWouldChange) as caught:
            db_image.check(PIN, lambda: CID, py_docker(world()))
        message = caught.exception.message
        self.assertIn(f"docker.io/pgvector/pgvector@{OLD_DIGEST}", message)
        self.assertIn(
            f'images.refs.core-postgres = "docker.io/pgvector/pgvector@{OLD_DIGEST}"', message
        )
        self.assertIn(PIN, message)

    def test_compose_db_ref_reads_every_golden(self):
        golden = os.path.join(HERE, "golden")
        seen = 0
        for case in sorted(os.listdir(golden)):
            path = os.path.join(golden, case, "compose.yaml")
            if os.path.exists(path):
                with open(path, encoding="utf-8") as handle:
                    self.assertEqual(db_image.compose_db_ref(handle.read()), PIN, case)
                seen += 1
        self.assertGreaterEqual(seen, 10)
        self.assertIsNone(db_image.compose_db_ref('services:\n  core-platform:\n    image: "x"\n'))

    def test_a_digest_override_ref_validates(self):
        raw = load(MAC)
        raw.setdefault("images", {}).setdefault("refs", {})["core-postgres"] = (
            f"docker.io/pgvector/pgvector@{OLD_DIGEST}"
        )
        errors, _ = validate(raw)
        self.assertEqual(errors, [])


# ---------------------------------------------------------------------------
# The sh port in migrate/suite-to-burrow.sh, held to the same verdicts.
# ---------------------------------------------------------------------------

FAKE_SH_DOCKER = r"""
import json, os, sys
w = json.load(open(os.environ["FAKE_WORLD"]))
args = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps(args) + "\n")
if args[:5] == ["compose", "ps", "--all", "-q", "core-postgres"]:
    sys.stdout.write(w["ps"]); sys.exit(0)
if args[:3] == ["inspect", "--format", "{{.Image}}"]:
    if not w["image_id"]:
        sys.exit(1)
    print(w["image_id"]); sys.exit(0)
if args[:2] == ["image", "inspect"] and "RepoDigests" in args[3]:
    sys.stdout.write("".join(d + "\n" for d in w["repo_digests"]) + "\n"); sys.exit(0)
if args[:2] == ["image", "inspect"] and args[3] == "{{.Id}}":
    if args[4] in w["local"]:
        print(w["local"][args[4]]); sys.exit(0)
    sys.exit(1)
sys.stderr.write("fake docker: unexpected %r\n" % (args,)); sys.exit(64)
"""


def sh_function(name):
    with open(MIGRATE_SH, encoding="utf-8") as handle:
        text = handle.read()
    match = re.search(rf"^{name}\(\) {{\n.*?^}}\n", text, re.MULTILINE | re.DOTALL)
    if not match:
        raise AssertionError(f"{name} not found in {MIGRATE_SH}")
    return match.group(0)


class ShPortTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="db-guard-sh-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin)
        docker = os.path.join(self.bin, "docker")
        with open(docker, "w", encoding="utf-8") as handle:
            handle.write(f"#!{sys.executable}\n{FAKE_SH_DOCKER}")
        os.chmod(docker, 0o755)
        self.install = os.path.join(self.tmp, "install")
        os.makedirs(self.install)
        self.log = os.path.join(self.tmp, "docker.log")
        self.script = os.path.join(self.tmp, "guard.sh")
        with open(self.script, "w", encoding="utf-8") as handle:
            handle.write(
                "set -eu\n"
                'die() { echo "burrow-migrate: $*" >&2; exit 1; }\n'
                + sh_function("db_image_guard")
                + 'db_image_guard "$1"\necho proceed\n'
            )

    def run_sh(self, ref, w):
        with open(os.path.join(self.install, "compose.yaml"), "w", encoding="utf-8") as handle:
            handle.write(compose_with(ref))
        path = os.path.join(self.tmp, "world.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(w, handle)
        env = {
            "PATH": self.bin + os.pathsep + "/usr/bin:/bin",
            "FAKE_WORLD": path,
            "FAKE_LOG": self.log,
            "LC_ALL": "C",
        }
        return subprocess.run(
            ["sh", self.script, self.install],
            env=env, capture_output=True, text=True, timeout=30, check=False,
        )  # fmt: skip

    def test_same_verdicts_as_the_python_rule(self):
        for name, ref, w, want in CASES:
            with self.subTest(case=name):
                proc = self.run_sh(ref, w)
                if want is None:
                    self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
                    self.assertIn("db_image_would_change", proc.stderr)
                    self.assertNotIn("proceed", proc.stdout)
                else:
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(proc.stdout.strip(), "proceed")

    def test_the_guard_only_reads(self):
        for name, ref, w, _want in CASES:
            with self.subTest(case=name):
                self.run_sh(ref, w)
        with open(self.log, encoding="utf-8") as handle:
            calls = [json.loads(line) for line in handle]
        self.assertTrue(calls)  # positive control: the fake was reached
        for argv in calls:
            self.assertIn(argv[0], ("compose", "inspect", "image"))
            if argv[0] == "compose":
                self.assertEqual(argv[1], "ps")
            if argv[0] == "image":
                self.assertEqual(argv[1], "inspect")

    def test_burrow_migrate_runs_the_guard_in_preflight_before_it_stops_the_stack(self):
        with open(MIGRATE_SH, encoding="utf-8") as handle:
            text = handle.read()
        self.assertIn('\tdb_image_guard "$OLD_ROOT"\n', sh_function("preflight"))
        main = text[text.index("# --- main ---") :]
        self.assertLess(main.index("\tpreflight\n"), main.index("\nstop_and_move\n"))
        # The stack is stopped (compose down) and started (compose up) only
        # through its units, in stop_and_move and stack_unit.
        self.assertIn('systemctl stop "$OLD_STACK"', sh_function("stop_and_move"))
        self.assertIn('systemctl start "$NEW_STACK"', sh_function("stack_unit"))


# ---------------------------------------------------------------------------
# setup run up / setup run migrate (Mac), through FakeHost.
# ---------------------------------------------------------------------------


def fake_host_rules(host, w):
    host.add(["compose-sub", "ps", "--all", "-q", "core-postgres"], Result(0, w["ps"], ""))
    host.add(
        ["docker", "inspect", "--format", "{{.Image}}"],
        Result(0, w["image_id"] + "\n", "") if w["image_id"] else Result(1, "", "no such"),
    )
    host.add(
        ["docker", "image", "inspect", "--format", "{{json .RepoDigests}}"],
        Result(0, json.dumps(w["repo_digests"]) + "\n", ""),
    )
    host.add(
        ["docker", "image", "inspect", "--format", "{{.Id}}"],
        lambda argv, _i: (
            Result(0, w["local"][argv[5]] + "\n", "")
            if argv[5] in w["local"]
            else Result(1, "", "No such image")
        ),
    )
    # A compose up that IS reached fails, so a proceeding `up` stops right
    # after recording it (the test only needs to see it was reached).
    host.add(["compose-sub", "up"], Result(1, "", "fake: up reached"))


def mac_compose(refs=None):
    raw = copy.deepcopy(load(MAC))
    if refs:
        raw.setdefault("images", {}).setdefault("refs", {}).update(refs)
    errors, manifest = validate(raw)
    assert not errors, errors
    detectors = dict(registry.MEDIA_IP_DETECTORS)
    registry.MEDIA_IP_DETECTORS["lan"] = lambda: "192.0.2.10"
    try:
        rendered = build(manifest, customer_secrets=MAC_SECRETS, registry_auth=MAC_AUTH)
    finally:
        registry.MEDIA_IP_DETECTORS.clear()
        registry.MEDIA_IP_DETECTORS.update(detectors)
    return rendered.files["compose.yaml"][0]


class SetupUpGuardTest(unittest.TestCase):
    """``setup run up`` (steps.up): the guard runs before ``compose up``."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="db-guard-up-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.install = state.Install(os.path.join(self.tmp, "inst"))
        os.makedirs(self.install.path)
        self.host = FakeHost(self.tmp)

    def up(self, compose, w):
        with open(self.install.file("compose.yaml"), "w", encoding="utf-8") as handle:
            handle.write(compose)
        fake_host_rules(self.host, w)
        ctx = steps.Ctx(self.install, {}, self.host, FakeKeychain(), environ={})
        ctx.health_wait_seconds = 0
        with self.assertRaises(state.SetupError) as caught:
            steps.up(ctx)
        ups = [a for a, _ in self.host.calls if a[:2] == ["docker", "compose"] and "up" in a[6:7]]
        return caught.exception, ups

    def test_a_different_running_digest_refuses_and_nothing_comes_up(self):
        compose = mac_compose()
        self.assertEqual(db_image.compose_db_ref(compose), PIN)  # the pin reached the render
        exc, ups = self.up(compose, world())
        self.assertEqual((exc.code, exc.exit_code), ("db_image_would_change", 2))
        self.assertIn(f"docker.io/pgvector/pgvector@{OLD_DIGEST}", exc.message)
        self.assertIn(f'images.refs.core-postgres = "docker.io/pgvector/pgvector@{OLD_DIGEST}"',
                      exc.message)  # fmt: skip
        self.assertEqual(ups, [])
        # Nothing but reads ran.
        for argv, _ in self.host.calls:
            self.assertTrue(argv[6:8] == ["ps", "--all"] or argv[1] in ("inspect", "image"), argv)

    def test_the_same_digest_proceeds_to_compose_up(self):
        exc, ups = self.up(mac_compose(), world(digests=[f"pgvector/pgvector@{PIN_DIGEST}"]))
        self.assertEqual(exc.code, "compose_up_failed")  # the fake up, reached
        self.assertEqual([a[6:] for a in ups], [["up", "-d", "--remove-orphans"]])

    def test_no_container_proceeds_to_compose_up(self):
        exc, ups = self.up(mac_compose(), world(container=False))
        self.assertEqual(exc.code, "compose_up_failed")
        self.assertEqual(len(ups), 1)

    def test_an_images_refs_override_naming_the_running_digest_proceeds(self):
        keep = f"docker.io/pgvector/pgvector@{OLD_DIGEST}"
        compose = mac_compose({"core-postgres": keep})
        self.assertEqual(db_image.compose_db_ref(compose), keep)
        exc, ups = self.up(compose, world())
        self.assertEqual(exc.code, "compose_up_failed")
        self.assertEqual(len(ups), 1)


class SetupMigrateGuardTest(unittest.TestCase):
    """``setup run migrate``: the guard runs before ``compose down`` and the move."""

    NAME = "mac-01a2557e"

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="db-guard-migrate-")
        self.addCleanup(shutil.rmtree, self.home, True)
        old_home = os.environ.get("HOME")
        os.environ["HOME"] = self.home
        self.addCleanup(
            lambda: (
                os.environ.__setitem__("HOME", old_home)
                if old_home is not None
                else os.environ.pop("HOME", None)
            )
        )
        self.host = FakeHost(self.home)
        self.env = cli.Env(host=self.host, keychain=FakeKeychain(), environ={})
        self.old = os.path.join(self.home, "suite", self.NAME)
        self.new = os.path.join(self.home, "burrow", self.NAME)
        code, doc, _ = run_cli(
            self.env, "init", "--from", MAC_LITE, "--dir", self.old, "--name", self.NAME,
            "--domain", f"{self.NAME}.example.com", "--registry", "ghcr.io/example",
        )  # fmt: skip
        self.assertEqual(code, 0, doc)
        self.host.calls.clear()

    def migrate(self, compose, w):
        with open(os.path.join(self.old, "compose.yaml"), "w", encoding="utf-8") as handle:
            handle.write(compose)
        fake_host_rules(self.host, w)
        self.host.add(["compose-sub", "up"], Result(0, "", ""))
        return run_cli(self.env, "run", "migrate")

    def compose_verbs(self):
        return [a[6] for a, _ in self.host.calls if a[:2] == ["docker", "compose"]]

    def test_a_different_running_digest_refuses_before_down_and_moves_nothing(self):
        code, doc, _ = self.migrate(compose_with(PIN), world())
        self.assertEqual((code, doc["error_code"]), (2, "db_image_would_change"), doc)
        self.assertEqual(self.compose_verbs(), ["ps"])  # no down, no up
        self.assertTrue(os.path.isdir(self.old))
        self.assertFalse(os.path.lexists(self.new))

    def test_the_running_image_proceeds_down_then_up(self):
        code, doc, _ = self.migrate(compose_with(TAG), world(local={TAG: IMG}))
        self.assertEqual(code, 0, doc)
        self.assertEqual(self.compose_verbs(), ["ps", "down", "up"])
        self.assertTrue(os.path.isdir(self.new))

    def test_no_container_proceeds(self):
        code, doc, _ = self.migrate(compose_with(PIN), world(container=False))
        self.assertEqual(code, 0, doc)
        self.assertEqual(self.compose_verbs(), ["ps", "down", "up"])


if __name__ == "__main__":
    unittest.main()
