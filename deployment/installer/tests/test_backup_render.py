"""Single-host backup job (core task 01a17b10 stage 5).

A hosted install defaults to a backup target and renders a systemd timer, the
dump and volume steps and retention; `target = none` renders nothing; backup
credentials are secret refs only.
"""

import copy
import os
import re
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

from burrow_install.manifest import load
from burrow_install.render import build
from burrow_install.validate import validate

REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
EXAMPLE = os.path.join(REPO, "deployment", "examples", "single-host.install.toml")
BACKUP_DIR = os.path.join(os.path.dirname(HERE), "backup")

# Distinctive values: they must reach customer-secrets.env and nowhere else.
ACCESS_VALUE = "AKIA-fixture-access-value-7d41"
SECRET_VALUE = "fixture-secret-value-93bb0c5e"
S3 = {
    "target": "s3-compatible",
    "bucket": "example-bucket",
    "endpoint": "https://s3.example.test",
    "region": "r1",
    "access_key_ref": "BACKUP_ACCESS_KEY",
    "secret_key_ref": "BACKUP_SECRET_KEY",
}


def raw_manifest(hosted=False, backup=None):
    raw = copy.deepcopy(load(EXAMPLE))
    raw["install"]["hosted"] = hosted
    if backup is None:
        raw.pop("backup", None)
    else:
        raw["backup"] = backup
    return raw


def valid(raw):
    errors, normalized = validate(raw)
    assert not errors, [e.line() for e in errors]
    return normalized


def render(raw, **kwargs):
    return build(valid(raw), **kwargs)


def user_data(rendered):
    return rendered.files["user-data"][0]


def all_text(rendered):
    return "\n".join(text for text, _mode in rendered.files.values())


class HostedDefault(unittest.TestCase):
    def test_hosted_without_a_backup_table_defaults_to_local_path(self):
        m = valid(raw_manifest(hosted=True))
        self.assertEqual(m["backup"]["target"], "local-path")
        self.assertTrue(m["backup"]["path"].startswith("/"))

    def test_hosted_default_renders_timer_dump_volumes_and_retention(self):
        rendered = render(raw_manifest(hosted=True))
        ud = user_data(rendered)
        self.assertIn("burrow-backup.timer", ud)
        self.assertIn("OnCalendar=", ud)
        self.assertIn("burrow-backup.service", ud)
        self.assertIn("enable", ud)
        conf = rendered.files["backup.conf"][0]
        self.assertIn("TARGET=local-path", conf)
        self.assertIn("KEEP=14", conf)
        self.assertIn("_core-data", conf)
        script = rendered.files["bin/burrow-backup"][0]
        self.assertIn("pg_dump", script)
        self.assertIn("tar", script)
        self.assertIn("oldest_over_keep", script)
        self.assertIn("rotated", script)
        self.assertIn("bin/burrow-restore-drill", rendered.files)
        # The same script is what cloud-init writes (gz+b64: templates.COMPRESSED_FILES).
        from test_agents_render import write_files

        self.assertEqual(write_files(ud)["/opt/burrow/bin/burrow-backup"][1], script)

    def test_hosted_target_none_is_refused(self):
        errors, _ = validate(raw_manifest(hosted=True, backup={"target": "none"}))
        self.assertEqual([e.code for e in errors], ["backup_required_hosted"])

    def test_hosted_opt_out_allows_none_and_renders_nothing(self):
        raw = raw_manifest(hosted=True, backup={"target": "none", "hosted_opt_out": True})
        rendered = render(raw)
        self.assertNotIn("backup.conf", rendered.files)
        self.assertNotIn("burrow-backup", all_text(rendered))

    def test_opt_out_contradicting_a_target_is_refused(self):
        raw = raw_manifest(
            hosted=True, backup={"target": "local-path", "path": "/b", "hosted_opt_out": True}
        )
        errors, _ = validate(raw)
        self.assertEqual([e.code for e in errors], ["invalid_value"])


