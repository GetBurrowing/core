"""Fetch mode: static host scripts fetched at first boot, pinned by sha256.

A support render, and since task 01a2566c any hosted render, drops the BUNDLE
entries from cloud-init write_files and carries
bin/burrow-host-files instead. These tests run the rendered script against a
fake curl in a temp root; nothing touches the network or /.
"""

import base64
import copy
import gzip
import hashlib
import json
import os
import shlex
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

from burrow_install import agents, host_files, templates  # noqa: E402
from burrow_install.manifest import load  # noqa: E402
from burrow_install.render import RenderError, build  # noqa: E402
from burrow_install.validate import validate  # noqa: E402

RENDER_FIXTURES = os.path.join(HERE, "render_fixtures")
SUPPORT_FIXTURE = os.path.join(RENDER_FIXTURES, "do-droplet-support.toml")
REGISTRY_AUTH = os.path.join(RENDER_FIXTURES, "do-droplet-registry-auth.json")
# A fixed fixture commit, so renders do not move per commit. Not a real commit.
FIXTURE_REF = "0123456789abcdef0123456789abcdef01234567"
FETCH_PATH = f"{templates.INSTALL_ROOT}/{host_files.FETCH_BIN}"
STACK_UNIT_PATH = f"/etc/systemd/system/{templates.STACK_UNIT_NAME}"
RETRY_UNIT_PATH = f"/etc/systemd/system/{host_files.RETRY_UNIT_NAME}"
# runcmd[0] in fetch mode, exactly (task 01a2573f).
FETCH_LINE = (
    f"{FETCH_PATH} || {{ rc=$?; systemctl daemon-reload; "
    "systemctl enable burrow-host-files.service; "
    'if [ "$rc" = 75 ]; then systemctl start --no-block burrow-host-files.service; fi; '
    "exit 1; }"
)

S3 = {
    "target": "s3-compatible",
    "bucket": "example-bucket",
    "endpoint": "https://s3.example.test",
    "region": "r1",
    "access_key_ref": "BACKUP_ACCESS_KEY",
    "secret_key_ref": "BACKUP_SECRET_KEY",
}
# Fixture values, not anyone's credentials.
CUSTOMER_SECRETS = (
    "BACKUP_ACCESS_KEY=AKIA-fixture-access-value-7d41\n"
    "BACKUP_SECRET_KEY=fixture-secret-value-93bb0c5e\n"
)


def valid(raw):
    errors, normalized = validate(raw)
    if errors:
        raise AssertionError([e.line() for e in errors])
    return normalized


def worst_raw():
    """do-droplet-support + hosted + an s3-compatible backup (the size test's worst plan)."""
    raw = copy.deepcopy(load(SUPPORT_FIXTURE))
    raw["install"]["hosted"] = True
    raw["backup"] = dict(S3)
    return raw


def hosted_raw():
    """worst_raw without [support]: hosted, so it still fetches."""
    raw = worst_raw()
    del raw["support"]
    return raw


def self_hosted_raw():
    """hosted_raw with install.hosted = false: no [support], so it stays inline."""
    raw = hosted_raw()
    raw["install"]["hosted"] = False
    return raw


RELAY_FIXTURE = os.path.join(RENDER_FIXTURES, "do-droplet-meetings-relay.toml")
RELAY_SECRETS = os.path.join(RENDER_FIXTURES, "do-droplet-meetings-relay-customer.env")


def release_raw():
    """The hosted meetings-relay golden's manifest: no [support], no backup."""
    return copy.deepcopy(load(RELAY_FIXTURE))


def render_release(raw, **kwargs):
    return render_user_data(raw, customer_secrets=RELAY_SECRETS, **kwargs)


def render_user_data(raw, **kwargs):
    with tempfile.TemporaryDirectory() as tmp:
        supplied = kwargs.pop("customer_secrets", None)
        if supplied is None and raw.get("backup", {}).get("target") == "s3-compatible":
            supplied = os.path.join(tmp, "customer.env")
            with open(supplied, "w", encoding="utf-8") as handle:
                handle.write(CUSTOMER_SECRETS)
        rendered = build(
            valid(raw), registry_auth=REGISTRY_AUTH, customer_secrets=supplied, **kwargs
        )
    return rendered.files["user-data"][0]


def write_files(user_data):
    """{path: (decoded content, permissions)} from rendered user-data."""
    lines = user_data.split("\n")
    start = lines.index("write_files:") + 1
    entries, current, block = {}, None, None
    for line in lines[start:]:
        if line and not line.startswith(" "):
            break
        if line.startswith("  - path: "):
            current = {"path": json.loads(line[len("  - path: ") :])}
            entries[current["path"]] = current
            block = None
        elif block is not None and (line.startswith("      ") or line == ""):
            block.append(line[6:])
        elif line.startswith("    "):
            key, _, value = line[4:].partition(": ")
            if key == "content" and value == "|":
                block = current["content_lines"] = []
            else:
                current[key] = json.loads(value)
                block = None
    out = {}
    for path, e in entries.items():
        if "content_lines" in e:
            body = e["content_lines"]
            while body and body[-1] == "":
                body.pop()
            text = "\n".join(body) + "\n"
        elif e.get("encoding") == "gz+b64":
            text = gzip.decompress(base64.b64decode(e["content"])).decode("utf-8")
        else:
            text = e["content"]
        out[path] = (text, e.get("permissions"))
    return out


def runcmd(user_data):
    lines = user_data.split("\n")
    start = lines.index("runcmd:") + 1
    cmds = []
    for line in lines[start:]:
        if not line.startswith("  - "):
            break
        cmds.append(json.loads(line[4:]))
    return cmds


def pins(script):
    """[(sha256, mode, dest, url)] embedded in a rendered fetch script."""
    body = script.split("files=(\n", 1)[1].split("\n)\n", 1)[0]
    return [tuple(line.strip().strip("'").split(" ")) for line in body.split("\n")]


FAKE_CURL = """#!/bin/bash
# Test double: serves <FAKE_SERVE>/<path after base/ref/> or exits FAKE_EXIT.
# With FAKE_FAIL_FIRST=N the first N invocations (counted in FAKE_COUNTER)
# fail with 22. Every invocation's url is appended to FAKE_CURL_LOG.
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    --output) out="$2"; shift 2;;
    --proto|--retry|--retry-delay|--max-time) shift 2;;
    -*) shift;;
    *) url="$1"; shift;;
  esac
done
echo "$url" >> "$FAKE_CURL_LOG"
n=$(( $(cat "$FAKE_COUNTER" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FAKE_COUNTER"
if [ -n "${FAKE_EXIT:-}" ] || [ "$n" -le "${FAKE_FAIL_FIRST:-0}" ]; then
  echo "curl: (22) The requested URL returned error: 404" >&2
  exit "${FAKE_EXIT:-22}"
fi
rel="${url#"$FAKE_PREFIX"/}"
cp "$FAKE_SERVE/$rel" "$out"
"""

