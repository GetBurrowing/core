"""Meetings pre-set, the speech-to-text route and the MEETINGS_* names (core task 01a223a2 stage 2).

Run: PYTHONPATH=deployment/installer python3 -m unittest discover -s deployment/installer/tests -v

What this pins:
- A manifest written before this stage renders exactly what it did, plus the
  five non-secret MEETINGS_* lines in core-platform's env, and nothing else
  (the pre-stage-2 goldens' sha256 with those lines removed).
- A fresh `setup init` pre-sets meetings and transcription, and turns the
  local speech server on only where the measured memory budget fits it.
- The route: the local server is the primary with no declared endpoint, and
  the implicit backup behind a declared one; no server route is "device"
  (reduced, with a reason), never off; only the owner's own
  `transcription = false` is off.
- No key value ever reaches compose.yaml or core's MEETINGS_* names.
"""

import copy
import hashlib
import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALLER = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(INSTALLER))
FIXTURES = os.path.join(HERE, "render_fixtures")
GOLDEN = os.path.join(HERE, "golden")
DO_MEETINGS = os.path.join(FIXTURES, "do-droplet-meetings.toml")
DO_MEETINGS_CUSTOMER = os.path.join(FIXTURES, "do-droplet-meetings-customer.env")
DO_AUTH = os.path.join(FIXTURES, "do-droplet-registry-auth.json")
SINGLE_HOST_EXAMPLE = os.path.join(REPO, "deployment", "examples", "single-host.install.toml")
SELF_HOST_EXAMPLE = os.path.join(REPO, "deployment", "examples", "self-host.install.toml")

sys.path.insert(0, INSTALLER)
sys.path.insert(0, HERE)

from setup_fakes import FakeHost, FakeKeychain, run_cli
from test_droplet import compose_blocks, env_names

from burrow_install import registry
from burrow_install.manifest import load
from burrow_install.render import build
from burrow_install.setup import cli
from burrow_install.validate import validate, warnings

