"""An existing install keeps its database on the image it runs (core task 01a2557e).

burrow_install/db_image.py is the rule; every path that brings an existing
install's services up from a compose.yaml asks it first. Each path below is
driven with a FAKE docker (no daemon is touched, no image is pulled or run) in
a world where a core-postgres container already runs an image OTHER than the
pin, and shows (case 7009):

(a) the operation completes (exit 0) and does its job;
(b) every other service it normally brings up comes up;
(c) no call pulls, creates, recreates, stops, removes or ups core-postgres;
(d) the compose.yaml left on disk names core-postgres by the RUNNING image (the
    string the container was created from), so a later plain
    ``compose up -d --remove-orphans`` would not recreate it;
(e) exactly one notice names the running digest, says the database was kept
    on its current image, and points to the upgrade runbook.

The equal-digest and no-container worlds proceed as before with no notice.

Named per-path tests (the enable-host one is in test_support.EnableHostTest):
- setup run up        SetupUpKeepTest.test_setup_run_up_keeps_the_running_database_image
- setup run migrate   SetupMigrateKeepTest.test_setup_run_migrate_keeps_the_running_database_image
- bin/burrow-migrate  BurrowMigrateKeepTest.test_burrow_migrate_keeps_the_running_database_image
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
from unittest import mock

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
# An older pg16 index digest an existing install runs (a fixture value).
OLD_DIGEST = "sha256:" + "0d" * 32
OLD_REPO_DIGEST = f"pgvector/pgvector@{OLD_DIGEST}"
OLD_FULL = f"docker.io/pgvector/pgvector@{OLD_DIGEST}"
TAG = "docker.io/pgvector/pgvector:pg16"
CID = "c0ffee0000000000000000000000000000000000000000000000000000000001"
IMG = "sha256:" + "ab" * 32
OTHER_IMG = "sha256:" + "cd" * 32
RUNBOOK = "docs/runbooks/installer-postgres-image-upgrade.md"


def world(container=True, digests=(OLD_REPO_DIGEST,), local=None, created_from=TAG,
          inspect_fails=False):  # fmt: skip
    """A fake docker's view: one core-postgres container (or none) and local tags.

    The default is an install made before the pin: its container was created
    from the pg16 tag, which still resolves locally to the running image.
    """
    return {
        "ps": CID + "\n" if container else "",
        "image_id": None if inspect_fails else IMG,
        "repo_digests": list(digests),
        "local": dict({TAG: IMG} if local is None else local),  # {tag ref: image id}
        "created_from": created_from,
    }


def py_docker(w, calls=None):
    def docker(*args):
        if calls is not None:
            calls.append(args)
        if args[:3] == ("inspect", "--format", "{{.Image}}"):
            return (0, w["image_id"] + "\n") if w["image_id"] else (1, "")
        if args[:3] == ("inspect", "--format", "{{.Config.Image}}"):
            return 0, w["created_from"] + "\n"
        if args[:2] == ("image", "inspect") and args[3] == "{{json .RepoDigests}}":
            return 0, json.dumps(w["repo_digests"]) + "\n"
        if args[:2] == ("image", "inspect") and args[3] == "{{.Id}}":
            ref = args[4]
            return (0, w["local"][ref] + "\n") if ref in w["local"] else (1, "")
        raise AssertionError(f"unexpected docker {args}")

    return docker


def plain_up_would_recreate_db(compose_left, w):
    """The boot unit's ``compose up -d --remove-orphans`` against ``compose_left``.

    Compose recreates a service whose image string changed from the one its
    container was created from (and creates it when there is none).
    """
    if not w["ps"]:
        return False  # nothing to recreate; a fresh install creates it on the pin
    return db_image.compose_db_ref(compose_left) != w["created_from"]


def compose_with(ref):
    """A compose.yaml in the renderer's shape whose core-postgres runs ``ref``."""
    return (
        'name: "db-keep-01a2557e"\nservices:\n'
        '  caddy:\n    container_name: "caddy"\n    image: "x/caddy:2"\n'
        '  core-platform:\n    container_name: "core-platform"\n    image: "x/core:core"\n'
        f'  core-postgres:\n    container_name: "core-postgres"\n    image: "{ref}"\n'
        '    volumes:\n      - "core-postgres-data:/var/lib/postgresql/data"\n'
        "volumes:\n  core-postgres-data: {}\n"
    )


