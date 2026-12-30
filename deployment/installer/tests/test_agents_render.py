"""Native agents' capability profiles in the install manifest (core task 01a10322 stage 3).

Run: PYTHONPATH=deployment/installer python3 -m unittest discover -s deployment/installer/tests -v

What is pinned here, each check with a positive control:

- ``[agents] profile`` validates as ``full_machine | contained | off``; a
  manifest WITHOUT the table is ``off`` and renders byte-identically to one
  that says ``off`` (and the pre-existing goldens, in test_render.py, stay
  byte-unchanged).
- ``full_machine`` puts the agent host on the HOST: the sudoers file (mode
  0440, accepted by ``visudo -cf`` where visudo exists), both units, the setup
  unit and the CLI pins are in cloud-init user-data, and no agent-host
  container is in compose.
- ``contained`` puts it in a container on the agents network ONLY, with
  core-platform the one service on both networks, its own env file holding
  only AGENT_HOST_TOKEN, and NO sudoers file or agent-host unit on the host.
- The installer's embedded packaging texts equal services/agent-host's files
  byte for byte (the image ships those files).

The network reach itself (agent host -> core-platform yes, -> Postgres no) is a
property of podman/docker, not of this renderer, and is measured on test-host by
services/agent-host/test/contained/reachability.sh.
"""

import base64
import gzip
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
EXAMPLE = os.path.join(REPO, "deployment", "examples", "single-host.install.toml")
MAC = os.path.join(REPO, "deployment", "examples", "mac.install.toml")
MAC_LITE = os.path.join(REPO, "deployment", "examples", "mac-lite.install.toml")
FIXTURES = os.path.join(HERE, "render_fixtures")
FULL = os.path.join(FIXTURES, "single-host-agents-full.toml")
CONTAINED = os.path.join(FIXTURES, "single-host-agents-contained.toml")
MAC_CUSTOMER = os.path.join(FIXTURES, "mac-customer.env")
MAC_REGISTRY_AUTH = os.path.join(FIXTURES, "mac-registry-auth.json")
AGENT_HOST_DIR = os.path.join(REPO, "services", "agent-host")
CI_WORKFLOW = os.path.join(REPO, ".github", "workflows", "ci.yml")

sys.path.insert(0, INSTALLER)
sys.path.insert(0, HERE)

from migrate_embed import cut_migrate_script, cut_updater_script

from burrow_install import agents, registry
from burrow_install.manifest import load
from burrow_install.render import RenderError, build
from burrow_install.validate import validate


def manifest_from(path):
    errors, normalized = validate(load(path))
    if errors:
        raise AssertionError(f"fixture {path} is invalid: {errors}")
    return normalized


def with_agents(path, table):
    raw = load(path)
    if table is None:
        raw.pop("agents", None)
    else:
        raw["agents"] = table
    return raw


def write_files(user_data):
    """{path: (permissions, content)} from our YAML writer's write_files list."""
    out = {}
    entries = re.split(r"^  - path: ", user_data, flags=re.MULTILINE)[1:]
    for entry in entries:
        lines = entry.split("\n")
        path = lines[0].strip('"')
        found = re.search(r'^    permissions: "(\d+)"$', entry, flags=re.MULTILINE)
        # An entry may leave permissions to cloud-init's write_files default (0644).
        perms = found.group(1) if found else "0644"
        if '    encoding: "gz+b64"' in lines:
            # A compressed entry (templates.COMPRESSED_FILES): one quoted base64 line.
            b64 = next(ln for ln in lines if ln.startswith("    content: "))[13:].strip('"')
            out[path] = (perms, gzip.decompress(base64.b64decode(b64)).decode("utf-8"))
            continue
        start = lines.index("    content: |") + 1
        body = []
        for line in lines[start:]:
            if line.startswith("      "):
                body.append(line[6:])
            elif line == "":
                body.append("")
            else:
                break
        while body and body[-1] == "":
            body.pop()
        out[path] = (perms, "\n".join(body) + "\n")
    return out


def compose_services(compose):
    """{service: block text} from compose.yaml (services at two-space indent)."""
    body = compose.split("\nservices:\n", 1)[1]
    body = re.split(r"^\S", body, maxsplit=1, flags=re.MULTILINE)[0]
    blocks = re.split(r"^  (?=[a-z][a-z0-9-]*:$)", body, flags=re.MULTILINE)
    return {b.split(":", 1)[0]: b for b in blocks if b.strip()}


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


class PositiveControl(unittest.TestCase):
    """The readers find what they look for in a render that has it."""

    def test_readers_find_the_stack_unit_and_core_platform(self):
        rendered = build(manifest_from(EXAMPLE))
        files = write_files(rendered.files["user-data"][0])
        self.assertIn("/etc/systemd/system/burrow-stack.service", files)
        self.assertEqual(files["/opt/burrow/secrets.env"][0], "0600")
        self.assertEqual(files["/opt/burrow/compose.yaml"][1], rendered.files["compose.yaml"][0])
        services = compose_services(rendered.files["compose.yaml"][0])
        self.assertIn("core-platform", services)
        self.assertIn("core-postgres", services)