class ImagePins(unittest.TestCase):
    """Every image ref in templates.py is a digest-pinned ghcr mirror."""

    def test_every_image_constant_is_a_pinned_mirror(self):
        from burrow_install import templates

        refs = {n: v for n, v in vars(templates).items() if n.endswith("_IMAGE")}
        self.assertIn("AWS_CLI_IMAGE", refs)
        for name, ref in sorted(refs.items()):
            with self.subTest(name):
                self.assertRegex(
                    ref, r"^ghcr\.io/getburrowing/[a-z0-9._-]+:[\w.-]+@sha256:[0-9a-f]{64}$"
                )

    def test_every_quoted_image_ref_in_templates_is_pinned(self):
        src = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
            "burrow_install",
            "templates.py",
        )
        with open(src, encoding="utf-8") as handle:
            text = handle.read()
        for ref in re.findall(r"[\"'](?:docker\.io/|amazon/)[^\"'\s]+[\"']", text):
            self.fail(f"Docker Hub image ref in templates.py: {ref}")


class TargetNone(unittest.TestCase):
    def test_not_hosted_default_renders_nothing(self):
        rendered = render(raw_manifest(hosted=False))
        for rel in ("backup.conf", "bin/burrow-backup", "bin/burrow-restore-drill"):
            self.assertNotIn(rel, rendered.files)
        self.assertNotIn("burrow-backup", all_text(rendered))

    def test_explicit_none_renders_nothing(self):
        rendered = render(raw_manifest(backup={"target": "none"}))
        self.assertNotIn("burrow-backup", all_text(rendered))


class S3Credentials(unittest.TestCase):
    def rendered(self):
        with tempfile.TemporaryDirectory() as tmp:
            supplied = os.path.join(tmp, "customer.env")
            with open(supplied, "w", encoding="utf-8") as handle:
                handle.write(
                    f"BACKUP_ACCESS_KEY={ACCESS_VALUE}\nBACKUP_SECRET_KEY={SECRET_VALUE}\n"
                )
            return render(raw_manifest(hosted=True, backup=dict(S3)), customer_secrets=supplied)

    def test_refs_only_in_every_rendered_file_but_the_secret_env(self):
        rendered = self.rendered()
        self.assertIn("ACCESS_KEY_REF=BACKUP_ACCESS_KEY", rendered.files["backup.conf"][0])
        # Positive control: the values do reach the 0600 customer-secrets.env.
        self.assertIn(SECRET_VALUE, rendered.files["customer-secrets.env"][0])
        self.assertEqual(rendered.files["customer-secrets.env"][1], 0o600)
        for rel, (text, _mode) in rendered.files.items():
            if rel in ("customer-secrets.env", "user-data"):
                continue
            self.assertNotIn(ACCESS_VALUE, text, rel)
            self.assertNotIn(SECRET_VALUE, text, rel)
        # user-data carries customer-secrets.env verbatim (it is mode 0600 too);
        # nothing from the backup job itself may hold a value.
        for rel in ("backup.conf", "bin/burrow-backup", "bin/burrow-restore-drill"):
            self.assertNotIn(SECRET_VALUE, rendered.files[rel][0])
        redacted = rendered.redacted()
        for rel, text in redacted.items():
            self.assertNotIn(ACCESS_VALUE, text, rel)
            self.assertNotIn(SECRET_VALUE, text, rel)

    def test_service_reads_the_secret_env_and_script_never_echoes_it(self):
        rendered = self.rendered()
        ud = user_data(rendered)
        self.assertIn("EnvironmentFile=/opt/burrow/customer-secrets.env", ud)
        script = rendered.files["bin/burrow-backup"][0]
        self.assertNotIn("set -x", script.replace("set +x", ""))
        # Credentials travel as `-e NAME`, never `-e NAME=value`.
        self.assertNotIn("AWS_SECRET_ACCESS_KEY=$", script.split("aws_run()")[1].split("}")[0])

    def test_local_path_has_no_secret_environment_file(self):
        ud = user_data(render(raw_manifest(hosted=True)))
        self.assertNotIn("EnvironmentFile=/opt/burrow/customer-secrets.env", ud)