# (name, compose ref, world, expected: "proceed" | ("keep", keep_ref) | "unreadable")
CASES = [
    ("fresh install, no container", PIN, world(container=False), "proceed"),
    (
        "running the pinned digest",
        PIN,
        world(digests=[f"pgvector/pgvector@{PIN_DIGEST}"]),
        "proceed",
    ),  # fmt: skip
    ("created from the tag, which still names it", PIN, world(), ("keep", TAG)),
    (
        "created from the tag, which moved locally",
        PIN,
        world(local={TAG: OTHER_IMG}),
        ("keep", OLD_FULL),
    ),  # fmt: skip
    ("created from its digest", PIN, world(created_from=OLD_FULL), ("keep", OLD_FULL)),
    ("override names the running digest", OLD_FULL, world(), "proceed"),
    ("compose names the tag that names it", TAG, world(), "proceed"),
    (
        "no repo digest, created from a tag that names it",
        PIN,
        world(digests=[]),
        ("keep", TAG),
    ),  # fmt: skip
    ("running image unreadable", PIN, world(inspect_fails=True), "unreadable"),
    ("no repo digest, tag moved", PIN, world(digests=[], local={TAG: OTHER_IMG}), "unreadable"),
]


class DecideTest(unittest.TestCase):
    def test_decisions(self):
        for name, ref, w, want in CASES:
            with self.subTest(case=name):
                ps = lambda w=w: w["ps"]  # noqa: E731
                if want == "unreadable":
                    with self.assertRaises(db_image.DbImageUnreadable) as caught:
                        db_image.decide(ref, ps, py_docker(w))
                    self.assertEqual(caught.exception.code, "db_image_unreadable")
                    continue
                got = db_image.decide(ref, ps, py_docker(w))
                if want == "proceed":
                    self.assertEqual(got["action"], "proceed", got)
                    self.assertNotIn("notice", got)
                else:
                    self.assertEqual((got["action"], got["keep_ref"]), want)
                    self.assertIn(RUNBOOK, got["notice"])
                    self.assertIn("kept on its current image", got["notice"])

    def test_the_kept_string_is_what_a_plain_up_leaves_alone(self):
        for name, ref, w, want in CASES:
            if not isinstance(want, tuple) or w["created_from"] != want[1]:
                continue
            with self.subTest(case=name):
                kept = db_image.set_compose_db_ref(compose_with(ref), want[1])
                self.assertFalse(plain_up_would_recreate_db(kept, w))
                self.assertTrue(plain_up_would_recreate_db(compose_with(ref), w))  # control

    def test_compose_helpers(self):
        text = compose_with(PIN)
        self.assertEqual(db_image.compose_db_ref(text), PIN)
        self.assertEqual(db_image.compose_services(text), ["caddy", "core-platform",
                                                           "core-postgres"])  # fmt: skip
        self.assertEqual(db_image.services_except_db(text), ["caddy", "core-platform"])
        kept = db_image.set_compose_db_ref(text, TAG)
        self.assertEqual(db_image.compose_db_ref(kept), TAG)
        self.assertEqual(kept.replace(TAG, PIN), text)  # only that line moved
        golden = os.path.join(HERE, "golden")
        seen = 0
        for case in sorted(os.listdir(golden)):
            path = os.path.join(golden, case, "compose.yaml")
            if os.path.exists(path):
                with open(path, encoding="utf-8") as handle:
                    body = handle.read()
                self.assertEqual(db_image.compose_db_ref(body), PIN, case)
                self.assertIn("core-platform", db_image.services_except_db(body), case)
                seen += 1
        self.assertGreaterEqual(seen, 10)

    def test_a_digest_override_ref_validates(self):
        raw = load(MAC)
        raw.setdefault("images", {}).setdefault("refs", {})["core-postgres"] = OLD_FULL
        errors, _ = validate(raw)
        self.assertEqual(errors, [])


# ---------------------------------------------------------------------------
# bin/burrow-migrate: the sh port in migrate/suite-to-burrow.sh.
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
if args[:3] == ["inspect", "--format", "{{.Config.Image}}"]:
    print(w["created_from"]); sys.exit(0)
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


