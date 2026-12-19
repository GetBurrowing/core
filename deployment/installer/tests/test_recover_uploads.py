"""bin/burrow-recover-uploads (core task 01a15070 stage 3).

Images before the fix kept chat uploads in an anonymous volume, which every
`compose down` (and the first recreate onto the fixed image) left dangling.
The recovery script lists dangling volumes that look like an uploads root and,
on `--copy VOL`, copies one into the core-data volume under chat_uploads/
without replacing anything already there. It never deletes a volume.

The script runs for real here with a fake `docker` on PATH that records every
argv and stands in for the helper container: temp dirs are the volumes.
"""

import hashlib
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
sys.path.insert(0, INSTALLER)

RECOVER_SH = os.path.join(INSTALLER, "backup", "burrow-recover-uploads.sh")

CORE = "fixture_core-data"
ANON = "a" * 64  # an anonymous volume holding uploads
NOT_UPLOADS = "b" * 64  # dangling, but not an uploads root
UPLOAD_DIRS = ("chat", "files", "agent-avatars", "install-branding", "prototypes")

# Strings no recorded docker call and no line of the script may contain.
FORBIDDEN = ("volume rm", "prune", "rm -")

# Emulates the helper container. The no-clobber decision is taken from the
# script's own cp flags, so dropping -n really does clobber here.
FAKE_DOCKER = r"""
import json, os, shutil, sys
args = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps(args) + "\n")
vols = os.environ["FAKE_VOLUMES"]
if args[:3] == ["volume", "ls", "-qf"] and args[3:] == ["dangling=true"]:
    for name in os.environ["FAKE_DANGLING"].split():
        print(name)
    sys.exit(0)
if args[:2] == ["volume", "inspect"]:
    sys.exit(0 if os.path.isdir(os.path.join(vols, args[2])) else 1)
if args[:1] == ["run"]:
    mounts = {}
    for i, a in enumerate(args):
        if a == "-v":
            name, point = args[i + 1].split(":")[:2]
            mounts[point] = os.path.join(vols, name)
    script = args[args.index("-c") + 1]
    src = mounts["/src"]
    if "/dst" not in mounts:
        found = any(os.path.isdir(os.path.join(src, d)) for d in os.environ["UPLOAD_DIRS"].split())
        if found:
            n = sum(len(f) for _r, _d, f in os.walk(src))
            print("files %d kib 4 newest 2026-01-01T00:00:00Z" % n)
        sys.exit(0)
    noclobber = "cp -an " in script or "cp -n" in script
    dst = os.path.join(mounts["/dst"], "chat_uploads")
    copied = skipped = 0
    for root, _dirs, files in os.walk(src):
        for f in files:
            rel = os.path.relpath(os.path.join(root, f), src)
            target = os.path.join(dst, rel)
            if os.path.exists(target) and noclobber:
                skipped += 1
                continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copy2(os.path.join(root, f), target)
            copied += 1
    print("copied %d skipped %d failed 0" % (copied, skipped))
    sys.exit(0)
if args[:2] == ["volume", "rm"]:
    shutil.rmtree(os.path.join(vols, args[2]))
    sys.exit(0)
sys.stderr.write("fake docker: unexpected %r\n" % (args,)); sys.exit(64)
"""