class Scripts(unittest.TestCase):
    def test_scripts_parse(self):
        for name in ("burrow-backup.sh", "burrow-restore-drill.sh"):
            result = subprocess.run(
                ["bash", "-n", os.path.join(BACKUP_DIR, name)], capture_output=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_drill_prints_restored_lines_only(self):
        with open(os.path.join(BACKUP_DIR, "burrow-restore-drill.sh"), encoding="utf-8") as handle:
            text = handle.read()
        self.assertIn('echo "restored $name $rows"', text)


# A stand-in for the docker CLI: logs each call's argv on one line and answers
# the drill's postgres calls. FAKE_TABLES is what the table count returns.
FAKE_DOCKER = """#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_DOCKER_LOG"
case "$*" in
  *"count(*) from pg_tables"*) echo "$FAKE_TABLES" ;;
  *"quote_ident(tablename)"*) [ "$FAKE_TABLES" -gt 0 ] && echo t ;;
  *"from public."*) echo 3 ;;
esac
exit 0
"""


class DrillCleanup(unittest.TestCase):
    """The drill's own throwaway postgres is removed with its anonymous volume."""

    def run_drill(self, tables):
        tmp = tempfile.mkdtemp()
        self.addCleanup(subprocess.run, ["rm", "-rf", tmp], check=False)
        bindir = os.path.join(tmp, "bin")
        os.mkdir(bindir)
        shim = os.path.join(bindir, "docker")
        with open(shim, "w", encoding="utf-8") as handle:
            handle.write(FAKE_DOCKER)
        os.chmod(shim, 0o755)
        root = os.path.join(tmp, "backups")
        snap = os.path.join(root, "20261219T000000Z")
        os.makedirs(snap)
        with open(os.path.join(snap, "MANIFEST"), "w", encoding="utf-8") as handle:
            handle.write("db fakedb\n")
        open(os.path.join(snap, "fakedb.dump"), "wb").close()
        conf = os.path.join(tmp, "backup.conf")
        with open(conf, "w", encoding="utf-8") as handle:
            handle.write("HELPER_IMAGE=fake-image\n")
        scratch = os.path.join(tmp, "scratch")
        os.mkdir(scratch)
        log = os.path.join(tmp, "docker.log")
        env = dict(os.environ)
        env.pop("DRILL_PG_CONTAINER", None)
        env.update(
            PATH=bindir + os.pathsep + env.get("PATH", ""),
            BURROW_BACKUP_CONF=conf,
            BURROW_BACKUP_TMP=scratch,
            FAKE_DOCKER_LOG=log,
            FAKE_TABLES=str(tables),
        )
        result = subprocess.run(
            ["bash", os.path.join(BACKUP_DIR, "burrow-restore-drill.sh"), root],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )
        with open(log, encoding="utf-8") as handle:
            calls = [line.split() for line in handle.read().splitlines()]
        return result, calls

    def assert_removed_with_volume(self, calls):
        runs = [c for c in calls if c[:2] == ["run", "-d"]]
        self.assertEqual(len(runs), 1, calls)
        container = runs[0][runs[0].index("--name") + 1]
        self.assertRegex(container, r"^burrow-drill-\d+$")
        rms = [c for c in calls if c[:1] == ["rm"]]
        self.assertEqual(len(rms), 1, calls)
        self.assertIn("-f", rms[0])
        self.assertIn("-v", rms[0])
        self.assertEqual(rms[0][-1], container)
        for call in calls:
            self.assertNotIn("prune", call)
            self.assertNotIn("volume", call)

    def test_success_removes_container_and_volume(self):
        result, calls = self.run_drill(tables=1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("restored fakedb 3", result.stdout)
        self.assert_removed_with_volume(calls)

    def test_failure_still_removes_container_and_volume(self):
        result, calls = self.run_drill(tables=0)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("restored no tables", result.stderr)
        self.assert_removed_with_volume(calls)


if __name__ == "__main__":
    unittest.main()