class BurrowMigrateKeepTest(unittest.TestCase):
    """bin/burrow-migrate (migrate/suite-to-burrow.sh): db_image_keep and its place.

    The whole script needs root and systemd (test_migrate_scripts.py's sandbox);
    this drives the script's own db_image_keep and db_ref_is_running, cut from
    the file, with a fake docker, and checks where the script calls them.
    """

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="db-keep-sh-")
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
        self.script = os.path.join(self.tmp, "keep.sh")
        with open(self.script, "w", encoding="utf-8") as handle:
            handle.write(
                "set -eu\n"
                "log() { printf 'burrow-migrate: %s\\n' \"$*\"; }\n"
                "die() { printf 'burrow-migrate: error: %s\\n' \"$*\" >&2; exit 1; }\n"
                + sh_function("db_ref_is_running")
                + sh_function("db_image_keep")
                + 'db_image_keep "$1"\necho done\n'
            )

    def compose_path(self):
        return os.path.join(self.install, "compose.yaml")

    def run_sh(self, ref, w):
        with open(self.compose_path(), "w", encoding="utf-8") as handle:
            handle.write(compose_with(ref))
        os.chmod(self.compose_path(), 0o640)
        path = os.path.join(self.tmp, "world.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(w, handle)
        if os.path.exists(self.log):
            os.unlink(self.log)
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

    def left(self):
        with open(self.compose_path(), encoding="utf-8") as handle:
            return handle.read()

    def docker_calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as handle:
            return [json.loads(line) for line in handle]

    def test_burrow_migrate_keeps_the_running_database_image(self):
        w = world()
        proc = self.run_sh(PIN, w)
        # (a) it completes, and the script goes on to stop and start the stack.
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(proc.stdout.splitlines()[-1], "done")
        # (c) the guard only reads.
        calls = self.docker_calls()
        self.assertTrue(calls)
        for argv in calls:
            self.assertTrue(
                argv[:2] == ["compose", "ps"] or argv[0] == "inspect"
                or argv[:2] == ["image", "inspect"], argv,
            )  # fmt: skip
        # (d) compose.yaml names the running image by the string it was created
        # from; the plain boot up would not recreate it. Nothing else moved.
        left = self.left()
        self.assertEqual(db_image.compose_db_ref(left), TAG)
        self.assertFalse(plain_up_would_recreate_db(left, w))
        self.assertEqual(left, compose_with(TAG))
        self.assertEqual(os.stat(self.compose_path()).st_mode & 0o777, 0o640)
        # (e) exactly one notice.
        notices = [line for line in proc.stdout.splitlines() if RUNBOOK in line]
        self.assertEqual(len(notices), 1, proc.stdout)
        self.assertIn(OLD_FULL, notices[0])
        self.assertIn("kept on its current image", notices[0])
        self.assertEqual(proc.stderr, "")

    def test_burrow_migrate_keeps_it_before_the_stack_stops(self):
        with open(MIGRATE_SH, encoding="utf-8") as handle:
            text = handle.read()
        stop = sh_function("stop_and_move")
        self.assertLess(stop.index('\tdb_image_keep "$OLD_ROOT"\n'),
                        stop.index('systemctl stop "$OLD_STACK"'))  # fmt: skip
        self.assertNotIn("db_image", sh_function("preflight"))  # preflight changes nothing
        main = text[text.index("# --- main ---") :]
        self.assertLess(main.index("\nstop_and_move\n"), main.index("\nstack_unit\n"))
        self.assertIn('systemctl start "$NEW_STACK"', sh_function("stack_unit"))

    def test_same_decisions_as_the_python_rule(self):
        for name, ref, w, want in CASES:
            with self.subTest(case=name):
                proc = self.run_sh(ref, w)
                if want == "unreadable":
                    self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
                    self.assertIn("db_image_unreadable", proc.stderr)
                    self.assertEqual(self.left(), compose_with(ref))  # nothing changed
                    continue
                self.assertEqual(proc.returncode, 0, proc.stderr)
                if want == "proceed":
                    self.assertEqual(self.left(), compose_with(ref))
                    self.assertNotIn(RUNBOOK, proc.stdout)
                else:
                    self.assertEqual(db_image.compose_db_ref(self.left()), want[1])
                    self.assertEqual(proc.stdout.count(RUNBOOK), 1)


# ---------------------------------------------------------------------------
# setup run up / setup run migrate (Mac), through FakeHost.
# ---------------------------------------------------------------------------

MOVING = ("up", "pull", "create", "restart", "stop", "rm", "down", "kill", "start", "run")


def fake_host_rules(host, w, services=()):
    host.add(["compose-sub", "ps", "--all", "-q", "core-postgres"], Result(0, w["ps"], ""))
    host.add(
        ["compose-sub", "ps", "--all", "--format", "json"],
        Result(0, "\n".join(json.dumps({"Service": s, "State": "running", "Health": ""})
                            for s in services), ""),
    )  # fmt: skip
    host.add(
        ["docker", "inspect", "--format", "{{.Image}}"],
        Result(0, w["image_id"] + "\n", "") if w["image_id"] else Result(1, "", "no such"),
    )
    host.add(["docker", "inspect", "--format", "{{.Config.Image}}"],
             Result(0, w["created_from"] + "\n", ""))  # fmt: skip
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


def compose_calls(host):
    return [a[6:] for a, _ in host.calls if a[:2] == ["docker", "compose"]]


def assert_db_untouched(case, host):
    """(c): no call pulls, creates, recreates, stops, removes or ups core-postgres."""
    for argv, _ in host.calls:
        if argv[:2] == ["docker", "compose"]:
            sub = argv[6:]
            if sub and sub[0] in MOVING:
                case.assertNotIn("core-postgres", sub, argv)
                case.assertIn("--no-deps" if sub[0] == "up" else sub[0], sub, argv)
                case.assertTrue(len([a for a in sub if not a.startswith("-")]) > 1, argv)
        elif argv[0] == "docker":
            case.assertIn(argv[1], ("inspect", "image"), argv)
            if argv[1] == "image":
                case.assertEqual(argv[2], "inspect", argv)


def mac_compose(refs=None):
    raw = copy.deepcopy(load(MAC))
    if refs:
        raw.setdefault("images", {}).setdefault("refs", {}).update(refs)
    errors, manifest = validate(raw)
    assert not errors, errors
    with mock.patch.dict(registry.MEDIA_IP_DETECTORS, {"lan": lambda: "192.0.2.10"}):
        rendered = build(manifest, customer_secrets=MAC_SECRETS, registry_auth=MAC_AUTH)
    return rendered.files["compose.yaml"][0]


class SetupUpKeepTest(unittest.TestCase):
    """``setup run up`` (steps.up)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="db-keep-up-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.install = state.Install(os.path.join(self.tmp, "inst"))
        os.makedirs(self.install.path)
        self.host = FakeHost(self.tmp)
        self.compose = mac_compose()
        self.assertEqual(db_image.compose_db_ref(self.compose), PIN)  # the pin reached it
        self.services = db_image.compose_services(self.compose)
        self.assertIn("core-postgres", self.services)
        self.assertGreater(len(self.services), 4)

    def up(self, w):
        with open(self.install.file("compose.yaml"), "w", encoding="utf-8") as handle:
            handle.write(self.compose)
        fake_host_rules(self.host, w, self.services)
        ctx = steps.Ctx(self.install, {}, self.host, FakeKeychain(), environ={})
        ctx.health_wait_seconds = 0
        ctx._manifest = {"auth": {"mode": "not-under-test"}}  # up reads it only for pocket-id
        with mock.patch.object(steps, "_pocket", lambda _m: (False, "not under test")):
            outputs = steps.up(ctx)
        with open(self.install.file("compose.yaml"), encoding="utf-8") as handle:
            left = handle.read()
        ups = [c for c in compose_calls(self.host) if c[:1] == ["up"]]
        return outputs, left, ups

    def test_setup_run_up_keeps_the_running_database_image(self):
        w = world()
        outputs, left, ups = self.up(w)
        # (a) completed: steps.up returned, every service reported running.
        self.assertEqual(set(outputs["services"]), set(self.services))
        # (b) every other service was brought up, as a plain up would.
        others = [s for s in self.services if s != "core-postgres"]
        self.assertEqual(ups, [["up", "-d", "--remove-orphans", "--no-deps", *others]])
        # (c)
        assert_db_untouched(self, self.host)
        # (d)
        self.assertEqual(db_image.compose_db_ref(left), TAG)
        self.assertFalse(plain_up_would_recreate_db(left, w))
        self.assertEqual(left, db_image.set_compose_db_ref(self.compose, TAG))
        # (e) exactly one notice, in the step's output.
        self.assertEqual(json.dumps(outputs).count(RUNBOOK), 1)
        self.assertIn(OLD_FULL, outputs["notice"])
        self.assertIn("kept on its current image", outputs["notice"])
        self.assertEqual(outputs["db_image_kept"], TAG)

    def test_the_same_digest_proceeds_with_no_notice(self):
        outputs, left, ups = self.up(world(digests=[f"pgvector/pgvector@{PIN_DIGEST}"]))
        self.assertEqual(ups, [["up", "-d", "--remove-orphans"]])
        self.assertNotIn("notice", outputs)
        self.assertEqual(left, self.compose)

    def test_a_fresh_install_gets_the_pin_with_no_notice(self):
        outputs, left, ups = self.up(world(container=False))
        self.assertEqual(ups, [["up", "-d", "--remove-orphans"]])
        self.assertNotIn("notice", outputs)
        self.assertEqual(db_image.compose_db_ref(left), PIN)

    def test_an_unreadable_running_image_fails_closed(self):
        with self.assertRaises(state.SetupError) as caught:
            self.up(world(inspect_fails=True))
        self.assertEqual((caught.exception.code, caught.exception.exit_code),
                         ("db_image_unreadable", 2))  # fmt: skip
        self.assertEqual([c for c in compose_calls(self.host) if c[:1] == ["up"]], [])


class SetupMigrateKeepTest(unittest.TestCase):
    """``setup run migrate``: the legacy Mac install moves to ~/burrow/<name>."""

    NAME = "mac-01a2557e"

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="db-keep-migrate-")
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
        self.compose = compose_with(PIN)

    def migrate(self, w):
        with open(os.path.join(self.old, "compose.yaml"), "w", encoding="utf-8") as handle:
            handle.write(self.compose)
        fake_host_rules(self.host, w)
        code, doc, text = run_cli(self.env, "run", "migrate")
        left = None  # the move may not have happened
        path = os.path.join(self.new, "compose.yaml")
        if os.path.exists(path):
            with open(path, encoding="utf-8") as handle:
                left = handle.read()
        return code, doc, text, left

    def test_setup_run_migrate_keeps_the_running_database_image(self):
        w = world()
        code, doc, text, left = self.migrate(w)
        # (a) the move completed.
        self.assertEqual(code, 0, doc)
        self.assertTrue(doc["outputs"]["moved"])
        self.assertFalse(os.path.lexists(self.old))
        # (b) the other services were taken down and brought back from the new dir.
        self.assertEqual(
            compose_calls(self.host),
            [
                ["ps", "--all", "-q", "core-postgres"],
                ["rm", "--stop", "--force", "caddy", "core-platform"],
                ["up", "-d", "--no-deps", "caddy", "core-platform"],
            ],
        )
        # (c)
        assert_db_untouched(self, self.host)
        # (d)
        self.assertEqual(db_image.compose_db_ref(left), TAG)
        self.assertFalse(plain_up_would_recreate_db(left, w))
        # (e)
        self.assertEqual(text.count(RUNBOOK), 1)
        self.assertIn(OLD_FULL, doc["outputs"]["notice"])
        self.assertIn("kept on its current image", doc["outputs"]["notice"])

    def test_the_running_pinned_image_moves_as_before(self):
        code, doc, text, left = self.migrate(world(digests=[f"pgvector/pgvector@{PIN_DIGEST}"]))
        self.assertEqual(code, 0, doc)
        self.assertEqual([c[0] for c in compose_calls(self.host)], ["ps", "down", "up"])
        self.assertNotIn(RUNBOOK, text)
        self.assertEqual(left, self.compose)

    def test_no_container_moves_as_before(self):
        code, doc, text, left = self.migrate(world(container=False))
        self.assertEqual(code, 0, doc)
        self.assertEqual([c[0] for c in compose_calls(self.host)], ["ps", "down", "up"])
        self.assertNotIn(RUNBOOK, text)


if __name__ == "__main__":
    unittest.main()