class YamlTest(unittest.TestCase):
    def test_both_profiles_render_compose_and_user_data_that_parse(self):
        try:
            import yaml
        except ImportError:
            self.skipTest("PyYAML not installed (stdlib-only CI container)")
        for path in (FULL, CONTAINED):
            with self.subTest(fixture=os.path.basename(path)):
                rendered = build(manifest_from(path))
                compose = yaml.safe_load(rendered.files["compose.yaml"][0])
                user_data = yaml.safe_load(rendered.files["user-data"][0])
                by_path = {w["path"]: w for w in user_data["write_files"]}
                # The reader this file uses agrees with a real YAML parser.
                for wpath, (perms, content) in write_files(rendered.files["user-data"][0]).items():
                    self.assertEqual(by_path[wpath]["permissions"], perms, wpath)
                    entry = by_path[wpath]
                    parsed_content = entry["content"]
                    if entry.get("encoding") == "gz+b64":
                        parsed_content = gzip.decompress(base64.b64decode(parsed_content)).decode()
                    self.assertEqual(parsed_content, content, wpath)
                self.assertEqual(len(by_path), len(write_files(rendered.files["user-data"][0])))
                if path == CONTAINED:
                    ah = compose["services"]["agent-host"]
                    self.assertEqual(list(ah["networks"]), ["agents"])
                    self.assertEqual(
                        list(compose["services"]["core-platform"]["networks"]),
                        ["default", "agents"],
                    )
                    self.assertEqual(list(compose["networks"]), ["agents"])
                else:
                    self.assertNotIn("agent-host", compose["services"])
                    self.assertEqual(by_path[agents.SUDOERS_PATH]["permissions"], "0440")


class ValidateTest(unittest.TestCase):
    def test_each_profile_is_accepted(self):
        for profile in ("full_machine", "contained", "off"):
            with self.subTest(profile=profile):
                errors, m = validate(with_agents(EXAMPLE, {"profile": profile}))
                self.assertEqual(errors, [])
                self.assertEqual(m["agents"]["profile"], profile)

    def test_unknown_profile_is_one_invalid_enum(self):
        errors, m = validate(with_agents(EXAMPLE, {"profile": "full-machine"}))
        self.assertIsNone(m)
        self.assertEqual([(e.code, e.path) for e in errors], [("invalid_enum", "agents.profile")])

    def test_unknown_key_in_the_table_is_refused(self):
        errors, _m = validate(with_agents(EXAMPLE, {"profile": "contained", "sudo": False}))
        self.assertEqual([(e.code, e.path) for e in errors], [("unknown_key", "agents.sudo")])

    def test_absent_table_is_off_and_an_empty_one_is_full_machine(self):
        _e, absent = validate(with_agents(EXAMPLE, None))
        _e, empty = validate(with_agents(EXAMPLE, {}))
        self.assertEqual(absent["agents"]["profile"], "off")
        self.assertEqual(empty["agents"]["profile"], "full_machine")

    def test_mac_accepts_contained_or_off_and_refuses_full_machine(self):
        # Task 01a2c931: a Mac runs the contained agent host. full_machine (a
        # root service on a VM we provision), and the empty table that means
        # full_machine, stay refused.
        for table, ok in (
            (None, True),
            ({"profile": "off"}, True),
            ({"profile": "contained"}, True),
            ({"profile": "full_machine"}, False),
            ({}, False),
        ):
            with self.subTest(table=table):
                errors, _m = validate(with_agents(MAC, table))
                codes = [(e.code, e.path) for e in errors]
                self.assertEqual(codes, [] if ok else [("field_not_applicable", "agents.profile")])
                if not ok:
                    self.assertIn('"contained"', errors[0].message)

    def test_mac_refuses_full_root(self):
        # Unmeasured on any Mac runtime: refused rather than rendered.
        errors, _m = validate(with_agents(MAC, {"profile": "contained", "full_root": True}))
        self.assertEqual(
            [(e.code, e.path) for e in errors], [("field_not_applicable", "agents.full_root")]
        )
        # Positive control: full_root = false, and single-host full_root, validate.
        errors, _m = validate(with_agents(MAC, {"profile": "contained", "full_root": False}))
        self.assertEqual(errors, [])
        errors, _m = validate(with_agents(EXAMPLE, {"profile": "contained", "full_root": True}))
        self.assertEqual(errors, [])


class OffTest(unittest.TestCase):
    def test_absent_and_explicit_off_render_byte_identical_files(self):
        absent = build(manifest_from(EXAMPLE)).redacted()
        _e, off = validate(with_agents(EXAMPLE, {"profile": "off"}))
        explicit = build(off).redacted()
        self.assertEqual(sorted(absent), sorted(explicit))
        for rel in absent:
            self.assertEqual(absent[rel], explicit[rel], rel)

    def test_off_renders_no_agent_literal(self):
        # bin/burrow-migrate and bin/burrow-update name the agent host on every
        # render (migrate_embed.py).
        text, cut = cut_migrate_script("\n".join(build(manifest_from(EXAMPLE)).redacted().values()))
        self.assertEqual(cut, 1)
        text, cut = cut_updater_script(text)
        self.assertEqual(cut, 1)
        for literal in ("AGENT_HOST", "agent-host", "burrow-agent", "sudoers", "agents"):
            self.assertNotIn(literal, text)
        # Positive control: the same search hits a full_machine render.
        full = "\n".join(build(manifest_from(FULL)).redacted().values())
        for literal in ("AGENT_HOST", "agent-host", "burrow-agent", "sudoers"):
            self.assertIn(literal, full)


class FullMachineTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rendered = build(manifest_from(FULL))
        cls.user_data = cls.rendered.files["user-data"][0]
        cls.files = write_files(cls.user_data)

    def test_sudoers_is_0440_and_exactly_the_group_grant(self):
        perms, text = self.files[agents.SUDOERS_PATH]
        self.assertEqual(perms, "0440")
        self.assertEqual(text, agents.SUDOERS)
        grants = [ln for ln in text.splitlines() if ln and not ln.startswith("#")]
        self.assertEqual(grants, ["%burrow-agents ALL=(ALL) NOPASSWD:ALL"])
        self.assertEqual(agents.SUDOERS_PATH, "/etc/sudoers.d/burrow-agents")

    def test_sudoers_passes_visudo(self):
        visudo = shutil.which("visudo") or (
            "/usr/sbin/visudo" if os.path.exists("/usr/sbin/visudo") else None
        )
        if visudo is None:
            self.skipTest("visudo not installed here (the agent-host image build runs it too)")
        with tempfile.TemporaryDirectory(prefix="sudoers-01a10322-") as tmp:
            good = os.path.join(tmp, "burrow-agents")
            with open(good, "w", encoding="utf-8") as handle:
                handle.write(self.files[agents.SUDOERS_PATH][1])
            ok = subprocess.run([visudo, "-cf", good], capture_output=True, text=True, check=False)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            # Positive control: visudo really rejects a broken file.
            bad = os.path.join(tmp, "broken")
            with open(bad, "w", encoding="utf-8") as handle:
                handle.write("%burrow-agents ALL=(ALL NOPASSWD:ALL\n")
            ko = subprocess.run([visudo, "-cf", bad], capture_output=True, text=True, check=False)
            self.assertNotEqual(ko.returncode, 0)

    def test_both_units_and_the_setup_unit_are_written(self):
        self.assertEqual(
            self.files["/etc/systemd/system/burrow-agent-host.service"],
            ("0644", agents.HOST_UNIT),
        )
        self.assertEqual(
            self.files["/etc/systemd/system/burrow-agent@.service"],
            ("0644", agents.AGENT_TEMPLATE_UNIT),
        )
        setup = self.files["/etc/systemd/system/burrow-agent-host-setup.service"][1]
        self.assertIn("ExecStart=/opt/burrow/bin/burrow-agent-host-setup", setup)
        dropin = self.files["/etc/systemd/system/burrow-agent-host.service.d/10-full-machine.conf"]
        self.assertIn("Requires=burrow-agent-host-setup.service", dropin[1])
        self.assertIn("After=burrow-agent-host-setup.service burrow-stack.service", dropin[1])
        self.assertIn(
            '["systemctl", "enable", "burrow-agent-host-setup.service", "burrow-agent-host.service"]',
            self.user_data,
        )
        self.assertIn(
            "Wants=burrow-agent-host.service",
            self.files["/etc/systemd/system/burrow-stack.service"][1],
        )
        env = self.files["/etc/burrow-agent-host.env"]
        self.assertEqual(env[0], "0600")
        self.assertIn("Read by burrow-agent-host.service only.", env[1])
        # versions.env is not rendered: the copy routine installs the image's own.
        self.assertNotIn("/etc/burrow-agent-host/versions.env", self.files)

    def test_the_cli_pins_are_the_ones_in_versions_env(self):
        pins = [
            ln
            for ln in read(os.path.join(AGENT_HOST_DIR, "versions.env")).splitlines()
            if ln and not ln.startswith("#")
        ]
        self.assertEqual(
            sorted(p.split("=")[0] for p in pins),
            [
                "BUN_VERSION",
                "BURROW_CLI_REF",
                "CLAUDE_CODE_VERSION",
                "CODEX_VERSION",
                "NODE_VERSION",
                "PI_CODING_AGENT_VERSION",
            ],
        )
        # The copy routine puts the image's versions.env (this file: the
        # Dockerfile copies it into the daemon's directory) at VERSIONS_PATH
        # and runs install-tools.sh against it.
        routine = agents.install_script()
        self.assertIn(f'v="$r{agents.VERSIONS_PATH}"', routine)
        self.assertIn('cp "$i/versions.env" "$v.t" && mv "$v.t" "$v"', routine)
        self.assertIn('sh "$i/packaging/install-tools.sh" "$v"', routine)
        dockerfile = read(os.path.join(AGENT_HOST_DIR, "Dockerfile"))
        self.assertIn("COPY versions.env ./versions.env", dockerfile)

    def test_setup_script_uses_the_burrow_group_and_daemon_path(self):
        # services/agent-host/src/ids.ts AGENTS_GROUP and the image's WORKDIR.
        script = self.files["/opt/burrow/bin/burrow-agent-host-setup"][1]
        self.assertIn("groupadd --system burrow-agents", script)
        self.assertIn("dest=/opt/burrow/agent-host", script)
        # The copy is the routine core's updater also runs (one text).
        self.assertTrue(script.endswith(agents._updater().setup_script_tail("never")), script)
        routine = agents.install_script()
        self.assertIn('dest="$r/opt/burrow/agent-host"', routine)
        self.assertIn('"$d" cp "$c:/opt/burrow/agent-host" "$i"', routine)
        ids = read(os.path.join(AGENT_HOST_DIR, "src", "ids.ts"))
        self.assertIn(f'"{agents.AGENTS_GROUP}"', ids)

    def test_setup_script_pulls_the_daemon_before_installing_it(self):
        # Core's updater moves core only. With `--pull missing` alone a reboot
        # reinstalled the boot-day daemon, which ignored core's newer commands
        # (Claude login). The pull comes first and a failed one is not fatal.
        # This fixture preloads its images: nothing to pull.
        script = self.files["/opt/burrow/bin/burrow-agent-host-setup"][1]
        self.assertTrue(script.endswith('"$image" never\n'), script)
        # A droplet pulls from the registry: the routine's `always` pulls first.
        droplet = read(os.path.join(HERE, "golden", "do-droplet", "user-data"))
        self.assertIn('/opt/burrow/bin/burrow-agent-host-install "$image" always\n', droplet)
        routine = agents.install_script()
        pull = '"$d" pull "$1" >/dev/null || echo "pull failed; using the local $1" >&2'
        self.assertIn(pull, routine)
        self.assertLess(routine.index(pull), routine.index('"$d" create --pull "$p" "$1"'))

    def test_the_routine_ships_unless_the_full_updater_is_inline(self):
        # The full updater carries the routine's text and writes it at boot
        # (--write-agent-host-install); a stub or fetched updater cannot, so
        # those renders carry the routine itself.
        tail = agents._updater().setup_script_tail("never")
        self.assertIn("|| /opt/burrow/bin/burrow-update --write-agent-host-install\n", tail)
        self.assertNotIn("/opt/burrow/bin/burrow-agent-host-install", self.files)
        ref = "0123456789abcdef0123456789abcdef01234567"
        stub = write_files(build(manifest_from(FULL), host_files_ref=ref).files["user-data"][0])
        self.assertEqual(
            stub["/opt/burrow/bin/burrow-agent-host-install"], ("0755", agents.install_script())
        )

    def test_agent_host_env_is_0600_and_carries_the_same_token_as_core(self):
        perms, text = self.files[agents.HOST_ENV_PATH]
        self.assertEqual(perms, "0600")
        token = self.rendered.generated["AGENT_HOST_TOKEN"]
        self.assertIn(f"AGENT_HOST_TOKEN={token}\n", text)
        self.assertIn(f"AGENT_HOST_TOKEN={token}\n", self.rendered.files["secrets.env"][0])
        self.assertIn("AGENT_HOST_PROFILE=full_machine\n", text)
        self.assertIn("BURROW_CORE_URL=https://burrow-01a0d69d.test\n", text)
        # Generated values redacted: 'SUITE_' is six urlsafe characters and the
        # file carries AGENT_HOST_TOKEN. Positive control: the same search finds
        # the BURROW_ names the file does carry.
        scan = write_files(self.rendered.redacted()["user-data"])[agents.HOST_ENV_PATH][1]
        self.assertTrue("BURROW_CORE_URL=" in scan, "BURROW_CORE_URL absent")
        self.assertTrue("AGENT_HOST_TOKEN=<secret:AGENT_HOST_TOKEN>\n" in scan, "not redacted")
        self.assertNotIn("SUITE_", scan)
        # Only that: no other secret of the install reaches the host daemon.
        others = [v for k, v in self.rendered.generated.items() if k != "AGENT_HOST_TOKEN"]
        self.assertTrue(others)
        self.assertFalse([v for v in others if v in text])

    def test_no_agent_host_container_and_core_sends_no_internal_url(self):
        services = compose_services(self.rendered.files["compose.yaml"][0])
        self.assertNotIn("agent-host", services)
        self.assertNotIn("networks:", services["core-platform"])
        self.assertNotIn("AGENT_HOST_CORE_URL", self.rendered.files["compose.yaml"][0])

    def test_internal_tls_root_is_trusted_by_the_host(self):
        script = self.files["/opt/burrow/bin/burrow-agent-host-setup"][1]
        self.assertIn("update-ca-certificates", script)
        # Positive control: an acme install has no internal root to trust.
        raw = load(FULL)
        raw["domain"] = {"primary": "burrow.example.com", "tls": "acme", "acme_email": "a@b.co"}
        _e, m = validate(raw)
        acme = write_files(build(m).files["user-data"][0])[
            "/opt/burrow/bin/burrow-agent-host-setup"
        ]
        self.assertNotIn("update-ca-certificates", acme[1])

    def test_the_setup_script_never_writes_the_bwrap_apparmor_profile(self):
        # core task 01a2337d stage 4: the profile grants every local user user
        # namespaces through /usr/bin/bwrap, so the agent host writes it only
        # while an openai_compatible agent is enabled (src/apparmor.ts). A
        # machine with no such agent is left as it was.
        script = self.files["/opt/burrow/bin/burrow-agent-host-setup"][1]
        self.assertNotIn("apparmor", script.lower())
        self.assertNotIn("burrow-bwrap", script)
        self.assertNotIn("userns", script)
        self.assertFalse(hasattr(agents, "BWRAP_APPARMOR"))
        self.assertIn("bubblewrap", agents.FULL_MACHINE_PACKAGES)
        self.assertNotIn("burrow-sandboxed", agents.SUDOERS)

    def test_host_packages_are_added_only_for_full_machine(self):
        for pkg in agents.FULL_MACHINE_PACKAGES:
            self.assertIn(f'  - "{pkg}"', self.user_data)
        plain = build(manifest_from(EXAMPLE)).files["user-data"][0]
        self.assertNotIn('  - "tmux"', plain)

    def test_registry_source_needs_registry_auth_for_the_agent_host_image(self):
        raw = load(FULL)
        raw["images"] = {
            "registry": "ghcr.io/example",
            "source": "registry",
            "refs": {"core-platform": "registry.example.com/core:1"},
        }
        _e, m = validate(raw)
        with self.assertRaises(RenderError) as ctx:
            build(m)
        self.assertEqual(ctx.exception.code, "registry_auth_required")
        self.assertIn("agent-host", ctx.exception.message)