# sha256 of each meetings golden as committed BEFORE this stage (core
# f6f89c99), so "old manifest renders the same" is checked against the old
# bytes, not against a golden this stage rewrote. The do-droplet-meetings
# fixture's STT host was later made neutral (`https://stt.example.test/v1`,
# no-brand rule), so its two pins are the f6f89c99 bytes with only that host
# substituted. Its user-data pin also carries core task 01a2337d's
# full_machine agent-host lines (the bubblewrap package, the
# PI_CODING_AGENT_VERSION pin and the BURROW_CLI_REF bump in versions.env, later
# re-pinned to burrow-cli 0.26.1), none of them a meetings name.
# Core task 01a232d8 stage 3 re-pinned the user-data hash when the goldens moved
# to storing gz+b64 entries decoded (task 01a1b362's check_golden) and the VAPID
# and agent-host setup scripts joined the compressed set: the golden decoded
# from main's copy differs only in those entries' encoding and content-label
# lines, none of them a meetings name.
# The updater's cleanup of pulled images on a run that does not switch re-pinned
# the user-data hash again: the only new lines are in the embedded updater.
# Bounded container logs (/etc/docker/daemon.json, test_container_logs.py)
# re-pinned it once more: three new write_files lines, none a meetings name.
# The burrow-cli 0.27.3 re-pin re-pinned it again: the two changed lines are
# versions.env's burrow-cli comment and BURROW_CLI_REF, neither a meetings name.
# The core-postgres digest pin (core task 01a2557e) re-pinned all three: the
# one changed line in each is the core-postgres image, not a meetings name.
# Its stage 2 (the updater's db_safe guard) re-pinned the user-data hash: the
# only new lines are in the embedded updater.
# Its stage 3 (the database-image guard in bin/burrow-migrate) re-pinned it
# again: the only new lines are in the embedded migrate script.
# Its stage 4 (keep the running database image) re-pinned it once more: the
# only changed lines are in the embedded migrate script.
# Core task 01a25c59 stage 1 (prune superseded core images by image ID after
# every updater run) re-pinned the user-data hash: the only changed lines are
# in the embedded updater. Its stage 2 (a hold decided from release labels)
# re-pinned it again: the only changed lines are in the embedded updater.
# Its stage 3 re-pinned it once more: this self-hosted render now embeds the
# updater STUB in place of the full updater (only bin/burrow-update changed).
# The free-disk floor (same stage) moved the stub's pinned sha256 only.
# Its stage 4 (the updater replaces itself) moved that pin and the stub's text.
# Its stage 5 (burrow-update --prune-only and --self-test) moved that pin again.
# Core task 01a27828 stage 2 (the updater refreshes a full_machine agent host)
# re-pinned it: the stub's pin, the new copy routine and the setup script that
# runs it, versions.env no longer rendered, and the two agent-host units now
# gz+b64; no changed line is a meetings name. Its stage 3 (agent restarts in a
# quiet window) and its exit-5 error string moved the stub's pinned sha256 only.
# Core task 01a27d6c stage 1 re-pinned it: the agent-host setup timer, its
# runcmd line, and the setup unit's StartLimitIntervalSec=0 and ExecStartPost;
# no changed line is a meetings name. Its stage 2 (the updater heals a failed
# setup, UPDATER_VERSION 4) moved the stub's pinned sha256 only.
# Core task 01a2b095 re-pinned it: the proxy's log settings in the Caddyfile and
# the stub's pinned sha256 (UPDATER_VERSION 5); no changed line is a meetings name.
PRE_STAGE2_SHA256 = {
    ("mac", "compose.yaml"): "b93ab40cee2cf4d61588bc702a96e620209d330d0d70c55044b24284748283b3",
    (
        "do-droplet-meetings",
        "compose.yaml",
    ): "0ac7fee7f63869ea1b4924725b753eea84749e66f2c2ac2aee3ad2e70a0b2c04",
    (
        "do-droplet-meetings",
        "user-data",
    ): "c32345e347ae0c160b7bba7323673b374005a079f95797eb37a0c3df88bc19ff",
}
RENDER_NAMES = (
    "MEETINGS_TRANSCRIPTION",
    "MEETINGS_TRANSCRIPTION_OFF_REASON",
    "MEETINGS_TRANSCRIPTION_REDUCED_REASON",
    "MEETINGS_STT_PRIMARY",
    "MEETINGS_STT_BACKUP",
    "MEETINGS_STT_PRIMARY_BASE_URL",
    "MEETINGS_STT_BACKUP_BASE_URL",
    "MEETINGS_STT_PRIMARY_KEY",
    "MEETINGS_TURN",
)
# Names the goldens may gain over PRE_STAGE2_SHA256: RENDER_NAMES plus core
# task 01a28642 stage 2's MEETINGS_ENABLED (same function, meetings-on only).
STRIPPED_NAMES = (*RENDER_NAMES, "MEETINGS_ENABLED")
# The fixture's own values, read rather than restated.
FIXTURE_STT_BASE = load(DO_MEETINGS)["models"]["endpoints"][0]["base_url"]
with open(DO_MEETINGS_CUSTOMER, encoding="utf-8") as _handle:
    FAKE_STT_KEY = next(
        line.split("=", 1)[1].strip()
        for line in _handle
        if line.strip() and not line.startswith("#")
    )
FAKE_BACKUP_KEY = "fake-backup-stt-key-01a223a2"


def valid(raw):
    errors, normalized = validate(raw)
    if errors:
        raise AssertionError(f"manifest is invalid: {[e.line() for e in errors]}")
    return normalized


def without_render_names(text):
    keep = [
        line
        for line in text.splitlines(keepends=True)
        if not any(line.lstrip().startswith(f"{name}:") for name in STRIPPED_NAMES)
    ]
    return "".join(keep)


def env_of(block):
    """{NAME: value} of a compose service block's `environment:` map."""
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


def render(raw, customer=DO_MEETINGS_CUSTOMER):
    rendered = build(valid(raw), registry_auth=DO_AUTH, customer_secrets=customer)
    return {rel: content for rel, (content, *_rest) in rendered.files.items()}


def voiced_meetings():
    """The do-droplet-meetings fixture with the local speech server on."""
    raw = load(DO_MEETINGS)
    raw["services"]["voice"] = True
    raw["voice"]["accelerator"] = "cpu"
    return raw


