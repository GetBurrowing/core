"""Core's STT relay on a hosted install (core task 01a22918 stage 1).

Run: PYTHONPATH=deployment/installer python3 -m unittest discover -s deployment/installer/tests -v

What this pins:
- `[meetings] stt_endpoint = "install-relay"` points the transcriber at core
  (the internal Caddy listener, like PERSIST_URL) with STT_API_KEY set to the
  host-generated MEETING_AGENT_TOKEN, never a customer key, and needs no
  customer key at all.
- The install's own key (`stt_own_endpoint`) and the Burrow Cloud link token
  reach core-platform through secrets.env only; the transcriber never sees
  the own key.
- Self-hosted, team and mac installs have no relay hop: no existing golden
  carries the relay URL, the relay source or a Burrow Cloud name, and the
  relay golden (the positive control) carries all three.
- The relay is refused on a self-hosted or mac install.
"""

import copy
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALLER = os.path.dirname(HERE)
FIXTURES = os.path.join(HERE, "render_fixtures")
GOLDEN = os.path.join(HERE, "golden")
RELAY = os.path.join(FIXTURES, "do-droplet-meetings-relay.toml")
RELAY_CUSTOMER = os.path.join(FIXTURES, "do-droplet-meetings-relay-customer.env")
DO_AUTH = os.path.join(FIXTURES, "do-droplet-registry-auth.json")
RELAY_CASE = "do-droplet-meetings-relay"

sys.path.insert(0, INSTALLER)
sys.path.insert(0, HERE)

from test_droplet import compose_blocks

from burrow_install import registry
from burrow_install.manifest import load
from burrow_install.render import build
from burrow_install.validate import validate

# What a relay render carries and a self-host render must not.
RELAY_MARKERS = (
    registry.RELAY_STT_PATH,
    'MEETINGS_STT_PRIMARY: "relay"',
    "BURROW_CLOUD_",
    "MEETINGS_STT_CUSTOMER_",
)


def valid(raw):
    errors, normalized = validate(raw)
    if errors:
        raise AssertionError(f"manifest is invalid: {[e.line() for e in errors]}")
    return normalized


def errors_of(raw):
    errors, _ = validate(raw)
    return {(e.code, e.path) for e in errors}


def env_of(block):
    out = {}
    in_env = False
    for line in block.splitlines():
        if line == "    environment:":
            in_env = True
            continue
        if in_env:
            if not line.startswith("      "):
                break
            key, value = line.strip().split(": ", 1)
            out[key] = value.strip('"')
    return out


# A hosted render fetches its host scripts from a core commit (host_files.py);
# a fixed fixture commit, so the test needs no git checkout or CORE_REF.
HOST_FILES_REF = "0123456789abcdef0123456789abcdef01234567"


def built(raw, customer=RELAY_CUSTOMER):
    return build(
        valid(raw),
        registry_auth=DO_AUTH,
        customer_secrets=customer,
        host_files_ref=HOST_FILES_REF,
    )


def env_text(text):
    return dict(
        line.split("=", 1) for line in text.splitlines() if line and not line.startswith("#")
    )


def golden_files(case):
    root = os.path.join(GOLDEN, case)
    out = {}
    for d, _dirs, files in os.walk(root):
        for f in files:
            path = os.path.join(d, f)
            with open(path, encoding="utf-8") as handle:
                out[os.path.relpath(path, root)] = handle.read()
    return out


def fake_values():
    with open(RELAY_CUSTOMER, encoding="utf-8") as handle:
        return {
            k: v.strip()
            for k, v in (
                line.split("=", 1) for line in handle if line.strip() and not line.startswith("#")
            )
        }