SETUP_UNIT_PATH = "/etc/systemd/system/burrow-agent-host-setup.service"
SETUP_TIMER_PATH = "/etc/systemd/system/burrow-agent-host-setup.timer"
HOST_FILES_UNIT_PATH = "/etc/systemd/system/burrow-host-files.service"
LATE_START = "ExecStartPost=/usr/bin/systemctl --no-block start burrow-agent-host.service"
TIMER_RUNCMD = '["systemctl", "enable", "--now", "burrow-agent-host-setup.timer"]'
TIMER_EXEC_START_POST = "ExecStartPost=-systemctl enable --now burrow-agent-host-setup.timer"
# A hosted full_machine render in fetch mode (test_render.py's golden inputs).
RELAY = os.path.join(FIXTURES, "do-droplet-meetings-relay.toml")
RELAY_AUTH = os.path.join(FIXTURES, "do-droplet-registry-auth.json")
RELAY_CUSTOMER = os.path.join(FIXTURES, "do-droplet-meetings-relay-customer.env")
FETCH_REF = "0123456789abcdef0123456789abcdef01234567"


def blocking_starts(unit_text):
    """ExecStartPost lines that start or restart a unit without --no-block."""
    out = []
    for line in unit_text.splitlines():
        if not line.startswith("ExecStartPost="):
            continue
        words = line.split("=", 1)[1].lstrip("-+!@:").split()
        if not words or not words[0].endswith("systemctl"):
            continue
        if {"start", "restart", "try-restart", "reload-or-restart"} & set(words) and (
            "--no-block" not in words
        ):
            out.append(line)
    return out


