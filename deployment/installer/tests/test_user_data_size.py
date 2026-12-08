"""Hosted cloud-init user-data stays under DigitalOcean's cap (core task 01a1b362 stage 3).

DigitalOcean refuses a droplet create whose user_data is over 64 KiB (65,536
bytes). The rendered user-data is sent as is, so a host-file addition that
breaks it fails here in CI, not at droplet create. LIMIT stays 65,024 (the
cap minus 512 B): the guard is the cap, and the headroom test below asks for
4,096 B more.

Measured rendered ``user-data`` bytes (gz+b64 entries encoded, as sent; the
golden files show them decoded) on the 01a252f0 tree at c73f59eb1 (start stamp),
on Linux:

    plan                                            stock zlib   zlib-ng   headroom
    do-droplet-support + hosted + s3 backup (worst)     25,950    25,950     39,074
    do-droplet-support golden as-is                     23,248    23,248     41,776

    stock zlib: Python 3.12.14, zlib 1.3.2 (the zlib production and CI use)
    zlib-ng:    Python 3.13.7, zlib 1.3.1.zlib-ng

Before fetch mode, at main 97c6834fd, the worst plan was 64,943 B (stock) and
65,003 B (zlib-ng): zlib-ng's deflate is larger on the big scripts.

Fetch mode (burrow_install/host_files.py, task 01a252f0): a support render
whose images are not preloaded leaves out the host scripts that are byte-for-
byte copies of core repo files (the updater, the migrate, backup and support
scripts, and the agent host's versions.env, sudoers file and units). User-data
carries bin/burrow-host-files instead, which fetches them at first boot from
the pinned core commit, each checked against a sha256 written in user-data.
Their size no longer counts here: a bigger updater or a burrow-cli re-pin
changes a 64-hex pin, never the byte count
(test_bundled_file_growth_does_not_move_size); bin/burrow-host-files ships
as a literal block, not gz+b64, because deflate's output on hex moves by a few
bytes when a pin changes (it costs about 3.4 KB). The failure message names the
interpreter, its zlib and the ten largest entries, so a red run says which
input grew.
"""

import copy
import os
import re
import sys
import tempfile
import unittest
import zlib
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

from burrow_install import agents, templates  # noqa: E402
from burrow_install.manifest import load  # noqa: E402
from burrow_install.render import build  # noqa: E402
from burrow_install.validate import validate  # noqa: E402

RENDER_FIXTURES = os.path.join(HERE, "render_fixtures")
SUPPORT_FIXTURE = os.path.join(RENDER_FIXTURES, "do-droplet-support.toml")
REGISTRY_AUTH = os.path.join(RENDER_FIXTURES, "do-droplet-registry-auth.json")

DO_CAP = 64 * 1024
LIMIT = DO_CAP - 512
HEADROOM_TARGET = 4096

S3 = {
    "target": "s3-compatible",
    "bucket": "example-bucket",
    "endpoint": "https://s3.example.test",
    "region": "r1",
    "access_key_ref": "BACKUP_ACCESS_KEY",
    "secret_key_ref": "BACKUP_SECRET_KEY",
}
# Fixture values, not anyone's credentials.
CUSTOMER_SECRETS = (
    "BACKUP_ACCESS_KEY=AKIA-fixture-access-value-7d41\n"
    "BACKUP_SECRET_KEY=fixture-secret-value-93bb0c5e\n"
)
# A fixed fixture core commit for fetch mode (burrow_install/host_files.py):
# the installer CI container has no git to read one from. Not a real commit.
HOST_FILES_REF = "0123456789abcdef0123456789abcdef01234567"
WORST = "do-droplet-support + hosted + s3-compatible backup"


def valid(raw):
    errors, normalized = validate(raw)
    if errors:
        raise AssertionError([e.line() for e in errors])
    return normalized


def render_user_data(raw, customer_secrets=None):
    rendered = build(
        valid(raw),
        registry_auth=REGISTRY_AUTH,
        customer_secrets=customer_secrets,
        host_files_ref=HOST_FILES_REF,
    )
    return rendered.files["user-data"][0]


def user_data_bytes(raw, customer_secrets=None):
    return len(render_user_data(raw, customer_secrets).encode())


