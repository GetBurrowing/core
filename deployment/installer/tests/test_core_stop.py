"""Core ends by itself when its container is stopped (core task 01a2abf5).

(a) every image that runs core puts the app in the place of the shell that started it,
    so that the signal to stop reaches it, and only after the migration went well; and
(b) every rendered compose file names the grace period core fits its stop into.

The stop itself is measured by deployment/release/boot_check.py, on the image.

Run: PYTHONPATH=deployment/installer python3 -m unittest discover -s deployment/installer/tests
"""

import json
import os
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import test_render
from test_core_uploads_volume import CORE, IMAGE_DOCKERFILES, REPO, golden_renders


class CoreStopTest(unittest.TestCase):
    def test_the_app_takes_the_place_of_the_shell_after_the_migration(self):
        self.assertGreaterEqual(len(IMAGE_DOCKERFILES), 2)
        for path in IMAGE_DOCKERFILES:
            with self.subTest(image=os.path.relpath(path, REPO)), open(path, encoding="utf-8") as f:
                command = json.loads(re.findall(r"(?m)^CMD (\[.*\])$", f.read())[-1])
                self.assertEqual(command[:2], ["/bin/sh", "-c"])
                self.assertEqual(
                    command[2],
                    "/app/bin/platform eval 'Platform.Release.migrate()' "
                    "&& exec /app/bin/platform start",
                )

    def test_every_install_names_the_grace_period(self):
        for case, rendered in golden_renders():
            with self.subTest(case=case):
                services = test_render._compose_services(rendered.files["compose.yaml"][0])
                named = [name for name, text in services.items() if "stop_grace_period" in str(text)]
                self.assertEqual(named, [CORE])
                self.assertRegex(str(services[CORE]), r"stop_grace_period\W+10s")


if __name__ == "__main__":
    unittest.main()