def directives(unit_text, name):
    return [ln for ln in unit_text.splitlines() if ln.split("=", 1)[0].strip() == name]


class SetupRetryTest(unittest.TestCase):
    """A failed agent-host setup is retried by a timer, with no give-up, and a
    setup that succeeds late starts the agent host itself (core task 01a27d6c).

    A timer, not Restart=: a oneshot in auto-restart holds its start job open
    across every retry, which keeps multi-user.target and the updater's
    blocking restart of the agent host waiting for as long as the outage lasts.
    """

    @classmethod
    def setUpClass(cls):
        cls.user_data = build(manifest_from(FULL)).files["user-data"][0]
        cls.files = write_files(cls.user_data)
        cls.setup = cls.files[SETUP_UNIT_PATH][1]
        cls.fetch_user_data = build(
            manifest_from(RELAY),
            registry_auth=RELAY_AUTH,
            customer_secrets=RELAY_CUSTOMER,
            host_files_ref=FETCH_REF,
        ).files["user-data"][0]
        cls.fetch_files = write_files(cls.fetch_user_data)

    def test_a_setup_unit_has_no_start_limit_and_starts_the_host_without_blocking(self):
        self.assertEqual(
            directives(self.setup, "StartLimitIntervalSec"), ["StartLimitIntervalSec=0"]
        )
        self.assertEqual(directives(self.setup, "ExecStartPost"), [LATE_START])
        # [Unit] carries the start limit, [Service] the ExecStartPost.
        unit, service = self.setup.split("\n[Service]\n", 1)
        self.assertIn("StartLimitIntervalSec=0", unit)
        self.assertIn(LATE_START, service.split("\n[Install]\n", 1)[0])
        # The image condition stays as it was.
        self.assertIn("ExecStart=/opt/burrow/bin/burrow-agent-host-setup", self.setup)

    def test_b_no_exec_start_post_starts_a_unit_without_no_block(self):
        # Positive control: the checker flags a blocking start and a restart.
        self.assertEqual(
            blocking_starts(
                "ExecStartPost=/usr/bin/systemctl start burrow-agent-host.service\n"
                "ExecStartPost=-systemctl restart x.service\n"
                f"{LATE_START}\n"
            ),
            [
                "ExecStartPost=/usr/bin/systemctl start burrow-agent-host.service",
                "ExecStartPost=-systemctl restart x.service",
            ],
        )
        self.assertTrue(directives(self.setup, "ExecStartPost"), "no ExecStartPost to check")
        self.assertEqual(blocking_starts(self.setup), [])

    def test_c_timer_is_written_0644_every_15_minutes_from_boot(self):
        for files in (self.files, self.fetch_files):
            perms, timer = files[SETUP_TIMER_PATH]
            self.assertEqual(perms, "0644")
            self.assertEqual(directives(timer, "Unit"), ["Unit=burrow-agent-host-setup.service"])
            self.assertEqual(directives(timer, "OnCalendar"), ["OnCalendar=*:0/15"])
            self.assertEqual(directives(timer, "OnBootSec"), ["OnBootSec=15min"])
            self.assertIn("\n[Install]\nWantedBy=timers.target\n", timer)
        self.assertEqual(self.files[SETUP_TIMER_PATH][1], self.fetch_files[SETUP_TIMER_PATH][1])

    def test_d_timer_never_gives_up(self):
        timer = self.files[SETUP_TIMER_PATH][1]
        for name in ("Persistent", "StartLimitIntervalSec", "StartLimitBurst", "RemainAfterElapse"):
            self.assertEqual(directives(timer, name), [], name)

    def test_e_runcmd_and_the_host_files_retry_enable_the_timer_now(self):
        self.assertIn(f"  - {TIMER_RUNCMD}\n", self.user_data)
        self.assertIn(f"  - {TIMER_RUNCMD}\n", self.fetch_user_data)
        retry = self.fetch_files[HOST_FILES_UNIT_PATH][1]
        self.assertIn(TIMER_EXEC_START_POST, directives(retry, "ExecStartPost"))
        # After the units are enabled, so daemon-reload has already seen it.
        posts = directives(retry, "ExecStartPost")
        self.assertLess(
            posts.index("ExecStartPost=-systemctl daemon-reload"),
            posts.index(TIMER_EXEC_START_POST),
        )

    def test_f_setup_unit_has_no_restart(self):
        # Positive control: the same reader finds the host unit's Restart=.
        self.assertEqual(directives(agents.HOST_UNIT, "Restart"), ["Restart=always"])
        self.assertEqual(directives(self.setup, "Restart"), [])
        self.assertNotIn("Restart=", self.setup)

    def test_g_off_and_contained_render_no_timer(self):
        self.assertIn("burrow-agent-host-setup.timer", self.user_data)
        for path in (EXAMPLE, CONTAINED):
            user_data = build(manifest_from(path)).files["user-data"][0]
            self.assertNotIn("burrow-agent-host-setup", user_data, path)


class ContainedTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rendered = build(manifest_from(CONTAINED))
        cls.compose = cls.rendered.files["compose.yaml"][0]
        cls.services = compose_services(cls.compose)
        cls.files = write_files(cls.rendered.files["user-data"][0])

    def test_agent_host_is_on_the_agents_network_only(self):
        block = self.services["agent-host"]
        self.assertIn("    networks:\n      agents: {}\n", block)
        self.assertNotIn("default", block)
        self.assertIn("\nnetworks:\n  agents: {}\n", self.compose)

    def test_core_platform_is_the_only_service_on_both_networks(self):
        self.assertIn(
            "    networks:\n      default: {}\n      agents: {}\n", self.services["core-platform"]
        )
        on_agents = sorted(s for s, b in self.services.items() if "      agents: {}" in b)
        self.assertEqual(on_agents, ["agent-host", "core-platform"])
        # Postgres stays on the default network only.
        self.assertNotIn("networks:", self.services["core-postgres"])

    def test_agent_host_reads_only_its_own_env_file(self):
        block = self.services["agent-host"]
        self.assertIn('    env_file:\n      - "agent-host.env"\n', block)
        self.assertNotIn("secrets.env", block)
        own = self.rendered.files["agent-host.env"]
        self.assertEqual(own[1], 0o600)
        token = self.rendered.generated["AGENT_HOST_TOKEN"]
        self.assertIn(f"AGENT_HOST_TOKEN={token}\n", own[0])
        others = [v for k, v in self.rendered.generated.items() if k != "AGENT_HOST_TOKEN"]
        self.assertTrue(others)
        self.assertFalse([v for v in others if v in own[0]])
        # core-platform still reads the token from secrets.env.
        self.assertIn(f"AGENT_HOST_TOKEN={token}\n", self.rendered.files["secrets.env"][0])

    def test_agents_reach_core_on_the_agents_network(self):
        self.assertIn(
            'AGENT_HOST_CORE_URL: "http://core-platform:4000"', self.services["core-platform"]
        )
        block = self.services["agent-host"]
        self.assertIn('BURROW_CORE_URL: "http://core-platform:4000"', block)
        self.assertNotIn("SUITE_", block)
        self.assertIn('AGENT_HOST_PROFILE: "contained"', self.services["agent-host"])

    def test_agent_host_runs_systemd_with_persistent_homes(self):
        block = self.services["agent-host"]
        self.assertIn('image: "ghcr.io/example/burrow-agent-host:latest"', block)
        self.assertIn('stop_signal: "SIGRTMIN+3"', block)
        self.assertIn('- "agent-homes:/home"', block)
        self.assertIn('- "/run"', block)

    def test_no_sudoers_and_no_agent_host_unit_on_the_host(self):
        self.assertTrue(self.files)  # positive control: the reader found write_files
        for path in self.files:
            self.assertNotIn("sudoers", path)
            self.assertNotIn("burrow-agent", path)
        user_data, cut = cut_migrate_script(self.rendered.files["user-data"][0])
        self.assertEqual(cut, 1)  # bin/burrow-migrate (migrate_embed.py)
        self.assertNotIn("sudoers", user_data)
        self.assertNotIn("NOPASSWD", user_data)


def mac_build(raw):
    errors, normalized = validate(raw)
    if errors:
        raise AssertionError(f"mac manifest is invalid: {errors}")
    return build(normalized, customer_secrets=MAC_CUSTOMER, registry_auth=MAC_REGISTRY_AUTH)


class MacContainedTest(unittest.TestCase):
    """Task 01a2c931: target mac renders the contained agent host.

    The same shape as ContainedTest (single-host), on mac.py's output layer,
    which used to drop every service's networks and wrote no own env file.
    """

    @classmethod
    def setUpClass(cls):
        cls._detectors = dict(registry.MEDIA_IP_DETECTORS)
        registry.MEDIA_IP_DETECTORS["lan"] = lambda: "192.0.2.10"  # RFC 5737
        cls.addClassCleanup(registry.MEDIA_IP_DETECTORS.update, cls._detectors)
        cls.rendered = mac_build(with_agents(MAC_LITE, {"profile": "contained"}))
        cls.compose = cls.rendered.files["compose.yaml"][0]
        cls.services = compose_services(cls.compose)

    def test_agent_host_is_on_the_agents_network_only(self):
        block = self.services["agent-host"]
        self.assertIn("    networks:\n      agents: {}\n", block)
        self.assertNotIn("default", block)
        self.assertIn("\nnetworks:\n  agents: {}\n", self.compose)

    def test_core_platform_is_the_only_service_on_both_networks(self):
        self.assertIn(
            "    networks:\n      default: {}\n      agents: {}\n", self.services["core-platform"]
        )
        on_agents = sorted(s for s, b in self.services.items() if "      agents: {}" in b)
        self.assertEqual(on_agents, ["agent-host", "core-platform"])
        # Postgres stays on the default network only, and Caddy keeps no
        # single-host alias block (core's OIDC discovery goes through the edge).
        self.assertNotIn("networks:", self.services["core-postgres"])
        self.assertNotIn("networks:", self.services["caddy"])
        self.assertNotIn("aliases", self.compose)

    def test_agent_host_env_is_0600_and_holds_only_the_token(self):
        block = self.services["agent-host"]
        self.assertIn('    env_file:\n      - "agent-host.env"\n', block)
        self.assertNotIn("secrets.env", block)
        text, mode = self.rendered.files["agent-host.env"]
        self.assertEqual(mode, 0o600)
        token = self.rendered.generated["AGENT_HOST_TOKEN"]
        lines = [ln for ln in text.splitlines() if ln and not ln.startswith("#")]
        self.assertEqual(lines, [f"AGENT_HOST_TOKEN={token}"])
        # core-platform still reads the token from secrets.env.
        self.assertIn(f"AGENT_HOST_TOKEN={token}\n", self.rendered.files["secrets.env"][0])

    def test_compose_holds_no_secret_value(self):
        values = list(self.rendered.generated.values()) + list(self.rendered.customer.values())
        self.assertIn("AGENT_HOST_TOKEN", self.rendered.generated)  # control
        self.assertTrue(values)
        self.assertFalse([v for v in values if v and v in self.compose])
        # Positive control: the same search finds them in secrets.env.
        secrets_text = self.rendered.files["secrets.env"][0]
        self.assertIn(self.rendered.generated["AGENT_HOST_TOKEN"], secrets_text)

    def test_agent_host_runs_systemd_with_persistent_homes(self):
        block = self.services["agent-host"]
        self.assertIn("burrow-agent-host", block)
        self.assertIn('cgroup: "host"', block)
        self.assertIn('stop_signal: "SIGRTMIN+3"', block)
        self.assertIn('- "/sys/fs/cgroup:/sys/fs/cgroup:rw"', block)
        self.assertIn('- "agent-homes:/home"', block)
        self.assertIn('AGENT_HOST_PROFILE: "contained"', block)
        self.assertIn('BURROW_CORE_URL: "http://core-platform:4000"', block)
        self.assertIn(
            'AGENT_HOST_CORE_URL: "http://core-platform:4000"', self.services["core-platform"]
        )
        # full_root is refused on mac, so no runtime socket is ever mounted.
        self.assertNotIn(registry.RUNTIME_SOCKET, self.compose)

    def test_off_and_absent_render_byte_identical_files_with_no_agent_host(self):
        for source in (MAC, MAC_LITE):
            with self.subTest(source=os.path.basename(source)):
                absent = mac_build(with_agents(source, None)).redacted()
                off = mac_build(with_agents(source, {"profile": "off"})).redacted()
                self.assertEqual(sorted(absent), sorted(off))
                for rel in absent:
                    self.assertEqual(absent[rel], off[rel], rel)
                self.assertNotIn("agent-host.env", absent)
                self.assertNotIn("agent-host", absent["compose.yaml"])
                self.assertNotIn("\nnetworks:", absent["compose.yaml"])
        # Positive control: the contained render has both.
        self.assertIn("agent-host.env", self.rendered.files)