class OldManifestIdentityTest(unittest.TestCase):
    def test_meetings_goldens_change_only_by_the_render_names(self):
        for (case, rel), want in PRE_STAGE2_SHA256.items():
            with self.subTest(case=case, file=rel):
                with open(os.path.join(GOLDEN, case, rel), encoding="utf-8") as handle:
                    current = handle.read()
                stripped = without_render_names(current)
                self.assertNotEqual(stripped, current, "the golden carries the new names")
                self.assertEqual(hashlib.sha256(stripped.encode()).hexdigest(), want)

    def test_meetings_off_goldens_carry_no_render_name(self):
        for case in sorted(os.listdir(GOLDEN)):
            # The relay golden (core task 01a22918) is a meetings-on render.
            if case in {c for c, _ in PRE_STAGE2_SHA256} | {"do-droplet-meetings-relay"}:
                continue
            root = os.path.join(GOLDEN, case)
            for rel in sorted(
                os.path.relpath(os.path.join(d, f), root)
                for d, _dirs, files in os.walk(root)
                for f in files
            ):
                with (
                    self.subTest(case=case, file=rel),
                    open(os.path.join(GOLDEN, case, rel), encoding="utf-8") as handle,
                ):
                    self.assertNotIn("MEETINGS_TRANSCRIPTION", handle.read())

    def test_old_hosted_primary_transcriber_env_is_unchanged(self):
        blocks = compose_blocks(render(load(DO_MEETINGS))["compose.yaml"])
        env = env_of(blocks[registry.TRANSCRIBER])
        self.assertEqual(env["STT_BASE_URL"], FIXTURE_STT_BASE)
        self.assertEqual(env["STT_MODEL"], "whisper-1")
        self.assertFalse([k for k in env if k.startswith("STT_FALLBACK_")])