FAKE_SLEEP = """#!/bin/bash
# Test double: logs the delay to FAKE_SLEEP_LOG and returns at once.
echo "$1" >> "$FAKE_SLEEP_LOG"
"""


FAKE_SYSTEMCTL = """#!/bin/sh
# Test double: logs its argv, one call per line, to FAKE_SYSTEMCTL_LOG.
echo "$*" >> "$FAKE_SYSTEMCTL_LOG"
"""


def unit_values(unit, key):
    """Every value of ``key=`` in a unit's text, in order."""
    return [line[len(key) + 1 :] for line in unit.split("\n") if line.startswith(key + "=")]


def stat_or_none(path):
    return os.stat(path) if os.path.exists(path) else None


def _tools_missing():
    return [t for t in ("bash", "sha256sum", "install", "mktemp") if shutil.which(t) is None]


class FetchModeRender(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.inline_ud = render_user_data(worst_raw(), host_files_inline=True)
        cls.fetch_ud = render_user_data(worst_raw(), host_files_ref=FIXTURE_REF)
        cls.inline = write_files(cls.inline_ud)
        cls.fetch = write_files(cls.fetch_ud)
        cls.script = cls.fetch[FETCH_PATH][0]

    def test_bundle_entries_are_repo_bytes(self):
        for rel, repo_path, mode in host_files.BUNDLE:
            with self.subTest(path=rel):
                dest = host_files._abs(rel)
                self.assertIn(dest, self.inline, "the worst plan renders every bundled entry")
                with open(os.path.join(REPO, repo_path), encoding="utf-8") as handle:
                    self.assertEqual(self.inline[dest][0], handle.read())
                self.assertEqual(self.inline[dest][1], f"0{mode:o}")

    def test_fetch_mode_files_byte_identical_to_inline(self):
        bundled = {host_files._abs(rel) for rel, _repo, _mode in host_files.BUNDLE}
        found = pins(self.script)
        self.assertEqual([p[2] for p in found], [host_files._abs(b[0]) for b in host_files.BUNDLE])
        for sha, mode, dest, url in found:
            with self.subTest(dest=dest):
                text, perms = self.inline[dest]
                self.assertEqual(sha, hashlib.sha256(text.encode("utf-8")).hexdigest())
                self.assertEqual(int(mode, 8), int(perms, 8))
                self.assertTrue(url.startswith("https://"))
                self.assertIn(f"/{FIXTURE_REF}/", url)
                self.assertNotIn(dest, self.fetch, "a fetched entry must leave write_files")
        # Everything else is unchanged, except the new script and the stack unit.
        rest_inline = {p: v for p, v in self.inline.items() if p not in bundled}
        # And the agent host's copy routine: the full updater inline writes it
        # at boot, a fetched one cannot until it is fetched (task 01a27828).
        routine = f"{templates.INSTALL_ROOT}/bin/{agents.INSTALL_SCRIPT}"
        self.assertEqual(self.fetch[routine][0], agents.install_script())
        self.assertNotIn(routine, self.inline)
        rest_fetch = {
            p: v for p, v in self.fetch.items() if p not in (FETCH_PATH, RETRY_UNIT_PATH, routine)
        }
        self.assertEqual(sorted(rest_inline), sorted(rest_fetch))
        for path in rest_inline:
            # Secret files (0600) hold values generated per render; never diffed.
            if path != STACK_UNIT_PATH and rest_inline[path][1] != "0600":
                same = rest_inline[path] == rest_fetch[path]
                self.assertTrue(same, f"{path} differs between inline and fetch mode")
        self.assertEqual(self.fetch[FETCH_PATH][1], "0755")

    def test_fetch_runs_first_and_stack_checks_the_stamp_first(self):
        # Was f"{FETCH_PATH} || exit 1" before task 01a2573f: the failure
        # branch now enables (and after a download failure starts) the
        # retry unit, still ending runcmd with exit 1.
        self.assertEqual(runcmd(self.fetch_ud)[0], FETCH_LINE)
        self.assertEqual(runcmd(self.fetch_ud)[1:], runcmd(self.inline_ud))
        unit = self.fetch[STACK_UNIT_PATH][0].split("\n")
        pre = [line for line in unit if line.startswith("ExecStartPre=")]
        self.assertEqual(pre[0], f"ExecStartPre={FETCH_PATH} --check")
        inline_unit = self.inline[STACK_UNIT_PATH][0].split("\n")
        self.assertEqual([line for line in unit if line != pre[0]], inline_unit)

    def test_a_failed_fetch_ends_runcmd(self):
        # cloud-init writes runcmd as ONE sh script: a str entry verbatim, an
        # argv list shell-quoted. With the fetch failing, the script must exit
        # non-zero (cloud-init then reports the runcmd failure) and run
        # nothing after it. Every other entry is replaced by a harmless echo;
        # a fake systemctl logs what the failure branch asks of systemd.
        with tempfile.TemporaryDirectory() as tmp:
            log = os.path.join(tmp, "ran")
            ctl_log = os.path.join(tmp, "systemctl")
            bindir = os.path.join(tmp, "bin")
            os.makedirs(bindir)
            fake = os.path.join(bindir, "systemctl")
            with open(fake, "w", encoding="utf-8") as handle:
                handle.write(FAKE_SYSTEMCTL)
            os.chmod(fake, 0o755)
            env = dict(os.environ, FAKE_SYSTEMCTL_LOG=ctl_log)
            env["PATH"] = bindir + os.pathsep + env["PATH"]

            def run(fetch):
                for path in (log, ctl_log):
                    if os.path.exists(path):
                        os.unlink(path)
                lines = ["#!/bin/sh"]
                for entry in runcmd(self.fetch_ud):
                    if isinstance(entry, str):
                        lines.append(entry.replace(FETCH_PATH, fetch))
                    else:
                        line = f"echo {shlex.quote(shlex.join(entry))} >> {shlex.quote(log)}"
                        lines.append(line)
                script = os.path.join(tmp, "runcmd")
                with open(script, "w", encoding="utf-8") as handle:
                    handle.write("\n".join(lines) + "\n")
                result = subprocess.run(["sh", script], capture_output=True, text=True, env=env)
                calls = []
                if os.path.exists(ctl_log):
                    with open(ctl_log, encoding="utf-8") as handle:
                        calls = handle.read().splitlines()
                return result.returncode, os.path.exists(log), calls

            unit = host_files.RETRY_UNIT_NAME
            # A download failure: enable the retry unit and start it now.
            self.assertEqual(
                run("sh -c 'exit 75'"),
                (1, False, ["daemon-reload", f"enable {unit}", f"start --no-block {unit}"]),
            )
            # A mismatch: enable only; nothing retries this boot.
            self.assertEqual(
                run("sh -c 'exit 65'"), (1, False, ["daemon-reload", f"enable {unit}"])
            )
            # Positive control: with the fetch succeeding, everything runs and
            # the failure branch never calls systemctl.
            rc, ran, calls = run("true")
            self.assertEqual((rc, calls), (0, []))
            with open(log, encoding="utf-8") as handle:
                self.assertEqual(len(handle.read().splitlines()), len(runcmd(self.fetch_ud)) - 1)

    def test_retry_unit_text(self):
        self.assertIn(RETRY_UNIT_PATH, self.fetch)
        self.assertNotIn(RETRY_UNIT_PATH, self.inline)
        self_hosted = write_files(render_user_data(self_hosted_raw(), host_files_ref=FIXTURE_REF))
        self.assertNotIn(RETRY_UNIT_PATH, self_hosted)
        text, perms = self.fetch[RETRY_UNIT_PATH]
        self.assertEqual(perms, "0644")
        lines = text.split("\n")
        self.assertIn(f"ConditionPathExists=!{host_files.OK_STAMP}", lines)
        self.assertIn("Type=oneshot", lines)
        self.assertIn(f"ExecStart={FETCH_PATH} --retry", lines)
        self.assertEqual(unit_values(text, "After"), ["network-online.target"])
        self.assertEqual(unit_values(text, "Wants"), ["network-online.target"])
        self.assertEqual(unit_values(text, "WantedBy"), ["multi-user.target"])
        self.assertEqual(unit_values(text, "Restart"), [], "the bound lives in --retry")
        self.assertEqual(
            unit_values(text, "ExecStartPost"),
            ["-" + shlex.join(e) for e in runcmd(self.fetch_ud)[1:]],
        )
        # The tail ends by starting the stack, as first boot would have.
        self.assertEqual(
            unit_values(text, "ExecStartPost")[-1],
            f"-systemctl start --no-block {templates.STACK_UNIT_NAME}",
        )
        for line in lines:
            self.assertNotIn("%", line)
            self.assertNotIn("$", line)

    def test_retry_unit_starts_nothing_blocking_that_could_wait_on_it(self):
        # ExecStartPost runs inside the retry unit's start job. A blocking
        # start of a unit ordered after it (or after cloud-init's final
        # stage, which waits for multi-user.target and so for this unit)
        # would wait on its own job. No ExecStartPost line may be a blocking
        # `systemctl start` or `restart`; every unit an `enable --now` starts
        # must carry no ordering on the retry unit, cloud-init or the boot
        # targets this unit is part of.
        tail = unit_values(self.fetch[RETRY_UNIT_PATH][0], "ExecStartPost")
        started = []
        for line in tail:
            argv = shlex.split(line[1:])
            if argv[0] != "systemctl":
                continue
            verb = argv[1]
            if verb in ("start", "restart", "reload-or-restart", "try-restart"):
                self.assertIn("--no-block", argv, line)
            if verb == "enable" and "--now" in argv and "--no-block" not in argv:
                started += [a for a in argv[2:] if not a.startswith("-")]
        self.assertTrue(started, "positive control: the worst plan starts timers")
        for name in started:
            with self.subTest(unit=name):
                unit = self.fetch[f"/etc/systemd/system/{name}"][0]
                for key in ("After", "Requires", "BindsTo", "Requisite"):
                    for value in unit_values(unit, key):
                        for bad in ("burrow-host-files", "cloud-", "multi-user.target"):
                            self.assertNotIn(bad, value, f"{name}: {key}={value}")
                self.assertEqual(unit_values(unit, "DefaultDependencies"), [])

    def test_a_string_tail_entry_is_refused(self):
        # A str entry is sh syntax under cloud-init; as an ExecStartPost line
        # systemd would run it differently, so the render refuses it.
        with (
            mock.patch.object(templates, "updater_runcmd", return_value=["echo a && echo b"]),
            self.assertRaises(AssertionError) as ctx,
        ):
            render_user_data(worst_raw(), host_files_ref=FIXTURE_REF)
        self.assertIn("not an argv list", str(ctx.exception))
        # Positive control: the same patch with an argv list renders.
        with mock.patch.object(templates, "updater_runcmd", return_value=[["echo", "a"]]):
            render_user_data(worst_raw(), host_files_ref=FIXTURE_REF)
        for bad in (["echo", "100%"], ["echo", "$HOME"]):
            with self.subTest(entry=bad), self.assertRaises(AssertionError):
                templates.host_files_unit(mock.Mock(name="plan"), [bad])

    def test_fetch_mode_frees_user_data(self):
        self.assertLess(len(self.fetch_ud.encode()), len(self.inline_ud.encode()) - 20_000)

    def test_shellcheck(self):
        if shutil.which("shellcheck") is None:
            self.skipTest("shellcheck is not on PATH")
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "burrow-host-files")
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(self.script)
            result = subprocess.run(["shellcheck", path], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout)