class LoginModeTest(unittest.TestCase):
    """[agents] login (core task 01a17b10 stage 1): api_key by default,
    operator opt-in, rendered into core-platform's env as NATIVE_AGENT_LOGIN."""

    def test_the_manifest_default_is_api_key(self):
        for table in ({}, {"profile": "contained"}, {"profile": "full_machine"}):
            with self.subTest(table=table):
                errors, m = validate(with_agents(EXAMPLE, table))
                self.assertEqual(errors, [])
                self.assertEqual(m["agents"]["login"], "api_key")
        _e, absent = validate(with_agents(EXAMPLE, None))
        self.assertEqual(absent["agents"]["login"], "api_key")

    def test_operator_is_accepted_and_anything_else_refused(self):
        errors, m = validate(with_agents(EXAMPLE, {"profile": "contained", "login": "operator"}))
        self.assertEqual(errors, [])
        self.assertEqual(m["agents"]["login"], "operator")
        errors, m = validate(with_agents(EXAMPLE, {"profile": "contained", "login": "oauth"}))
        self.assertIsNone(m)
        self.assertEqual([(e.code, e.path) for e in errors], [("invalid_enum", "agents.login")])

    def core_env(self, table):
        errors, m = validate(with_agents(EXAMPLE, table))
        self.assertEqual(errors, [])
        return compose_services(build(m).files["compose.yaml"][0])["core-platform"]

    def test_core_env_carries_the_mode(self):
        self.assertIn('NATIVE_AGENT_LOGIN: "api_key"', self.core_env({"profile": "contained"}))
        self.assertIn(
            'NATIVE_AGENT_LOGIN: "operator"',
            self.core_env({"profile": "contained", "login": "operator"}),
        )
        self.assertIn(
            'NATIVE_AGENT_LOGIN: "operator"',
            self.core_env({"profile": "full_machine", "login": "operator"}),
        )

    def test_off_renders_no_login_mode(self):
        self.assertNotIn("NATIVE_AGENT_LOGIN", self.core_env({"profile": "off"}))


class StarterKeyTest(unittest.TestCase):
    """[agents] starter_api_key_ref (core Burrow.Starter): a customer-supplied
    secret that lands in core-platform's secrets.env as
    STARTER_ANTHROPIC_API_KEY, never in compose.yaml, and is optional."""

    VALUE = "sk-ant-starter-fake-0123456789abcdef"

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.supplied = os.path.join(self.tmp, "customer.env")
        with open(self.supplied, "w", encoding="utf-8") as handle:
            handle.write(f"BURROW_STARTER_KEY={self.VALUE}\n")

    def table(self, **extra):
        return {"profile": "full_machine", "starter_api_key_ref": "BURROW_STARTER_KEY", **extra}

    def test_the_default_is_no_starter_key(self):
        _e, m = validate(with_agents(EXAMPLE, {"profile": "full_machine"}))
        self.assertIsNone(m["agents"]["starter_api_key_ref"])
        rendered = build(m)
        self.assertNotIn("STARTER_ANTHROPIC_API_KEY", rendered.files["secrets.env"][0])
        self.assertNotIn("STARTER_ANTHROPIC_API_KEY", rendered.files["compose.yaml"][0])

    def test_the_value_lands_in_secrets_env_only(self):
        errors, m = validate(with_agents(EXAMPLE, self.table()))
        self.assertEqual(errors, [])
        rendered = build(m, customer_secrets=self.supplied)
        self.assertIn(
            f"STARTER_ANTHROPIC_API_KEY={self.VALUE}\n", rendered.files["secrets.env"][0]
        )
        for rel, (text, _mode) in rendered.files.items():
            if rel != "secrets.env" and rel != "user-data":
                self.assertNotIn(self.VALUE, text, rel)
        # (user-data legitimately carries secrets.env, mode 0600.)
        # A secret the container reads is not also parked in customer-secrets.env.
        self.assertNotIn("customer-secrets.env", rendered.files)
        self.assertNotIn("STARTER_ANTHROPIC_API_KEY: ", rendered.files["compose.yaml"][0])

    def test_the_value_must_be_supplied(self):
        _e, m = validate(with_agents(EXAMPLE, self.table()))
        with self.assertRaises(RenderError) as ctx:
            build(m)
        self.assertEqual(ctx.exception.code, "customer_secret_missing")
        self.assertEqual(ctx.exception.path, "agents.starter_api_key_ref")

    def test_a_ref_is_a_name_not_a_value(self):
        errors, _m = validate(
            with_agents(EXAMPLE, self.table(starter_api_key_ref="sk-ant-real-value"))
        )
        self.assertEqual(
            [(e.code, e.path) for e in errors], [("invalid_value", "agents.starter_api_key_ref")]
        )

    def test_profile_off_refuses_it(self):
        errors, _m = validate(with_agents(EXAMPLE, self.table(profile="off")))
        self.assertEqual(
            [(e.code, e.path) for e in errors],
            [("field_not_applicable", "agents.starter_api_key_ref")],
        )