class RouteRenderTest(unittest.TestCase):
    def test_local_primary_when_no_endpoint_is_declared(self):
        raw = voiced_meetings()
        del raw["meetings"]["stt_endpoint"]
        del raw["meetings"]["stt_model"]
        files = render(raw)
        blocks = compose_blocks(files["compose.yaml"])
        self.assertIn("speaches", blocks)
        env = env_of(blocks[registry.TRANSCRIBER])
        self.assertEqual(env["STT_BASE_URL"], "http://speaches:8000/v1")
        self.assertEqual(env["STT_MODEL"], "Systran/faster-whisper-tiny.en")
        self.assertNotIn("STT_API_KEY", env_names(files["secrets.env"]))
        # The model is named explicitly, never the server's whisper-1 alias,
        # and the transcriber waits for speaches' model-pull healthcheck.
        self.assertNotEqual(env["STT_MODEL"], "whisper-1")
        self.assertIn(
            'speaches:\n        condition: "service_healthy"', blocks[registry.TRANSCRIBER]
        )
        self.assertIn("/v1/models/Systran/faster-whisper-tiny.en", blocks["speaches"])
        core = env_of(blocks["core-platform"])
        self.assertEqual(
            {k: v for k, v in core.items() if k.startswith("MEETINGS_") and k in RENDER_NAMES},
            {
                "MEETINGS_TRANSCRIPTION": "on",
                "MEETINGS_STT_PRIMARY": "local",
                "MEETINGS_STT_BACKUP": "none",
                "MEETINGS_TURN": "off",
            },
        )

    def test_hosted_primary_gets_the_local_server_as_implicit_backup(self):
        files = render(voiced_meetings())
        blocks = compose_blocks(files["compose.yaml"])
        env = env_of(blocks[registry.TRANSCRIBER])
        self.assertEqual(env["STT_BASE_URL"], FIXTURE_STT_BASE)
        self.assertEqual(env["STT_FALLBACK_BASE_URL"], "http://speaches:8000/v1")
        self.assertEqual(env["STT_FALLBACK_MODEL"], "Systran/faster-whisper-tiny.en")
        self.assertNotIn("STT_FALLBACK_API_KEY", env_names(files["secrets.env"]))
        core = env_of(blocks["core-platform"])
        self.assertEqual(core["MEETINGS_STT_PRIMARY"], "hosted")
        self.assertEqual(core["MEETINGS_STT_BACKUP"], "local")

    def test_named_fallback_endpoint_key_lands_in_secrets_env_only(self):
        raw = load(DO_MEETINGS)
        raw["models"]["endpoints"].append(
            {
                "name": "backup-stt",
                "kind": "hosted",
                "base_url": "https://stt-backup.example.test/v1",
                "api_key_ref": "BACKUP_STT_API_KEY",
            }
        )
        raw["meetings"]["stt_fallback_endpoint"] = "backup-stt"
        raw["meetings"]["stt_fallback_model"] = "backup-model"
        tmp = tempfile.mkdtemp(prefix="stt-01a223a2-")
        self.addCleanup(shutil.rmtree, tmp, True)
        customer = os.path.join(tmp, "customer.env")
        with open(customer, "w", encoding="utf-8") as handle:
            ref = load(DO_MEETINGS)["models"]["endpoints"][0]["api_key_ref"]
            handle.write(f"{ref}={FAKE_STT_KEY}\nBACKUP_STT_API_KEY={FAKE_BACKUP_KEY}\n")
        files = render(raw, customer)
        blocks = compose_blocks(files["compose.yaml"])
        env = env_of(blocks[registry.TRANSCRIBER])
        self.assertEqual(env["STT_FALLBACK_BASE_URL"], "https://stt-backup.example.test/v1")
        self.assertEqual(env["STT_FALLBACK_MODEL"], "backup-model")
        self.assertIn("STT_FALLBACK_API_KEY", env_names(files["secrets.env"]))
        self.assertNotIn("STT_FALLBACK_API_KEY", env)
        core = env_of(blocks["core-platform"])
        self.assertEqual(core["MEETINGS_STT_BACKUP"], "hosted")
        self.assertEqual(core["MEETINGS_STT_BACKUP_BASE_URL"], "https://stt-backup.example.test/v1")
        for rel, text in files.items():
            if rel in ("secrets.env", "user-data"):
                continue  # user-data carries secrets.env by design (mode 0600)
            with self.subTest(file=rel):
                self.assertNotIn(FAKE_STT_KEY, text)
                self.assertNotIn(FAKE_BACKUP_KEY, text)

    def test_a_fallback_naming_no_endpoint_or_the_primary_is_an_error(self):
        raw = load(DO_MEETINGS)
        raw["meetings"]["stt_fallback_endpoint"] = "nope"
        errors, _ = validate(raw)
        self.assertEqual(
            [(e.code, e.path) for e in errors],
            [("stt_endpoint_unknown", "meetings.stt_fallback_endpoint")],
        )
        raw["meetings"]["stt_fallback_endpoint"] = raw["meetings"]["stt_endpoint"]
        errors, _ = validate(raw)
        self.assertEqual(
            [(e.code, e.path) for e in errors],
            [("invalid_value", "meetings.stt_fallback_endpoint")],
        )

    def test_no_server_route_is_device_mode_with_a_reason_never_off(self):
        raw = load(DO_MEETINGS)
        del raw["meetings"]["stt_endpoint"]
        del raw["meetings"]["stt_model"]
        normalized = valid(raw)
        self.assertEqual(
            [w.code for w in warnings(normalized) if w.code != "deprecated"],
            ["stt_endpoint_required"],
        )
        files = render(raw)
        blocks = compose_blocks(files["compose.yaml"])
        # Nothing to call, so no transcriber container; the meeting
        # transcribes on each participant's device.
        self.assertNotIn(registry.TRANSCRIBER, blocks)
        core = env_of(blocks["core-platform"])
        self.assertEqual(core["MEETINGS_TRANSCRIPTION"], "device")
        self.assertEqual(
            core["MEETINGS_TRANSCRIPTION_REDUCED_REASON"], "local_speech_tier_too_small"
        )
        self.assertEqual(core["MEETINGS_STT_PRIMARY"], "none")
        self.assertNotIn("MEETINGS_TRANSCRIPTION_OFF_REASON", core)

    def test_device_reason_names_a_local_server_that_fits_but_is_off(self):
        raw = load(DO_MEETINGS)
        del raw["meetings"]["stt_endpoint"]
        with mock.patch.object(registry, "local_speech_fits", return_value=True):
            route = registry.stt_route(valid(raw))
        self.assertEqual((route["mode"], route["reason"]), ("device", "local_speech_off"))

    def test_owner_off_is_off_with_its_reason(self):
        raw = load(DO_MEETINGS)
        raw["meetings"]["transcription"] = False
        blocks = compose_blocks(render(raw)["compose.yaml"])
        self.assertNotIn(registry.TRANSCRIBER, blocks)
        core = env_of(blocks["core-platform"])
        self.assertEqual(core["MEETINGS_TRANSCRIPTION"], "off")
        self.assertEqual(core["MEETINGS_TRANSCRIPTION_OFF_REASON"], "disabled_by_owner")

    def test_render_names_carry_no_secret_and_no_key_reference(self):
        files = render(voiced_meetings())
        core = env_of(compose_blocks(files["compose.yaml"])["core-platform"])
        names = {k: v for k, v in core.items() if k in RENDER_NAMES}
        self.assertTrue(names)
        for value in names.values():
            self.assertNotIn("{customer:", value)
            self.assertNotIn("{secret:", value)
            self.assertNotIn(FAKE_STT_KEY, value)
        self.assertNotIn(FAKE_STT_KEY, files["compose.yaml"])


