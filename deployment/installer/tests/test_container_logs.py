"""Every cloud-init render bounds Docker's container logs.

Docker's default json-file log driver keeps every line a container writes, with
no size limit, so a chatty container can fill the host's disk. Each cloud-init
user-data therefore writes /etc/docker/daemon.json with a log driver that
rotates. write_files runs before package install, so dockerd starts with it.

Checked for every cloud-init golden case, both the fresh render and the golden
user-data on disk, and for the worst hosted plan (the one
test_user_data_size.py guards). The config is judged by what it does, not by
its text: the ``local`` driver (rotating, compressed; 20m x 5 by default), or
json-file (or no driver, which means json-file) with ``log-opts.max-size`` set.
"""

import base64
import copy
import gzip
import json
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)

from test_render import (
    GOLDEN,
    GOLDEN_CASES,
    GOLDEN_CUSTOMER_SECRETS,
    GOLDEN_HOST_FILES_REF,
    GOLDEN_REGISTRY_AUTH,
    manifest_from,
)
from test_user_data_size import CUSTOMER_SECRETS, REGISTRY_AUTH, S3, SUPPORT_FIXTURE, valid

from burrow_install import templates
from burrow_install.manifest import load
from burrow_install.render import build

DAEMON_JSON = "/etc/docker/daemon.json"
STACK_UNIT = f"/etc/systemd/system/{templates.STACK_UNIT_NAME}"

# Every golden case that renders cloud-init user-data. A new one is added here
# on purpose, so its logs are checked too (the mac targets have no user-data).
CLOUD_INIT_CASES = {
    "do-droplet",
    "do-droplet-8gb",
    "do-droplet-support",
    "do-droplet-meetings",
    "do-droplet-meetings-relay",
    "single-host",
    "single-host-memory-off",
    "single-host-agents-full",
    "single-host-agents-contained",
    "single-host-sharing-on",
}

ENTRY_START = "  - path: "
KEY_PAD = "    "
BLOCK_PAD = "      "


def write_files_entries(user_data):
    """[{key: value}] for each write_files entry of a rendered user-data.

    Reads the subset of YAML templates.yaml_lines emits: entries start with
    ``  - path: "..."``, keys sit at four spaces, a ``|`` value's lines at six.
    A gz+b64 content (or the goldens' decoded display of one) is returned
    decoded under ``content``.
    """
    lines = user_data.split("\n")
    start = lines.index("write_files:") + 1
    entries = []
    i = start
    while i < len(lines):
        line = lines[i]
        if line.startswith(ENTRY_START):
            entries.append({})
            line = KEY_PAD + line[len(ENTRY_START) - len("path: ") :]
        elif not line.startswith(KEY_PAD):
            break
        key, _, value = line[len(KEY_PAD) :].partition(": ")
        i += 1
        if value == "|":
            block = []
            while i < len(lines) and (lines[i].startswith(BLOCK_PAD) or lines[i] == ""):
                block.append(lines[i][len(BLOCK_PAD) :])
                i += 1
            value = "\n".join(block).rstrip("\n") + "\n"
        else:
            value = json.loads(value)
        if key == "content" and entries[-1].get("encoding") == "gz+b64":
            value = gzip.decompress(base64.b64decode(value)).decode("utf-8")
        elif key.startswith("content ("):
            key = "content"
        entries[-1][key] = value
    return entries


def bounds_logs(config):
    """True when a daemon.json config caps each container's log storage."""
    driver = config.get("log-driver")
    if driver == "local":
        return True
    if driver in (None, "json-file"):
        return bool(config.get("log-opts", {}).get("max-size"))
    return False


def render_case(case):
    rendered = build(
        manifest_from(GOLDEN_CASES[case]),
        registry_auth=GOLDEN_REGISTRY_AUTH.get(case),
        customer_secrets=GOLDEN_CUSTOMER_SECRETS.get(case),
        host_files_ref=GOLDEN_HOST_FILES_REF,
    )
    return rendered.files["user-data"][0]


def render_worst_hosted_plan():
    raw = copy.deepcopy(load(SUPPORT_FIXTURE))
    raw["install"]["hosted"] = True
    raw["backup"] = dict(S3)
    with tempfile.TemporaryDirectory() as tmp:
        supplied = os.path.join(tmp, "customer.env")
        with open(supplied, "w", encoding="utf-8") as handle:
            handle.write(CUSTOMER_SECRETS)
        rendered = build(
            valid(raw),
            registry_auth=REGISTRY_AUTH,
            customer_secrets=supplied,
            host_files_ref=GOLDEN_HOST_FILES_REF,
        )
    return rendered.files["user-data"][0]


class ContainerLogsBounded(unittest.TestCase):
    def check(self, label, user_data):
        entries = write_files_entries(user_data)
        paths = [entry.get("path") for entry in entries]
        # Positive control: the extractor reads the entries at all.
        self.assertIn(STACK_UNIT, paths, f"{label}: extractor did not find the stack unit")
        stack = next(e for e in entries if e.get("path") == STACK_UNIT)
        self.assertIn("[Unit]", stack["content"], f"{label}: stack unit content not read")
        daemon = [e for e in entries if e.get("path") == DAEMON_JSON]
        self.assertEqual(len(daemon), 1, f"{label}: want exactly one {DAEMON_JSON} entry")
        entry = daemon[0]
        # Written as path + content only; root:root 0644 are write_files' defaults.
        self.assertEqual(set(entry), {"path", "content"}, f"{label}: {sorted(entry)}")
        config = json.loads(entry["content"])
        self.assertIsInstance(config, dict, label)
        self.assertTrue(bounds_logs(config), f"{label}: {config!r} leaves logs unbounded")

    def test_checked_cases_are_every_cloud_init_case(self):
        with_user_data = {
            case for case in GOLDEN_CASES if os.path.exists(os.path.join(GOLDEN, case, "user-data"))
        }
        self.assertEqual(with_user_data, CLOUD_INIT_CASES)
        self.assertEqual(len(CLOUD_INIT_CASES), 10)

    def test_rendered_user_data(self):
        for case in sorted(CLOUD_INIT_CASES):
            with self.subTest(case=case):
                self.check(f"{case} (render)", render_case(case))

    def test_golden_user_data(self):
        for case in sorted(CLOUD_INIT_CASES):
            with self.subTest(case=case):
                path = os.path.join(GOLDEN, case, "user-data")
                with open(path, encoding="utf-8") as handle:
                    self.check(f"{case} (golden)", handle.read())

    def test_worst_hosted_plan(self):
        self.check("do-droplet-support + hosted + s3-compatible backup", render_worst_hosted_plan())

    def test_predicate(self):
        # The predicate itself can say no.
        self.assertTrue(bounds_logs({"log-driver": "local"}))
        self.assertTrue(bounds_logs({"log-opts": {"max-size": "10m"}}))
        self.assertTrue(bounds_logs({"log-driver": "json-file", "log-opts": {"max-size": "10m"}}))
        self.assertFalse(bounds_logs({}))
        self.assertFalse(bounds_logs({"log-driver": "json-file"}))
        self.assertFalse(bounds_logs({"log-driver": "json-file", "log-opts": {"max-file": "3"}}))
        self.assertFalse(bounds_logs({"log-driver": "syslog"}))


if __name__ == "__main__":
    unittest.main()