class FullRootTest(unittest.TestCase):
    """[agents] full_root (core task 01a17b10 stage 3): off unless enabled; on
    mounts exactly one runtime socket into the contained agent-host container."""

    SOCKET = "/var/run/docker.sock"

    def render(self, table):
        errors, m = validate(with_agents(EXAMPLE, table))
        self.assertEqual(errors, [])
        rendered = build(m)
        return rendered, compose_services(rendered.files["compose.yaml"][0])

    def test_the_manifest_default_is_off(self):
        for table in ({}, {"profile": "contained"}, {"profile": "full_machine"}):
            with self.subTest(table=table):
                errors, m = validate(with_agents(EXAMPLE, table))
                self.assertEqual(errors, [])
                self.assertIs(m["agents"]["full_root"], False)

    def test_default_contained_render_mounts_no_socket(self):
        rendered, services = self.render({"profile": "contained"})
        compose = rendered.files["compose.yaml"][0]
        self.assertNotIn("docker.sock", compose)
        self.assertNotIn("AGENT_HOST_FULL_ROOT", compose)
        self.assertIn("agent-host", services)

    def test_full_root_contained_mounts_exactly_one_socket(self):
        rendered, services = self.render({"profile": "contained", "full_root": True})
        compose = rendered.files["compose.yaml"][0]
        self.assertEqual(compose.count(self.SOCKET), 2, "one mount line: host and container path")
        self.assertEqual(services["agent-host"].count(f"{self.SOCKET}:{self.SOCKET}"), 1)
        self.assertIn('AGENT_HOST_FULL_ROOT: "true"', services["agent-host"])
        for name, block in services.items():
            if name != "agent-host":
                self.assertNotIn("docker.sock", block, name)

    def test_full_machine_mounts_nothing_but_advertises(self):
        rendered, _ = self.render({"profile": "full_machine"})
        user_data = rendered.files["user-data"][0]
        self.assertNotIn("docker.sock", rendered.files["compose.yaml"][0])
        self.assertNotIn("AGENT_HOST_FULL_ROOT=true", user_data)
        rendered, _ = self.render({"profile": "full_machine", "full_root": True})
        self.assertNotIn("docker.sock", rendered.files["compose.yaml"][0])
        self.assertIn("AGENT_HOST_FULL_ROOT=true", rendered.files["user-data"][0])

    def test_off_profile_ignores_full_root(self):
        rendered, _ = self.render({"profile": "off", "full_root": True})
        self.assertNotIn("docker.sock", rendered.files["compose.yaml"][0])


class PackagingTest(unittest.TestCase):
    """The installer's copies are the files the agent-host image ships."""

    def test_embedded_texts_equal_the_agent_host_files(self):
        for name, path in (
            ("SUDOERS", "packaging/sudoers-burrow-agents"),
            ("HOST_UNIT", "packaging/burrow-agent-host.service"),
            ("AGENT_TEMPLATE_UNIT", "packaging/burrow-agent@.service"),
        ):
            with self.subTest(name=name):
                self.assertEqual(getattr(agents, name), read(os.path.join(AGENT_HOST_DIR, path)))

    def test_the_image_installs_the_same_files_and_checks_the_sudoers(self):
        dockerfile = read(os.path.join(AGENT_HOST_DIR, "Dockerfile"))
        self.assertIn(
            "install -m 0440 packaging/sudoers-burrow-agents /etc/sudoers.d/burrow-agents",
            dockerfile,
        )
        self.assertIn("visudo -cf /etc/sudoers.d/burrow-agents", dockerfile)
        # The setup script copies the daemon from where the image puts it.
        self.assertIn(f"WORKDIR {agents.INSTALL_ROOT}/agent-host", dockerfile)
        self.assertIn("RUN sh ./packaging/install-tools.sh ./versions.env", dockerfile)
        self.assertIn('CMD ["/sbin/init"]', dockerfile)

    def test_ci_pushes_the_image_when_this_trees_image_is_missing(self):
        # What the release script does is in scripts/test/release_tags_test.py.
        text = read(CI_WORKFLOW)
        job = text.split("\n  build-and-push-agent-host:\n", 1)[1]
        job = re.split(r"^  [a-z#]", job, maxsplit=1, flags=re.MULTILINE)[0]
        self.assertIn('release_tags.py agent-host-needed "$TREE" >> "$GITHUB_OUTPUT"', job)
        push = job.split("- name: Build and push agent-host by digest\n", 1)[1]
        self.assertIn("if: steps.image.outputs.needed == 'true'", push)
        self.assertIn("ghcr.io/getburrowing/burrow-agent-host", push)
        self.assertNotIn("docker.io", push)
        self.assertIn("if: github.event_name == 'push' && github.ref == 'refs/heads/main'", job)


if __name__ == "__main__":
    unittest.main()