def write(path, text="x"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def tree_digest(root):
    h = hashlib.sha256()
    for dirpath, dirnames, filenames in sorted(os.walk(root)):
        dirnames.sort()
        h.update(os.path.relpath(dirpath, root).encode())
        for name in sorted(filenames):
            h.update(name.encode())
            with open(os.path.join(dirpath, name), "rb") as handle:
                h.update(handle.read())
    return h.hexdigest()


class RecoverUploads(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="recover-uploads-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin)
        docker = os.path.join(self.bin, "docker")
        with open(docker, "w", encoding="utf-8") as handle:
            handle.write(f"#!{sys.executable}\n{FAKE_DOCKER}")
        os.chmod(docker, 0o755)
        self.vols = os.path.join(self.tmp, "volumes")
        anon = os.path.join(self.vols, ANON)
        write(os.path.join(anon, "files", "s", "one.txt"), "old one")
        write(os.path.join(anon, "files", "s", "two.txt"), "two")
        write(os.path.join(anon, "agent-avatars", "x", "face.png"), "face")
        write(os.path.join(self.vols, NOT_UPLOADS, "pgdata", "PG_VERSION"), "16")
        # core-data already holds a DIFFERENT one.txt: it must survive.
        write(os.path.join(self.vols, CORE, "chat_uploads", "files", "s", "one.txt"), "keep")
        self.conf = os.path.join(self.tmp, "backup.conf")
        write(self.conf, f"STATUS_VOLUME={CORE}\nHELPER_IMAGE=fixture-helper\n")
        self.log = os.path.join(self.tmp, "docker.log")
        self.env = {
            "PATH": self.bin + os.pathsep + "/usr/bin:/bin",
            "BURROW_BACKUP_CONF": self.conf,
            "FAKE_VOLUMES": self.vols,
            "FAKE_DANGLING": f"{NOT_UPLOADS} {ANON} {CORE}",
            "FAKE_LOG": self.log,
            "UPLOAD_DIRS": " ".join(UPLOAD_DIRS),
            "LC_ALL": "C",
        }

    def run_script(self, *argv, **env):
        return subprocess.run(
            ["bash", RECOVER_SH, *argv],
            env={**self.env, **env},
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as handle:
            return [json.loads(line) for line in handle]

    def assert_no_forbidden_call(self):
        calls = self.calls()
        self.assertTrue(calls, "positive control: docker was called")
        for call in calls:
            joined = " ".join(call)
            for bad in FORBIDDEN:
                self.assertNotIn(bad, joined, call)

    def core_file(self, *rel):
        return os.path.join(self.vols, CORE, "chat_uploads", *rel)

    # -- list mode -------------------------------------------------------

    def test_list_shows_only_uploads_roots_and_writes_nothing(self):
        before = tree_digest(self.vols)
        proc = self.run_script()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        out = proc.stdout.splitlines()
        self.assertIn(f"{ANON} files 3 kib 4 newest 2026-01-01T00:00:00Z", out)
        self.assertFalse([line for line in out if line.startswith(NOT_UPLOADS)], out)
        self.assertIn("candidates 1", out)
        self.assertIn(f"copy target: {CORE} (chat_uploads/)", out)
        self.assertEqual(tree_digest(self.vols), before, "list mode changed a volume")
        runs = [c for c in self.calls() if c[:1] == ["run"]]
        # Positive control: both non-core dangling volumes were inspected.
        self.assertEqual(len(runs), 2, runs)
        for call in runs:
            mounts = [call[i + 1] for i, a in enumerate(call) if a == "-v"]
            self.assertEqual(len(mounts), 1, call)
            self.assertTrue(mounts[0].endswith(":/src:ro"), call)
            self.assertNotIn("cp ", call[call.index("-c") + 1])
        # Only reads: ls, and run with a read-only mount.
        for call in self.calls():
            self.assertIn(call[:2], (["volume", "ls"], ["run", "--rm=true"]), call)
        self.assert_no_forbidden_call()

    # -- copy mode -------------------------------------------------------

    def test_copy_is_no_clobber_and_reports_counts(self):
        proc = self.run_script("--copy", ANON)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("copied 2 skipped 1 failed 0", proc.stdout.splitlines())
        self.assertEqual(read(self.core_file("files", "s", "one.txt")), "keep")
        self.assertEqual(read(self.core_file("files", "s", "two.txt")), "two")
        self.assertEqual(read(self.core_file("agent-avatars", "x", "face.png")), "face")
        # The source volume is still there, untouched.
        self.assertEqual(read(os.path.join(self.vols, ANON, "files", "s", "one.txt")), "old one")
        (copy_run,) = [c for c in self.calls() if c[:1] == ["run"] and f"{CORE}:/dst" in c]
        self.assertIn(f"{ANON}:/src:ro", copy_run)
        script = copy_run[copy_run.index("-c") + 1]
        self.assertRegex(script, r"\bcp -an\b")
        self.assertIn("chown 1000:1000", script)
        self.assert_no_forbidden_call()

    def test_copy_twice_skips_everything_the_second_time(self):
        self.assertEqual(self.run_script("--copy", ANON).returncode, 0)
        proc = self.run_script("--copy", ANON)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("copied 0 skipped 3 failed 0", proc.stdout.splitlines())

    def test_copy_refuses_without_the_core_data_volume(self):
        shutil.rmtree(os.path.join(self.vols, CORE))
        proc = self.run_script("--copy", ANON)
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn(f"core-data volume {CORE} not found", proc.stderr)
        self.assertFalse([c for c in self.calls() if c[:1] == ["run"]], self.calls())

    def test_copy_refuses_with_no_core_data_name(self):
        os.unlink(self.conf)
        proc = self.run_script("--copy", ANON)
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("BURROW_CORE_DATA_VOLUME", proc.stderr)
        self.assertEqual(self.calls(), [])

    def test_env_names_the_core_data_volume_over_backup_conf(self):
        other = "fixture2_core-data"
        os.makedirs(os.path.join(self.vols, other))
        proc = self.run_script("--copy", ANON, BURROW_CORE_DATA_VOLUME=other)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(
            read(os.path.join(self.vols, other, "chat_uploads", "files", "s", "one.txt")),
            "old one",
        )
        self.assertEqual(read(self.core_file("files", "s", "one.txt")), "keep")

    def test_copy_refuses_a_volume_that_is_not_an_uploads_root(self):
        proc = self.run_script("--copy", NOT_UPLOADS)
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertIn("does not look like an uploads root", proc.stderr)
        self.assertFalse([c for c in self.calls() if f"{CORE}:/dst" in c], self.calls())

    def test_copy_refuses_the_core_data_volume_itself(self):
        proc = self.run_script("--copy", CORE)
        self.assertEqual(proc.returncode, 2, proc.stdout + proc.stderr)
        self.assertFalse([c for c in self.calls() if c[:1] == ["run"]], self.calls())

    def test_bad_arguments_print_usage(self):
        for argv in (("--copy",), ("--nope",), ("--copy", ANON, "extra")):
            with self.subTest(argv=argv):
                proc = self.run_script(*argv)
                self.assertEqual(proc.returncode, 64)
                self.assertIn("usage:", proc.stderr)
        self.assertEqual(self.calls(), [])


class ScriptText(unittest.TestCase):
    def text(self):
        return read(RECOVER_SH)

    def test_script_never_names_a_delete(self):
        text = self.text()
        self.assertIn("docker run", text, "positive control: read the right file")
        for bad in FORBIDDEN:
            self.assertNotIn(bad, text)
        self.assertIsNone(re.search(r"\bprune\b|\bvolume\s+rm\b", text))

    def test_upload_dirs_match_the_app(self):
        """Every top-level key namespace the app writes under the uploads root."""
        text = self.text()
        line = re.search(r'^UPLOAD_DIRS="([^"]+)"$', text, re.MULTILINE)
        self.assertIsNotNone(line)
        self.assertEqual(tuple(line.group(1).split()), UPLOAD_DIRS)
        lib = os.path.join(os.path.dirname(os.path.dirname(INSTALLER)), "apps", "platform", "lib")
        sources = {
            "chat": "platform/chat/attachment_storage.ex",
            "files": "platform/files/storage.ex",
            "agent-avatars": "platform/agents/avatar_storage.ex",
            "install-branding": "platform/branding/icon_storage.ex",
            "prototypes": "platform/prototypes/storage.ex",
        }
        if not os.path.isdir(lib):
            self.skipTest("apps/platform not in this tree")
        for name, rel in sources.items():
            with self.subTest(name=name):
                self.assertRegex(
                    read(os.path.join(lib, rel)),
                    rf'@(storage_prefix|namespace) "{re.escape(name)}"',
                )

    def test_script_parses(self):
        proc = subprocess.run(["bash", "-n", RECOVER_SH], capture_output=True, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)


class Rendered(unittest.TestCase):
    """Shipped next to bin/burrow-backup; nothing runs it on its own."""

    def test_rendered_with_the_backup_job_and_never_invoked(self):
        from test_backup_render import raw_manifest, render, user_data

        from burrow_install import host_files, templates

        rendered = render(raw_manifest(hosted=True))
        text, mode = rendered.files["bin/burrow-recover-uploads"]
        self.assertEqual(text, read(RECOVER_SH))
        self.assertEqual(mode, 0o755)
        self.assertIn("bin/burrow-recover-uploads", templates.COMPRESSED_FILES)
        self.assertIn(
            (
                "bin/burrow-recover-uploads",
                "deployment/installer/backup/burrow-recover-uploads.sh",
                0o755,
            ),
            host_files.BUNDLE,
        )
        # In user-data it appears only as a file to write (path or fetch pin),
        # never in runcmd, a unit's Exec line or a timer.
        for line in user_data(rendered).splitlines():
            if "burrow-recover-uploads" in line:
                self.assertRegex(
                    line.strip(), r'^(- )?path: "?/opt/burrow/bin/burrow-recover-uploads"?$'
                )
        for rel, (body, _mode) in rendered.files.items():
            if rel in ("user-data", "bin/burrow-recover-uploads"):
                continue
            self.assertNotIn("burrow-recover-uploads", body, rel)


if __name__ == "__main__":
    unittest.main()
