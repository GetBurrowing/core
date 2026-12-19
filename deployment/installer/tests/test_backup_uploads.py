"""Chat uploads in the backup snapshot (core task 01a15070 stage 2).

Uploads live in the core-data volume under chat_uploads/. burrow-backup counts
them into MANIFEST as `uploads <vol> files <n>`; burrow-restore-drill checks
that count against the extracted volume. Both scripts run for real here, with
a fake `docker` on PATH that tars a temp dir standing in for each volume.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
BACKUP_DIR = os.path.join(os.path.dirname(HERE), "backup")
BACKUP_SH = os.path.join(BACKUP_DIR, "burrow-backup.sh")
DRILL_SH = os.path.join(BACKUP_DIR, "burrow-restore-drill.sh")

CORE = "fixture_core-data"
OTHER = "fixture_other-data"

FAKE_DOCKER = r"""
import json, os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps(args) + "\n")
if args[:1] == ["exec"] and "psql" in args:
    sys.exit(0)  # no databases: this test is about volumes
if args[:1] == ["run"] and "--entrypoint" in args and "tar" in args:
    vol = args[args.index("-v") + 1].split(":")[0]
    src = os.path.join(os.environ["FAKE_VOLUMES"], vol)
    os.execvp("tar", ["tar", "-C", src, "-czf", "-", "."])
sys.stderr.write("fake docker: unexpected %r\n" % (args,)); sys.exit(64)
"""


def write(path, text="x"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


class BackupUploads(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="backup-uploads-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin)
        docker = os.path.join(self.bin, "docker")
        with open(docker, "w", encoding="utf-8") as handle:
            handle.write(f"#!{sys.executable}\n{FAKE_DOCKER}")
        os.chmod(docker, 0o755)
        self.vols = os.path.join(self.tmp, "volumes")
        core = os.path.join(self.vols, CORE)
        # Three uploads (one nested), two files outside chat_uploads/.
        write(os.path.join(core, "chat_uploads", "a.png"))
        write(os.path.join(core, "chat_uploads", "b.pdf"))
        write(os.path.join(core, "chat_uploads", "space", "c.txt"))
        write(os.path.join(core, "agent_workspaces", "notes.md"))
        write(os.path.join(core, "backup-status.json"), "{}")
        write(os.path.join(self.vols, OTHER, "data", "one.bin"))
        self.dest = os.path.join(self.tmp, "dest")
        self.work = os.path.join(self.tmp, "work")
        os.makedirs(self.work)
        self.conf = os.path.join(self.tmp, "backup.conf")
        with open(self.conf, "w", encoding="utf-8") as handle:
            handle.write(
                "TARGET=local-path\n"
                f"DEST_PATH={self.dest}\n"
                "KEEP=14\n"
                "PG_CONTAINER=core-postgres\n"
                "PG_USER=postgres\n"
                "HELPER_IMAGE=fixture-helper\n"
                f'VOLUMES="{CORE} {OTHER}"\n'
            )
        self.env = {
            "PATH": self.bin + os.pathsep + "/usr/bin:/bin",
            "BURROW_BACKUP_CONF": self.conf,
            "BURROW_BACKUP_TMP": self.work,
            "BURROW_BACKUP_STATUS_FILE": os.path.join(self.tmp, "status.json"),
            "DRILL_PG_CONTAINER": "fixture-pg",
            "FAKE_VOLUMES": self.vols,
            "FAKE_LOG": os.path.join(self.tmp, "docker.log"),
            "LC_ALL": "C",
        }

    def run_script(self, *argv):
        return subprocess.run(
            ["bash", *argv], env=self.env, capture_output=True, text=True, timeout=60, check=False
        )

    def backup(self):
        proc = self.run_script(BACKUP_SH)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        (stamp,) = os.listdir(self.dest)
        return proc, os.path.join(self.dest, stamp)

    def manifest(self, snap):
        with open(os.path.join(snap, "MANIFEST"), encoding="utf-8") as handle:
            return handle.read().splitlines()

    def set_manifest(self, snap, lines):
        with open(os.path.join(snap, "MANIFEST"), "w", encoding="utf-8") as handle:
            handle.write("".join(line + "\n" for line in lines))

    def drill(self):
        return self.run_script(DRILL_SH, self.dest)

    def test_uploads_are_counted_into_the_manifest(self):
        proc, snap = self.backup()
        lines = self.manifest(snap)
        # Positive control: the whole volume holds five files, uploads three.
        self.assertIn(f"volume {CORE} files 5", lines)
        self.assertIn(f"uploads {CORE} files 3", lines)
        self.assertIn(f"uploads {CORE} files=3", proc.stdout.splitlines())
        # The uploads line follows its volume line, so the drill has extracted it.
        self.assertLess(
            lines.index(f"volume {CORE} files 5"), lines.index(f"uploads {CORE} files 3")
        )
        # A volume with no chat_uploads/ gets no uploads line.
        self.assertIn(f"volume {OTHER} files 1", lines)
        self.assertFalse([line for line in lines if line.startswith(f"uploads {OTHER}")], lines)
        with open(self.env["FAKE_LOG"], encoding="utf-8") as handle:
            calls = [json.loads(line) for line in handle]
        self.assertTrue(any(c[:1] == ["run"] for c in calls), calls)

    def test_drill_verifies_the_uploads_count(self):
        self.backup()
        proc = self.drill()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        out = proc.stdout.splitlines()
        self.assertIn(f"verified volume {CORE} 5", out)
        self.assertIn(f"verified uploads {CORE} 3", out)
        self.assertEqual(out[-1], "drill end status=0")

    def test_drill_fails_on_a_tampered_uploads_count(self):
        _proc, snap = self.backup()
        lines = [
            f"uploads {CORE} files 4" if line == f"uploads {CORE} files 3" else line
            for line in self.manifest(snap)
        ]
        self.assertIn(f"uploads {CORE} files 4", lines)
        self.set_manifest(snap, lines)
        proc = self.drill()
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn(f"error: uploads {CORE} has 3 files, manifest says 4", proc.stderr)
        self.assertNotIn(f"verified uploads {CORE}", proc.stdout)
        # The volume itself still verifies: only the uploads check failed.
        self.assertIn(f"verified volume {CORE} 5", proc.stdout.splitlines())
        self.assertEqual(proc.stdout.splitlines()[-1], "drill end status=1")

    def test_a_manifest_without_an_uploads_line_still_drills_clean(self):
        _proc, snap = self.backup()
        old = [line for line in self.manifest(snap) if not line.startswith("uploads ")]
        self.assertIn(f"volume {CORE} files 5", old)
        self.set_manifest(snap, old)
        proc = self.drill()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNotIn("uploads", proc.stdout + proc.stderr)
        self.assertEqual(proc.stderr, "")
        self.assertIn(f"verified volume {CORE} 5", proc.stdout.splitlines())
        self.assertEqual(proc.stdout.splitlines()[-1], "drill end status=0")


if __name__ == "__main__":
    unittest.main()