class FetchScriptRun(unittest.TestCase):
    """Run the rendered bin/burrow-host-files against a fake curl and a temp root."""

    # The fetched file the tamper test alters (None: the fourth pin) and the
    # one the rewrite test edits after a good fetch.
    tamper_dest = None
    rewritten_dest = f"{templates.INSTALL_ROOT}/bin/burrow-support-shell"

    @classmethod
    def render(cls, **kwargs):
        """The plan under test: the support size test's worst plan."""
        return render_user_data(worst_raw(), **kwargs)

    @classmethod
    def setUpClass(cls):
        missing = _tools_missing()
        if missing:
            raise unittest.SkipTest(f"needs {', '.join(missing)}")
        inline = write_files(cls.render(host_files_inline=True))
        cls.texts = {
            host_files._abs(rel): inline[host_files._abs(rel)][0]
            for rel, *_ in host_files.BUNDLE
            if host_files._abs(rel) in inline
        }
        fetch = write_files(cls.render(host_files_ref=FIXTURE_REF))
        cls.script = fetch[FETCH_PATH][0]
        cls.retry_unit = fetch[RETRY_UNIT_PATH][0]
        cls.pins = pins(cls.script)

    def victim(self):
        if self.tamper_dest is None:
            return self.pins[3]
        (victim,) = [p for p in self.pins if p[2] == self.tamper_dest]
        return victim

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        self.root = os.path.join(self.tmp, "root")
        self.serve = os.path.join(self.tmp, "serve")
        bindir = os.path.join(self.tmp, "bin")
        os.makedirs(self.root)
        os.makedirs(bindir)
        self.prefix = f"{host_files.default_url_base()}/{FIXTURE_REF}"
        for _sha, _mode, dest, url in self.pins:
            path = os.path.join(self.serve, url[len(self.prefix) + 1 :])
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(self.texts[dest])
        curl = os.path.join(bindir, "curl")
        with open(curl, "w", encoding="utf-8") as handle:
            handle.write(FAKE_CURL)
        os.chmod(curl, 0o755)
        sleep = os.path.join(bindir, "sleep")
        with open(sleep, "w", encoding="utf-8") as handle:
            handle.write(FAKE_SLEEP)
        os.chmod(sleep, 0o755)
        self.curl_log = os.path.join(self.tmp, "curl.log")
        self.sleep_log = os.path.join(self.tmp, "sleep.log")
        self.script_path = os.path.join(self.tmp, "burrow-host-files")
        with open(self.script_path, "w", encoding="utf-8") as handle:
            handle.write(self.script)
        os.chmod(self.script_path, 0o755)
        self.env = dict(os.environ)
        self.env.update(
            PATH=bindir + os.pathsep + os.environ["PATH"],
            FAKE_SERVE=self.serve,
            FAKE_PREFIX=self.prefix,
            FAKE_CURL_LOG=self.curl_log,
            FAKE_COUNTER=os.path.join(self.tmp, "curl.count"),
            FAKE_SLEEP_LOG=self.sleep_log,
        )
        self.env[host_files.ROOT_ENV] = self.root
        self.marker = self.root + host_files.FAILED_MARKER
        self.stamp = self.root + host_files.OK_STAMP
        self.retry_state = self.root + host_files.RETRY_STATE

    def run_script(self, *args, timeout=None, **env):
        e = dict(self.env)
        e.update(env)
        return subprocess.run(
            ["bash", self.script_path, *args],
            env=e,
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    def log_lines(self, path):
        if not os.path.exists(path):
            return []
        with open(path, encoding="utf-8") as handle:
            return handle.read().splitlines()

    def reset_fakes(self):
        for name in ("curl.log", "curl.count", "sleep.log"):
            path = os.path.join(self.tmp, name)
            if os.path.exists(path):
                os.unlink(path)

    def tamper(self):
        """Flip one byte of the victim's served file; return the victim pin."""
        victim = self.victim()
        path = os.path.join(self.serve, victim[3][len(self.prefix) + 1 :])
        with open(path, "rb") as handle:
            data = bytearray(handle.read())
        data[len(data) // 2] ^= 0x01
        with open(path, "wb") as handle:
            handle.write(bytes(data))
        return victim

    def untamper(self, victim):
        path = os.path.join(self.serve, victim[3][len(self.prefix) + 1 :])
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(self.texts[victim[2]])

    def installed(self):
        return [dest for _s, _m, dest, _u in self.pins if os.path.exists(self.root + dest)]

    def test_installs_every_file_byte_identical(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        for _sha, mode, dest, _url in self.pins:
            with self.subTest(dest=dest):
                with open(self.root + dest, encoding="utf-8") as handle:
                    self.assertEqual(handle.read(), self.texts[dest])
                self.assertEqual(os.stat(self.root + dest).st_mode & 0o7777, int(mode, 8))
        self.assertFalse(os.path.exists(self.marker))
        with open(self.stamp, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), f"core {FIXTURE_REF}\n")
        self.assertEqual(self.run_script("--check").returncode, 0)
        self.assertEqual(self.run_script("--verify").returncode, 0)

    def test_tampered_file_refused(self):
        victim = self.tamper()
        # The victim is a file this render fetches, not one it never pins.
        self.assertIn(victim, self.pins)
        result = self.run_script()
        # Was 1 before task 01a2573f: a mismatch now exits EXIT_MISMATCH (65)
        # so --retry can tell it from a download failure and fail closed.
        self.assertEqual(result.returncode, host_files.EXIT_MISMATCH, result.stderr)
        self.assertIn(f"burrow-host-files: FAILED {victim[2]}: sha256 mismatch", result.stderr)
        self.assertIn(f"(want {victim[0]}, got ", result.stderr)
        self.assertTrue(os.path.exists(self.marker))
        with open(self.marker, encoding="utf-8") as handle:
            self.assertIn(f"FAILED {victim[2]}", handle.read())
        self.assertEqual(self.installed(), [], "all or nothing: no file may land")
        self.assertFalse(os.path.exists(self.stamp), "no stamp after a failed fetch")
        # The start check refuses and names the tampered file, not the first missing one.
        check = self.run_script("--check")
        self.assertEqual(check.returncode, 1)
        self.assertIn(f"refusing to start: burrow-host-files: FAILED {victim[2]}:", check.stderr)

    def test_fetch_failure_refused(self):
        result = self.run_script(FAKE_EXIT="22")
        # Was 1 before task 01a2573f: a download failure now exits
        # EXIT_TRANSPORT (75), the one failure --retry tries again.
        self.assertEqual(result.returncode, host_files.EXIT_TRANSPORT)
        self.assertIn(f"FAILED {self.pins[0][2]}: download failed", result.stderr)
        self.assertTrue(os.path.exists(self.marker))
        self.assertEqual(self.installed(), [])
        self.assertFalse(os.path.exists(self.stamp))
        self.assertEqual(self.run_script("--check").returncode, 1)

    def test_rewritten_file_still_starts_and_verify_reports_it(self):
        # A legitimate later rewrite (support enable-host from a newer
        # installer) must not stop a restart; --verify, the manual
        # diagnostic, still reports it.
        self.assertEqual(self.run_script().returncode, 0)
        shell = self.rewritten_dest
        self.assertIn(shell, [p[2] for p in self.pins])
        with open(self.root + shell, "a", encoding="utf-8") as handle:
            handle.write("# a newer installer changed this line\n")
        self.assertEqual(self.run_script("--check").returncode, 0, "the stack must still start")
        verify = self.run_script("--verify")
        self.assertEqual(verify.returncode, 1)
        self.assertIn(f"FAILED {shell}: sha256 mismatch", verify.stderr)

    def test_start_check_refuses_when_the_fetch_never_ran(self):
        check = self.run_script("--check")
        self.assertEqual(check.returncode, 1)
        self.assertIn("no completed fetch", check.stderr)
        self.assertIn(host_files.OK_STAMP, check.stderr)

    def test_a_rerun_never_leaves_both_stamps(self):
        def stamps():
            return (os.path.exists(self.stamp), os.path.exists(self.marker))

        self.assertEqual(self.run_script().returncode, 0)
        self.assertEqual(stamps(), (True, False))
        # Was 1 before task 01a2573f: a download failure exits EXIT_TRANSPORT.
        self.assertEqual(self.run_script(FAKE_EXIT="22").returncode, host_files.EXIT_TRANSPORT)
        self.assertEqual(stamps(), (False, True))
        self.assertEqual(self.run_script().returncode, 0)
        self.assertEqual(stamps(), (True, False))
        self.assertFalse(os.path.exists(self.stamp + ".tmp"))

    def test_download_failure_exits_transport_code(self):
        result = self.run_script(FAKE_EXIT="22")
        self.assertEqual(result.returncode, 75, result.stderr)
        with open(self.marker, encoding="utf-8") as handle:
            self.assertIn("download failed", handle.read())
        self.assertFalse(os.path.exists(self.stamp))

    def test_mismatch_exits_mismatch_code(self):
        self.tamper()
        result = self.run_script()
        self.assertEqual(result.returncode, 65, result.stderr)
        with open(self.marker, encoding="utf-8") as handle:
            self.assertIn("sha256 mismatch", handle.read())
        self.assertEqual(self.installed(), [], "all or nothing: no file may land")
        self.assertFalse(os.path.exists(self.stamp))

    def test_retry_recovers_after_transient_failures(self):
        result = self.run_script("--retry", FAKE_FAIL_FIRST="3", timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(os.path.exists(self.stamp))
        self.assertFalse(os.path.exists(self.marker))
        self.assertFalse(os.path.exists(self.retry_state))
        self.assertEqual(self.log_lines(self.sleep_log), ["30", "60", "120"])
        for _sha, _mode, dest, _url in self.pins:
            with self.subTest(dest=dest):
                with open(self.root + dest, encoding="utf-8") as handle:
                    self.assertEqual(handle.read(), self.texts[dest])
        # The stack is allowed to start.
        self.assertEqual(self.run_script("--check").returncode, 0)
        self.assertIn("attempt 1 of 24 failed: burrow-host-files: FAILED", result.stderr)
        self.assertIn("next attempt in 30s at", result.stderr)

    def test_retry_stops_on_mismatch(self):
        self.tamper()
        result = self.run_script("--retry", timeout=60)
        self.assertEqual(result.returncode, 65, result.stderr)
        self.assertEqual(self.log_lines(self.sleep_log), [], "a mismatch never sleeps")
        self.assertEqual(len(self.log_lines(self.curl_log)), len(self.pins), "one attempt only")
        self.assertFalse(os.path.exists(self.stamp))
        with open(self.marker, encoding="utf-8") as handle:
            self.assertIn("sha256 mismatch", handle.read())
        self.assertEqual(self.run_script("--check").returncode, 1)

    def test_retry_is_bounded(self):
        result = self.run_script("--retry", FAKE_EXIT="22", timeout=60)
        self.assertEqual(result.returncode, 75, result.stderr)
        delays = [int(d) for d in self.log_lines(self.sleep_log)]
        expected, d = [], host_files.RETRY_BASE_DELAY
        for _ in range(host_files.RETRY_MAX_ATTEMPTS - 1):
            expected.append(d)
            d = min(d * 2, host_files.RETRY_MAX_DELAY)
        self.assertEqual(delays[:7], [30, 60, 120, 240, 480, 900, 900])
        self.assertEqual(delays, expected)
        self.assertEqual(len(delays), host_files.RETRY_MAX_ATTEMPTS - 1)
        self.assertEqual(max(delays), host_files.RETRY_MAX_DELAY)
        # The first file fails each attempt, so curl runs once per attempt.
        self.assertEqual(len(self.log_lines(self.curl_log)), host_files.RETRY_MAX_ATTEMPTS)
        self.assertIn("gave up after 24 attempts", self.log_lines(self.retry_state)[-1])
        self.assertFalse(os.path.exists(self.stamp))

    def test_retry_with_marker_present_retries(self):
        # A reboot after a failed first boot: the marker is present, the
        # stamp absent; --retry fetches afresh and clears the marker.
        self.assertEqual(self.run_script(FAKE_EXIT="22").returncode, 75)
        self.assertTrue(os.path.exists(self.marker))
        self.reset_fakes()
        result = self.run_script("--retry", timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(os.path.exists(self.stamp))
        self.assertFalse(os.path.exists(self.marker))
        # From a MISMATCH marker: one fresh attempt, which succeeds on good bytes.
        os.unlink(self.stamp)
        victim = self.tamper()
        self.assertEqual(self.run_script().returncode, 65)
        with open(self.marker, encoding="utf-8") as handle:
            self.assertIn("sha256 mismatch", handle.read())
        self.untamper(victim)
        self.reset_fakes()
        result = self.run_script("--retry", timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.log_lines(self.curl_log)), len(self.pins))
        self.assertEqual(self.log_lines(self.sleep_log), [])
        self.assertTrue(os.path.exists(self.stamp))
        self.assertFalse(os.path.exists(self.marker))

    def test_retry_with_stamp_present_fetches_nothing(self):
        self.assertEqual(self.run_script().returncode, 0)
        before = os.stat(self.stamp)
        with open(self.stamp, encoding="utf-8") as handle:
            text = handle.read()
        self.reset_fakes()
        result = self.run_script("--retry", FAKE_EXIT="22", timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log_lines(self.curl_log), [])
        after = os.stat(self.stamp)
        self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
        with open(self.stamp, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), text)

    def test_rendered_unit_reboot_retries(self):
        # Ties the RENDERED retry unit to the script's behaviour: a failed
        # first boot leaves the unit's condition true; its ExecStart, run as
        # systemd would on the next boot, completes the fetch; the condition
        # is then false, so later boots skip the unit.
        (condition,) = unit_values(self.retry_unit, "ConditionPathExists")
        self.assertTrue(condition.startswith("!"))
        guarded = self.root + condition[1:]

        def would_run():
            return not os.path.exists(guarded)

        self.assertEqual(self.run_script(FAKE_EXIT="22").returncode, 75)
        self.assertTrue(os.path.exists(self.marker))
        self.assertTrue(would_run())
        (exec_start,) = unit_values(self.retry_unit, "ExecStart")
        argv = shlex.split(exec_start)
        self.assertEqual(argv[0], FETCH_PATH)
        self.reset_fakes()
        result = self.run_script(*argv[1:], timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(os.path.exists(self.stamp))
        self.assertFalse(os.path.exists(self.marker))
        self.assertFalse(would_run())

    def test_unknown_argument_is_refused(self):
        self.assertEqual(self.run_script("--bogus").returncode, 2)
        self.assertEqual(stat_or_none(self.stamp), None)

    def test_verify_refuses_missing_and_changed(self):
        self.assertEqual(self.run_script().returncode, 0)
        changed, missing = self.pins[0][2], self.pins[-1][2]
        with open(self.root + changed, "a", encoding="utf-8") as handle:
            handle.write("# edited\n")
        result = self.run_script("--verify")
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"FAILED {changed}: sha256 mismatch", result.stderr)
        with open(self.root + changed, "w", encoding="utf-8") as handle:
            handle.write(self.texts[changed])
        self.assertEqual(self.run_script("--verify").returncode, 0)
        os.unlink(self.root + missing)
        result = self.run_script("--verify")
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"FAILED {missing}: missing", result.stderr)
        self.assertFalse(os.path.exists(self.marker), "--verify reports; it writes no marker")

    def test_verify_before_any_fetch_refuses(self):
        result = self.run_script("--verify")
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"FAILED {self.pins[0][2]}: missing", result.stderr)