class _FakeSpeaches:
    """A local stand-in for the model endpoints: GET is 404 until a POST pulls."""

    def __init__(self, pull_status=200):
        import http.server
        import threading

        state = {"pulled": False, "posts": 0}
        self.state = state

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_POST(self):
                state["posts"] += 1
                if pull_status == 200:
                    state["pulled"] = True
                self.send_response(pull_status)
                self.end_headers()

            def do_GET(self):
                self.send_response(200 if state["pulled"] else 404)
                self.end_headers()

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def run_healthcheck(test, port):
    import subprocess

    command = test[1].replace("localhost:8000", f"127.0.0.1:{port}")
    return subprocess.run(["sh", "-c", command], capture_output=True, timeout=30).returncode


class LocalModelTest(unittest.TestCase):
    # The healthcheck is a curl command; the CI installer container has no curl.
    @unittest.skipIf(shutil.which("curl") is None, "curl not installed")
    def test_the_model_download_step_runs_and_only_passes_once_the_model_is_served(self):
        test = registry.speaches_model_healthcheck(valid(voiced_meetings()))
        fake = _FakeSpeaches()
        self.addCleanup(fake.close)
        self.assertEqual(run_healthcheck(test, fake.port), 0)
        self.assertEqual(fake.state["posts"], 1)
        self.assertTrue(fake.state["pulled"])
        # A pull that fails leaves the model unserved: the check fails.
        failing = _FakeSpeaches(pull_status=500)
        self.addCleanup(failing.close)
        self.assertNotEqual(run_healthcheck(test, failing.port), 0)
        self.assertEqual(failing.state["posts"], 1)

    def test_the_model_pull_healthcheck_posts_then_gets_the_tier_model(self):
        raw = voiced_meetings()
        normalized = valid(raw)
        test = registry.speaches_model_healthcheck(normalized)
        url = "http://localhost:8000/v1/models/Systran/faster-whisper-tiny.en"
        self.assertEqual(test[0], "CMD-SHELL")
        self.assertIn(f"curl -sf -X POST -m 110 {url}", test[1])
        self.assertIn(f"curl -sf -m 5 {url}", test[1])
        blocks = compose_blocks(render(raw)["compose.yaml"])
        self.assertIn("healthcheck:", blocks["speaches"])
        self.assertIn('WHISPER__COMPUTE_TYPE: "int8"', blocks["speaches"])
        self.assertIn('timeout: "120s"', blocks["speaches"])

    def test_the_best_fitting_model_is_chosen_base_before_tiny(self):
        raw = voiced_meetings()
        with mock.patch.object(registry, "_fits", return_value=True):
            self.assertEqual(
                registry.local_stt_model_for(valid(raw)), "Systran/faster-whisper-base.en"
            )
        with mock.patch.object(registry, "_fits", side_effect=lambda _t, peak: peak <= 700):
            self.assertEqual(
                registry.local_stt_model_for(valid(raw)), "Systran/faster-whisper-tiny.en"
            )
        # Nothing fits but the owner turned voice on: the smallest model.
        self.assertEqual(registry.local_stt_model_for(valid(raw)), "Systran/faster-whisper-tiny.en")

    def test_a_hosted_only_transcriber_does_not_wait_for_speaches(self):
        blocks = compose_blocks(render(load(DO_MEETINGS))["compose.yaml"])
        self.assertNotIn("speaches", blocks[registry.TRANSCRIBER])


class FreshInitPresetTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="init-01a223a2-")
        self.env = cli.Env(host=FakeHost(self.tmp), keychain=FakeKeychain({}), environ={})

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def init(self, source, *flags, name="inst"):
        directory = os.path.join(self.tmp, name)
        code, doc, _ = run_cli(
            self.env, "init", "--from", source, "--dir", directory, "--name", "burrow-01a223a2",
            "--domain", "burrow-01a223a2.example.com", *flags,
        )  # fmt: skip
        self.assertEqual(code, 0, doc)
        return directory, load(os.path.join(directory, "install.toml"))

    def test_fresh_single_host_pre_sets_meetings_and_transcription(self):
        _, raw = self.init(SELF_HOST_EXAMPLE)
        self.assertTrue(raw["services"]["meetings"])
        self.assertTrue(raw["meetings"]["transcription"])
        self.assertEqual(raw["meetings"]["media_reach"], "public")
        # The example says voice = false explicitly, and that is kept.
        self.assertFalse(raw["services"]["voice"])
        route = registry.stt_route(valid(raw))
        self.assertEqual(route["mode"], "device")

    def test_fresh_init_turns_local_speech_on_only_where_it_fits(self):
        source = load(SELF_HOST_EXAMPLE)
        del source["services"]["voice"]
        # meeting-transcriber is unpublished in the registry (its own break
        # task), so a run that renders it needs a pinned image.
        source.setdefault("images", {}).setdefault("refs", {})["meeting-transcriber"] = (
            "ghcr.io/example/meeting-transcriber:0.1.1"
        )
        path = os.path.join(self.tmp, "no-voice.toml")
        from burrow_install.setup.state import dumps_toml

        with open(path, "w", encoding="utf-8") as handle:
            handle.write(dumps_toml(source))
        # Measured today: no tier fits, so voice is written off.
        _, raw = self.init(path, name="small")
        self.assertFalse(raw["services"]["voice"])
        self.assertEqual(registry.stt_route(valid(raw))["reason"], "local_speech_tier_too_small")
        # Where the budget fits, the same fresh init turns it on and the
        # local server becomes the primary.
        with mock.patch.object(registry, "local_speech_fits", return_value=True):
            _, raw = self.init(path, name="fits")
        self.assertTrue(raw["services"]["voice"])
        route = registry.stt_route(valid(raw))
        self.assertEqual((route["mode"], route["primary"]["source"]), ("on", "local"))
        self.assertIn("speaches", registry.enabled_containers(valid(raw)))
        self.assertIn(registry.TRANSCRIBER, registry.enabled_containers(valid(raw)))

    def test_meetings_off_flag_still_opts_out(self):
        _, raw = self.init(SINGLE_HOST_EXAMPLE, "--meetings", "off")
        self.assertFalse(raw["services"]["meetings"])
        self.assertNotIn("transcription", raw.get("meetings", {}))

    def test_an_explicit_false_in_the_source_is_kept(self):
        source = load(SINGLE_HOST_EXAMPLE)
        source["services"]["meetings"] = False
        path = os.path.join(self.tmp, "off.toml")
        from burrow_install.setup.state import dumps_toml

        with open(path, "w", encoding="utf-8") as handle:
            handle.write(dumps_toml(copy.deepcopy(source)))
        _, raw = self.init(path)
        self.assertFalse(raw["services"]["meetings"])

    def test_re_running_init_on_an_existing_install_never_presets(self):
        directory, _ = self.init(SINGLE_HOST_EXAMPLE, "--meetings", "off")
        code, doc, _ = run_cli(self.env, "init", "--dir", directory)
        self.assertEqual(code, 0, doc)
        raw = load(os.path.join(directory, "install.toml"))
        self.assertFalse(raw["services"]["meetings"])


if __name__ == "__main__":
    unittest.main()
