"""Core task 01a28642 stage 2: every render with a call server states core's
meetings switch explicitly.

Renders every golden case (test_render.py's and test_mac_render.py's), never
reading golden files: where core-platform's env carries LIVEKIT_URL it must
carry MEETINGS_ENABLED "true", where it has none MEETINGS_ENABLED is absent,
and the name is never written to secrets.env (it is not a secret).
"""

import os
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.dirname(HERE))

import test_mac_render
import test_render

from burrow_install.render import build


def _renders():
    """(case, Rendered) for every golden case, rendered as its golden test does."""
    for case, path in test_render.GOLDEN_CASES.items():
        yield (
            case,
            build(
                test_render.manifest_from(path),
                registry_auth=test_render.GOLDEN_REGISTRY_AUTH.get(case),
                customer_secrets=test_render.GOLDEN_CUSTOMER_SECRETS.get(case),
                host_files_ref=test_render.GOLDEN_HOST_FILES_REF,
            ),
        )
    for case, path in test_mac_render.GOLDEN_CASES.items():
        yield case, test_mac_render.mac_build(test_mac_render.manifest_from(path))


def _core_env(rendered):
    """core-platform's `environment:` names -> values, from compose.yaml."""
    block = test_render._compose_services(rendered.files["compose.yaml"][0])["core-platform"]
    env = block.split("\n    environment:\n", 1)[1]
    env = re.split(r"^    \S", env, maxsplit=1, flags=re.MULTILINE)[0]
    return dict(re.findall(r'^      ([A-Z][A-Z0-9_]*): "?(.*?)"?$', env, flags=re.MULTILINE))


class MeetingsEnabledRenderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.renders = list(_renders())

    def test_both_kinds_of_case_exist(self):
        # Without both, the loops below could pass vacuously.
        kinds = {"LIVEKIT_URL" in _core_env(r) for _case, r in self.renders}
        self.assertEqual(kinds, {True, False})

    def test_meetings_enabled_follows_the_call_server(self):
        for case, rendered in self.renders:
            env = _core_env(rendered)
            with self.subTest(case=case):
                # The parser read the env: every render names PHX_HOST.
                self.assertIn("PHX_HOST", env)
                if "LIVEKIT_URL" in env:
                    self.assertEqual(env.get("MEETINGS_ENABLED"), "true")
                else:
                    self.assertNotIn("MEETINGS_ENABLED", env)

    def test_meetings_enabled_is_never_in_secrets_env(self):
        for case, rendered in self.renders:
            with self.subTest(case=case):
                self.assertNotIn("MEETINGS_ENABLED", rendered.files["secrets.env"][0])


if __name__ == "__main__":
    unittest.main()