def release_shaped_raw():
    """The provisioning service's worst manifest shape (test_user_data_size's
    release_manifest: customer, transcription on, registry auth): hosted, no
    [support], no [backup]."""
    from test_user_data_size import release_manifest

    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "install.toml")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(release_manifest(canary=False, transcription=True, public=False))
        return load(path)


class HostedFetchScriptRun(FetchScriptRun):
    """FetchScriptRun against a hosted render with no [support] (task 01a2566c):
    the same all-or-nothing check and stamp, over its smaller BUNDLE subset."""

    tamper_dest = f"{templates.INSTALL_ROOT}/bin/burrow-migrate"
    rewritten_dest = f"{templates.INSTALL_ROOT}/bin/burrow-update"

    @classmethod
    def render(cls, **kwargs):
        from test_user_data_size import LINK_TOKEN

        with tempfile.TemporaryDirectory() as tmp:
            supplied = os.path.join(tmp, "customer-secrets.env")
            with open(supplied, "w", encoding="utf-8") as handle:
                handle.write(f"BURROW_CLOUD_LINK_TOKEN={LINK_TOKEN}\n")
            return render_user_data(release_shaped_raw(), customer_secrets=supplied, **kwargs)

    def test_hosted_render_fetches_only_its_bundle_subset(self):
        # No support scripts. A hosted install without a [backup] table still
        # renders the backup scripts (hosted backup is the default), so they
        # are fetched too.
        root = templates.INSTALL_ROOT
        self.assertEqual(
            [p[2] for p in self.pins],
            [
                f"{root}/bin/burrow-update",
                f"{root}/bin/burrow-migrate",
                f"{root}/bin/burrow-backup",
                f"{root}/bin/burrow-restore-drill",
                f"{root}/bin/burrow-recover-uploads",
                "/etc/sudoers.d/burrow-agents",
                "/etc/systemd/system/burrow-agent-host.service",
                "/etc/systemd/system/burrow-agent@.service",
            ],
        )