class RelayRouteTest(unittest.TestCase):
    def test_relay_route_points_the_transcriber_at_core_with_the_agent_token(self):
        rendered = built(load(RELAY))
        blocks = compose_blocks(rendered.files["compose.yaml"][0])
        env = registry.SERVICES[registry.TRANSCRIBER].env(registry.Ctx(valid(load(RELAY))))
        self.assertEqual(
            env["STT_BASE_URL"], f"{registry.CORE_INTERNAL_URL}{registry.RELAY_STT_PATH}"
        )
        self.assertEqual(env["STT_API_KEY"], "{secret:MEETING_AGENT_TOKEN}")
        self.assertEqual(env["PERSIST_TOKEN"], env["STT_API_KEY"])
        self.assertFalse([k for k in env if k.startswith("STT_FALLBACK_")])
        # The own key never reaches the transcriber's env or compose.yaml.
        for value in env.values():
            self.assertNotIn("{customer:", value)
        self.assertNotIn("{customer:", blocks[registry.TRANSCRIBER])
        for fake in fake_values().values():
            self.assertNotIn(fake, rendered.files["compose.yaml"][0])

    def test_relay_needs_no_customer_key(self):
        raw = load(RELAY)
        raw["meetings"].pop("stt_own_endpoint")
        raw["models"]["endpoints"] = []
        raw.pop("hosting")
        rendered = built(raw, customer=None)
        env = registry.SERVICES[registry.TRANSCRIBER].env(registry.Ctx(valid(raw)))
        self.assertEqual(env["STT_API_KEY"], "{secret:MEETING_AGENT_TOKEN}")
        core = env_of(compose_blocks(rendered.files["compose.yaml"][0])["core-platform"])
        self.assertEqual(core["MEETINGS_STT_PRIMARY"], "relay")
        self.assertNotIn("MEETINGS_STT_CUSTOMER_BASE_URL", core)
        self.assertNotIn("BURROW_CLOUD_URL", core)

    def test_own_key_and_link_token_land_in_core_secrets_env_only(self):
        rendered = built(load(RELAY))
        core = env_of(compose_blocks(rendered.files["compose.yaml"][0])["core-platform"])
        own = load(RELAY)["models"]["endpoints"][0]["base_url"]
        self.assertEqual(core["MEETINGS_STT_CUSTOMER_BASE_URL"], own)
        self.assertEqual(core["BURROW_CLOUD_URL"], "https://cloud.example.test")
        self.assertNotIn("MEETINGS_STT_CUSTOMER_API_KEY", core)
        self.assertNotIn("BURROW_CLOUD_LINK_TOKEN", core)
        secrets = env_text(rendered.files["secrets.env"][0])
        fakes = fake_values()
        # Compared in memory only; never printed.
        self.assertTrue(secrets.get("MEETINGS_STT_CUSTOMER_API_KEY") == fakes["OPENAI_STT_API_KEY"])
        self.assertTrue(
            secrets.get("BURROW_CLOUD_LINK_TOKEN") == fakes["BURROW_CLOUD_LINK_TOKEN_SECRET"]
        )
        # STT_API_KEY is the generated agent token, not the customer key.
        self.assertTrue(secrets.get("STT_API_KEY") == secrets.get("MEETING_AGENT_TOKEN"))
        self.assertFalse(secrets.get("STT_API_KEY") == fakes["OPENAI_STT_API_KEY"])


class NoRelayOnSelfHostTest(unittest.TestCase):
    def test_relay_golden_carries_every_relay_marker(self):
        # Positive control for the absence check below.
        text = "\n".join(golden_files(RELAY_CASE).values())
        self.assertTrue(text, "the relay golden is missing")
        for marker in RELAY_MARKERS:
            with self.subTest(marker=marker):
                self.assertIn(marker, text)

    def test_no_self_host_team_or_mac_golden_carries_the_relay(self):
        cases = sorted(c for c in os.listdir(GOLDEN) if c != RELAY_CASE)
        self.assertGreaterEqual(len(cases), 10)
        for case in cases:
            for rel, text in sorted(golden_files(case).items()):
                for marker in RELAY_MARKERS:
                    with self.subTest(case=case, file=rel, marker=marker):
                        self.assertNotIn(marker, text)


class RelayValidationTest(unittest.TestCase):
    def test_relay_on_a_self_hosted_install_is_refused(self):
        raw = load(RELAY)
        raw["install"]["hosted"] = False
        raw.pop("hosting")
        self.assertIn(("invalid_value", "meetings.stt_endpoint"), errors_of(raw))

    def test_a_relay_backup_is_not_applicable(self):
        raw = load(RELAY)
        raw["meetings"]["stt_fallback_endpoint"] = "openai-stt"
        self.assertIn(("field_not_applicable", "meetings.stt_fallback_endpoint"), errors_of(raw))

    def test_own_endpoint_must_name_an_entry_and_needs_the_relay(self):
        raw = load(RELAY)
        raw["meetings"]["stt_own_endpoint"] = "nope"
        self.assertIn(("stt_endpoint_unknown", "meetings.stt_own_endpoint"), errors_of(raw))
        raw = load(RELAY)
        raw["meetings"]["stt_endpoint"] = "openai-stt"
        self.assertIn(("field_not_applicable", "meetings.stt_own_endpoint"), errors_of(raw))

    def test_the_relay_name_is_reserved(self):
        raw = load(RELAY)
        extra = copy.deepcopy(raw["models"]["endpoints"][0])
        extra["name"] = registry.RELAY_STT_ENDPOINT
        raw["models"]["endpoints"].append(extra)
        self.assertIn(("invalid_value", "models.endpoints"), errors_of(raw))

    def test_hosting_needs_both_keys_and_a_hosted_install(self):
        raw = load(RELAY)
        raw["hosting"].pop("link_token_ref")
        self.assertIn(("missing_required", "hosting.link_token_ref"), errors_of(raw))
        raw = load(RELAY)
        raw["install"]["hosted"] = False
        self.assertIn(("field_not_applicable", "hosting.cloud_url"), errors_of(raw))
        raw = load(RELAY)
        raw["hosting"]["cloud_url"] = "http://cloud.example.test"
        self.assertIn(("invalid_value", "hosting.cloud_url"), errors_of(raw))


if __name__ == "__main__":
    unittest.main()