def worst_user_data():
    raw = copy.deepcopy(load(SUPPORT_FIXTURE))
    raw["install"]["hosted"] = True
    raw["backup"] = dict(S3)
    with tempfile.TemporaryDirectory() as tmp:
        supplied = os.path.join(tmp, "customer.env")
        with open(supplied, "w", encoding="utf-8") as handle:
            handle.write(CUSTOMER_SECRETS)
        return render_user_data(raw, customer_secrets=supplied)


def entry_sizes(user_data):
    """[(rendered bytes, path, encoding)] of each write_files entry, largest first.

    Parsed from the rendered text: each entry runs from its `  - path:` line
    to the next entry or the next top-level key.
    """
    section = user_data.split("\nwrite_files:\n", 1)[1]
    section = re.split(r"\n(?=[^ \n])", section, maxsplit=1)[0]
    sizes = []
    for block in re.split(r"\n(?=  - path: )", section):
        path = re.match(r'  - path: "([^"]*)"', block).group(1)
        encoding = re.search(r'^    encoding: "([^"]*)"$', block, re.MULTILINE)
        sizes.append((len(block.encode()) + 1, path, encoding.group(1) if encoding else "literal"))
    return sorted(sizes, reverse=True)


def diagnosis(user_data):
    top = "\n".join(
        f"    {size:>7,}  {encoding:<7}  {path}"
        for size, path, encoding in entry_sizes(user_data)[:10]
    )
    return (
        f"Measured under Python {sys.version.split()[0]}, zlib {zlib.ZLIB_RUNTIME_VERSION}. "
        f"Largest write_files entries (rendered bytes, encoding, path):\n{top}"
    )


class HostedUserDataSize(unittest.TestCase):
    def assert_fits(self, plan, user_data, limit=LIMIT):
        size = len(user_data.encode())
        # Positive control: an empty or truncated render must not pass as
        # "small". Fetch mode took the guarded plans to 23-26 KB (docstring),
        # so the floor is 16 KiB; it was 32 KiB with every host script inline.
        self.assertGreater(size, 16 * 1024, f"{plan}: user-data implausibly small")
        self.assertLessEqual(
            size,
            limit,
            f"{plan}: rendered user-data is {size:,} bytes, over {limit:,} "
            f"(LIMIT {LIMIT:,}; DigitalOcean caps user_data at 64 KiB = {DO_CAP:,} bytes). "
            "Move content out of user-data (host_files.BUNDLE) rather than squeeze it.\n"
            + diagnosis(user_data),
        )

    def test_worst_hosted_plan_support_and_s3_backup(self):
        self.assert_fits(WORST, worst_user_data())

    def test_support_golden_as_is(self):
        raw = load(SUPPORT_FIXTURE)
        self.assert_fits("do-droplet-support golden", render_user_data(raw))

    def test_worst_plan_headroom_at_least_4096(self):
        self.assert_fits(
            f"{WORST} (needs {HEADROOM_TARGET:,} B headroom)",
            worst_user_data(),
            limit=LIMIT - HEADROOM_TARGET,
        )

    def test_bundled_file_growth_does_not_move_size(self):
        # A non-installer change (an updater edit, a burrow-cli re-pin that
        # grows versions.env) only changes a fixed-length sha256 pin.
        before = worst_user_data()
        updater = templates.updater_script() + "#" * 1999 + "\n"
        versions = agents.VERSIONS_ENV + "# " + "x" * 1997 + "\n"
        with (
            mock.patch.object(templates, "updater_script", return_value=updater),
            mock.patch.object(agents, "VERSIONS_ENV", versions),
        ):
            after = worst_user_data()

        # Positive control: the patches reached the render (both pins moved).
        # Only pin lines are compared: generated secrets differ per render.
        def pins(text):
            return {line for line in text.split("\n") if line.endswith((".py'", ".env'"))}

        moved = {line.split()[2] for line in pins(before) ^ pins(after)}
        self.assertEqual(moved, {"/opt/burrow/bin/burrow-update", agents.VERSIONS_PATH})
        self.assertEqual(len(after.encode()), len(before.encode()), diagnosis(after))

    def test_diagnosis_names_interpreter_zlib_and_largest_entries(self):
        text = diagnosis(worst_user_data())
        self.assertIn(sys.version.split()[0], text)
        self.assertIn(zlib.ZLIB_RUNTIME_VERSION, text)
        self.assertEqual(len(text.split("\n")) - 1, 10)
        self.assertIn("/opt/burrow/bin/burrow-host-files", text)


if __name__ == "__main__":
    unittest.main()