class FetchScriptUnchanged(unittest.TestCase):
    """The fetch script's all-or-nothing sha256 check and host-files.ok stamp
    stay exactly as they were (task 01a2566c widened who fetches, not how)."""

    # Re-measured for task 01a2573f on its branch (first commit on top of
    # core main 79f372a0d) under Python 3.12.14.
    # It moved deliberately from b2152bbec8458131b109f8ee92b66631e5af43d0029f69be02500806c74dc3bc
    # (core main 8dd0f5df1, unchanged through 79f372a0d): fail() now exits 75
    # for a download failure and 65 for a sha256 mismatch, and --retry was
    # added. The download, hash, install and stamp steps are otherwise
    # byte-unchanged; test_fetch_region_unchanged_but_for_fail_kinds pins
    # that. Any edit to the download, hash, install or stamp logic of
    # fetch_script moves it.
    GOLDEN_DIGEST = "8b8ab1e187de240394adecbd5c5447263430774d572c9eb56e8f373a732c73b7"

    # The fetch path of the script rendered by core main 79f372a0d for
    # script() below: from the fetch's `rm -f "$stamp"` up to the closing
    # `echo "burrow-host-files: installed`. Frozen; never regenerate it.
    MAIN_FETCH_REGION = (
        'rm -f "$stamp"\n'
        'mkdir -p "$root/opt/burrow"\n'
        'tmp=$(mktemp -d "$root/opt/burrow/.host-files.XXXXXX")\n'
        "trap 'rm -rf \"$tmp\"' EXIT\n"
        "owner=(-o root -g root)\n"
        'if [ -n "$root" ]; then\n'
        "  owner=()\n"
        "fi\n"
        "i=0\n"
        'for entry in "${files[@]}"; do\n'
        '  read -r want mode dest url <<<"$entry"\n'
        "  i=$((i + 1))\n"
        "  if ! curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \\\n"
        "    --retry 8 --retry-delay 5 --retry-all-errors --max-time 60 \\\n"
        '    --output "$tmp/$i" "$url" 2>"$tmp/err"; then\n'
        '    fail "$dest: download failed: $(tail -n 1 "$tmp/err") (want $want, got none) from $url"\n'
        "  fi\n"
        "done\n"
        "i=0\n"
        'for entry in "${files[@]}"; do\n'
        '  read -r want mode dest url <<<"$entry"\n'
        "  i=$((i + 1))\n"
        "  got=$(sha256sum \"$tmp/$i\" | cut -d' ' -f1)\n"
        '  if [ "$got" != "$want" ]; then\n'
        '    fail "$dest: sha256 mismatch (want $want, got $got) from $url"\n'
        "  fi\n"
        "done\n"
        "i=0\n"
        'for entry in "${files[@]}"; do\n'
        '  read -r want mode dest url <<<"$entry"\n'
        "  i=$((i + 1))\n"
        '  mkdir -p "$(dirname "$root$dest")"\n'
        '  install ${owner[@]+"${owner[@]}"} -m "$mode" "$tmp/$i" "$root$dest"\n'
        "done\n"
        "# Every file is in place: clear an earlier failure, then write the stamp\n"
        "# atomically (a reader never sees a partial one).\n"
        'rm -f "$marker"\n'
        'mkdir -p "${stamp%/*}"\n'
        "printf 'core 0000000000000000000000000000000000000000\n"
        '\' >"$stamp.tmp"\n'
        'mv -f "$stamp.tmp" "$stamp"\n'
    )

    @staticmethod
    def script():
        return host_files.fetch_script(
            [
                (
                    "a" * 64,
                    "0755",
                    "/opt/burrow/bin/burrow-update",
                    "https://example.test/x/" + "0" * 40 + "/u",
                )
            ],
            "0" * 40,
        )

    def test_fetch_script_digest(self):
        self.assertEqual(hashlib.sha256(self.script().encode()).hexdigest(), self.GOLDEN_DIGEST)

    def test_fetch_region_unchanged_but_for_fail_kinds(self):
        script = self.script()
        # The fetch path's own stamp removal: the one in fail() is indented.
        self.assertEqual(script.count('\nrm -f "$stamp"\n'), 1)
        start = script.index('\nrm -f "$stamp"\n') + 1
        end = script.index('echo "burrow-host-files: installed')
        region = script[start:end]
        # The only difference from main: the kind argument on the two fetch
        # failures, one each.
        kinds = {
            ' from $url" transport\n': ' from $url"\n',
            ' from $url" mismatch\n': ' from $url"\n',
        }
        for tagged, plain in kinds.items():
            self.assertEqual(region.count(tagged), 1, tagged)
            region = region.replace(tagged, plain)
        self.assertEqual(region, self.MAIN_FETCH_REGION)

    def test_constants(self):
        self.assertEqual(host_files.OK_STAMP, "/var/lib/burrow/host-files.ok")
        self.assertEqual(host_files.RETRY_STATE, "/var/lib/burrow/host-files.retry")
        self.assertEqual(host_files.EXIT_MISMATCH, 65)
        self.assertEqual(host_files.EXIT_TRANSPORT, 75)
        self.assertEqual(host_files.RETRY_MAX_ATTEMPTS, 24)
        self.assertEqual(host_files.RETRY_BASE_DELAY, 30)
        self.assertEqual(host_files.RETRY_MAX_DELAY, 900)
        self.assertEqual(host_files.FAILED_MARKER, "/var/lib/burrow/host-files.failed")
        self.assertEqual(host_files.FETCH_BIN, "bin/burrow-host-files")
        self.assertEqual(host_files.ROOT_ENV, "BURROW_HOST_FILES_ROOT")


