"""The network block a sign-in check runs in reaches a full_machine host (core task 01a29d2c).

services/agent-host/src/nonet.ts is started by path from claude_login.ts, so
no import would fail if a copy routine left it out: the check would only ever
say "no answer". This runs the real routine (AGENT_HOST_INSTALL_SH) with a
docker that serves this repo's own src/.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
AGENT_HOST_DIR = os.path.join(HERE, "..", "..", "..", "services", "agent-host")
sys.path.insert(0, os.path.join(HERE, "..", "updater"))

import burrow_update as upd  # noqa: E402

FAKE_DOCKER = """#!/bin/sh
case "$1" in
create) echo ctr ;;
cp) mkdir -p "$3/packaging" && cp -R "$FAKE_SRC" "$3/src" && echo 'exit 0' > "$3/packaging/install-tools.sh" ;;
esac
"""


class NonetReachesTheHostTest(unittest.TestCase):
    def test_the_copy_routine_installs_nonet_beside_the_daemon(self):
        root = tempfile.mkdtemp(prefix="nonet-install-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        docker = os.path.join(root, "docker")
        script = os.path.join(root, "install")
        for path, text in ((docker, FAKE_DOCKER), (script, upd.AGENT_HOST_INSTALL_SH)):
            with open(path, "w") as h:
                h.write(text)
            os.chmod(path, 0o755)
        os.makedirs(os.path.join(root, "opt", "burrow"))
        src = os.path.join(AGENT_HOST_DIR, "src")
        env = dict(
            os.environ, BURROW_UPDATE_ROOT=root, BURROW_UPDATE_DOCKER=docker, FAKE_SRC=src
        )
        proc = subprocess.run(
            ["sh", script, "example.invalid/agent-host:stable", "never"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        installed = os.path.join(root, "opt", "burrow", "agent-host", "src")
        self.assertTrue(os.path.isfile(os.path.join(installed, "main.ts")))
        with open(os.path.join(installed, "nonet.ts"), "rb") as got:
            with open(os.path.join(src, "nonet.ts"), "rb") as want:
                self.assertEqual(got.read(), want.read())
        # Agents run it as their own user.
        self.assertEqual(os.stat(os.path.join(installed, "nonet.ts")).st_mode & 0o044, 0o044)


if __name__ == "__main__":
    unittest.main()