class GateAndResolution(unittest.TestCase):
    def test_non_fetch_renders_unchanged(self):
        # The non-hosted, non-support goldens render without fetch mode
        # whatever the ref: fetch mode applies only to hosted and support
        # renders (do-droplet-meetings-relay is hosted). The ref only names
        # the commit the updater stub fetches from (task 01a25c59 stage 3).
        import test_render

        for case, path in sorted(test_render.GOLDEN_CASES.items()):
            if case in ("do-droplet-support", "do-droplet-meetings-relay"):
                continue
            with self.subTest(case=case):
                redacted = build(
                    test_render.manifest_from(path),
                    registry_auth=test_render.GOLDEN_REGISTRY_AUTH.get(case),
                    customer_secrets=test_render.GOLDEN_CUSTOMER_SECRETS.get(case),
                    host_files_ref=FIXTURE_REF,
                ).redacted()
                ud = test_render.decode_gz_entries(redacted["user-data"])
                self.assertIn(FIXTURE_REF, ud)  # positive control: the stub names it
                ud = ud.replace(FIXTURE_REF, test_render.GOLDEN_HOST_FILES_REF)
                with open(
                    os.path.join(test_render.GOLDEN, case, "user-data"), encoding="utf-8"
                ) as handle:
                    self.assertEqual(ud, handle.read())
                self.assertNotIn(host_files.FETCH_BIN, ud)

    def test_preloaded_support_render_stays_inline(self):
        raw = worst_raw()
        raw["images"]["source"] = "preloaded"
        ud = render_user_data(raw, host_files_ref=FIXTURE_REF)
        self.assertNotIn(host_files.FETCH_BIN, ud)
        self.assertIn(f"{templates.INSTALL_ROOT}/bin/burrow-update", write_files(ud))

    def test_ref_resolution(self):
        self.assertEqual(host_files.resolve_ref(FIXTURE_REF), FIXTURE_REF)
        for bad in ("main", FIXTURE_REF[:12], FIXTURE_REF.upper()):
            with self.subTest(ref=bad), self.assertRaises(RenderError) as ctx:
                host_files.resolve_ref(bad)
            self.assertEqual(ctx.exception.code, "invalid_value")
        with tempfile.TemporaryDirectory() as tmp:
            core_ref = os.path.join(tmp, "CORE_REF")
            with open(core_ref, "w", encoding="utf-8") as handle:
                handle.write("fedcba9876543210fedcba9876543210fedcba98\n")
            with mock.patch.object(host_files, "CORE_REF_FILE", core_ref):
                self.assertEqual(
                    host_files.resolve_ref(), "fedcba9876543210fedcba9876543210fedcba98"
                )
                # An explicit ref wins over the file.
                self.assertEqual(host_files.resolve_ref(FIXTURE_REF), FIXTURE_REF)
            absent = os.path.join(tmp, "absent")
            with (
                mock.patch.object(host_files, "CORE_REF_FILE", absent),
                mock.patch.object(host_files, "_git_repo", return_value=False),
            ):
                with self.assertRaises(RenderError) as ctx:
                    host_files.resolve_ref()
                self.assertEqual(ctx.exception.code, "host_files_ref_required")
                self.assertEqual(ctx.exception.path, "--host-files-ref")
                # The render refuses too, but only when fetch mode applies:
                # a support render, and a hosted one without [support].
                with self.assertRaises(RenderError) as ctx:
                    render_user_data(worst_raw())
                self.assertEqual(ctx.exception.code, "host_files_ref_required")
                with self.assertRaises(RenderError) as ctx:
                    render_user_data(hosted_raw())
                self.assertEqual(ctx.exception.code, "host_files_ref_required")
                self.assertNotIn(host_files.FETCH_BIN, render_user_data(self_hosted_raw()))

    def test_hosted_render_without_a_ref_fails_and_never_falls_back_to_inline(self):
        # Inline is the shape that left a hosted render under 5 KB of headroom,
        # so a hosted render whose ref cannot be resolved refuses outright.
        with tempfile.TemporaryDirectory() as tmp:
            with (
                mock.patch.object(host_files, "CORE_REF_FILE", os.path.join(tmp, "absent")),
                mock.patch.object(host_files, "_git_repo", return_value=False),
            ):
                for render, raw in (
                    (render_user_data, hosted_raw()),
                    (render_release, release_raw()),
                ):
                    with self.subTest(backup=raw.get("backup")):
                        with self.assertRaises(RenderError) as ctx:
                            render(raw)
                        self.assertEqual(ctx.exception.code, "host_files_ref_required")
                        self.assertEqual(ctx.exception.path, "--host-files-ref")
                        self.assertIn("a hosted render", ctx.exception.message)

    def test_hosted_render_without_support_fetches(self):
        backup = ("bin/burrow-backup", "bin/burrow-restore-drill", "bin/burrow-recover-uploads")
        for name, render, raw, extra in (
            ("release-shaped", render_release, release_raw(), ()),
            ("hosted with backup", render_user_data, hosted_raw(), backup),
        ):
            with self.subTest(render=name):
                self.assertNotIn("support", raw)
                ud = render(raw, host_files_ref=FIXTURE_REF)
                inline_ud = render(raw, host_files_inline=True)
                inline = write_files(inline_ud)
                files = write_files(ud)
                self.assertIn(FETCH_PATH, files)
                self.assertEqual(runcmd(ud)[0], FETCH_LINE)
                self.assertIn(RETRY_UNIT_PATH, files)
                self.assertIn(f"ExecStartPre={FETCH_PATH} --check", files[STACK_UNIT_PATH][0])
                fetched = {dest for _sha, _mode, dest, _url in pins(files[FETCH_PATH][0])}
                for rel in ("bin/burrow-update", "bin/burrow-migrate", *extra):
                    dest = f"{templates.INSTALL_ROOT}/{rel}"
                    self.assertIn(dest, inline, "positive control: inline carries it")
                    self.assertNotIn(dest, files)
                    self.assertIn(dest, fetched)
                for _sha, _mode, dest, url in pins(files[FETCH_PATH][0]):
                    self.assertIn(f"/{FIXTURE_REF}/", url)
                    # Each fetched entry is exactly what the inline render carries.
                    self.assertEqual(_sha, hashlib.sha256(inline[dest][0].encode()).hexdigest())
                self.assertLess(len(ud), len(inline_ud))

    def test_self_hosted_render_without_support_is_unchanged(self):
        # hosted = false, no [support]: a ref changes nothing (generated
        # secret values aside, which differ per render and are redacted).
        raw = self_hosted_raw()
        with tempfile.TemporaryDirectory() as tmp:
            supplied = os.path.join(tmp, "customer.env")
            with open(supplied, "w", encoding="utf-8") as handle:
                handle.write(CUSTOMER_SECRETS)

            def redacted(**kwargs):
                rendered = build(
                    valid(raw), registry_auth=REGISTRY_AUTH, customer_secrets=supplied, **kwargs
                )
                return rendered.redacted()["user-data"]

            inline = redacted(host_files_inline=True)
            # With a core commit only bin/burrow-update changes: it is the
            # stub that fetches the full updater (task 01a25c59 stage 3).
            with_ref = write_files(redacted(host_files_ref=FIXTURE_REF))
            updater = f"{templates.INSTALL_ROOT}/{templates.UPDATER_BIN}"
            stub = templates.updater_stub_script(FIXTURE_REF, host_files.default_url_base())
            self.assertEqual(with_ref.pop(updater)[0], stub)
            full = write_files(inline)
            self.assertEqual(full.pop(updater)[0], templates.updater_script())
            # The stub cannot write the agent host's copy routine at boot (the
            # full updater does: --write-agent-host-install), so a stub render
            # carries it (task 01a27828).
            routine = f"{templates.INSTALL_ROOT}/bin/{agents.INSTALL_SCRIPT}"
            self.assertEqual(with_ref.pop(routine)[0], agents.install_script())
            self.assertNotIn(routine, full)
            self.assertEqual(with_ref, full)
            with (
                mock.patch.object(host_files, "CORE_REF_FILE", os.path.join(tmp, "absent")),
                mock.patch.object(host_files, "_git_repo", return_value=False),
            ):
                # No CORE_REF and no git (a release tarball): it still renders.
                self.assertEqual(redacted(), inline)
        self.assertNotIn(host_files.FETCH_BIN, inline)
        self.assertIn(f"{templates.INSTALL_ROOT}/bin/burrow-update", write_files(inline))

    def test_preloaded_hosted_render_stays_inline(self):
        raw = release_raw()
        raw["images"]["source"] = "preloaded"
        ud = render_release(raw, host_files_ref=FIXTURE_REF)
        self.assertNotIn(host_files.FETCH_BIN, ud)
        self.assertIn(f"{templates.INSTALL_ROOT}/bin/burrow-update", write_files(ud))

    def test_self_check_refuses_a_ref_whose_files_differ(self):
        if not host_files._git_repo():
            self.skipTest("no git checkout (the installer CI container has none)")
        result = subprocess.run(
            ["git", "-C", REPO, "rev-parse", "HEAD"], capture_output=True, text=True
        )
        ref = result.stdout.strip()
        repo_path = host_files.BUNDLE[0][1]
        with self.assertRaises(RenderError) as ctx:
            host_files.self_check(ref, {repo_path: "not the committed bytes\n"})
        self.assertEqual(ctx.exception.code, "host_files_ref_mismatch")
        self.assertEqual(ctx.exception.path, repo_path)
        # An unknown commit (a fixture ref) is skipped: the boot fetch still checks.
        host_files.self_check(FIXTURE_REF, {repo_path: "anything\n"})

    def test_https_only_url_base(self):
        self.assertTrue(host_files.default_url_base().startswith("https://"))
        self.assertEqual(
            host_files.resolve_url_base("https://mirror.example.test/core/"),
            "https://mirror.example.test/core",
        )
        for bad in ("http://mirror.example.test/core", "ftp://x", "file:///srv", "https://"):
            with self.subTest(base=bad), self.assertRaises(RenderError) as ctx:
                host_files.resolve_url_base(bad)
            self.assertEqual(ctx.exception.path, "--host-files-url-base")
        ud = render_user_data(
            worst_raw(),
            host_files_ref=FIXTURE_REF,
            host_files_url_base="https://mirror.example.test/core",
        )
        for _sha, _mode, _dest, url in pins(write_files(ud)[FETCH_PATH][0]):
            self.assertTrue(url.startswith(f"https://mirror.example.test/core/{FIXTURE_REF}/"))


if __name__ == "__main__":
    unittest.main()
