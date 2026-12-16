"""Hosted cloud-init user-data stays under DigitalOcean's cap (core task 01a1b362 stage 3).

DigitalOcean refuses a droplet create whose user_data is over 64 KiB (65,536
bytes). The rendered user-data is sent as is, so a host-file addition that
breaks it fails here in CI, not at droplet create. LIMIT stays 65,024 (the
cap minus 512 B): the guard is the cap, and the headroom test below asks for
4,096 B more.

The worst plan is a release shape, not a support plan. The provisioning
service sends no [support] and no [backup] block, so until task 01a2566c its
renders kept every host script inline. ReleaseShapedUserDataSize renders the
six manifest shapes it builds (burrow-cloud lib/burrow_cloud/installs/render.ex)
from the installer laid out as its image holds it (five installer directories
and CORE_REF, no git), at the builder's maximum lengths (an 80-character
org_name). Measured rendered ``user-data`` bytes (gz+b64 entries encoded, as
sent), before (main 8dd0f5df1, every host script inline) and after (task
01a2566c, a hosted render fetches them), on Linux, Python 3.12.14 with zlib
1.3.2 (the stock zlib production and CI use):

    release shape                                  before   headroom    after   headroom
    customer, transcription on, registry auth      61,148      3,876   33,175     31,849
    customer, transcription on, public             60,897      4,127   32,924     32,100
    customer, transcription off, registry auth     60,149      4,875   32,176     32,848
    customer, transcription off, public            59,898      5,126   31,925     33,099
    vendor canary, public                          59,812      5,212   31,839     33,185
    vendor canary, registry auth                   60,063      4,961   32,090     32,934

Before, the worst shape fails the 4,096 B headroom bar (61,148 > 60,928);
under Python 3.13.7 with zlib 1.3.1.zlib-ng it is 61,180, and the after
numbers are the same under both. The margin is a few hundred bytes, so the
test uses the builder's maximum lengths rather than typical ones.

Provisioner pin order: the provisioning service's pin of core 8dd0f5df1 is
safe before this fix (worst shape 61,148 B, 4,388 B under the 64 KiB cap) but
inside the 4,096 B bar: 3,877 B more inline growth takes it past LIMIT and
4,389 B past the cap, which fails droplet create. Picking up this fix needs a
second pin bump in that service.

The support plans, on the 01a252f0 tree at c73f59eb1 (start stamp), on Linux:

    plan                                            stock zlib   zlib-ng   headroom
    do-droplet-support + hosted + s3 backup             25,950    25,950     39,074
    do-droplet-support golden as-is                     23,248    23,248     41,776

    stock zlib: Python 3.12.14, zlib 1.3.2
    zlib-ng:    Python 3.13.7, zlib 1.3.1.zlib-ng

Before fetch mode, at main 97c6834fd, that support plan was 64,943 B (stock)
and 65,003 B (zlib-ng): zlib-ng's deflate is larger on the big scripts.

Fetch mode (burrow_install/host_files.py, task 01a252f0): a support render,
and since task 01a2566c any hosted render, whose images are not preloaded
leaves out the host scripts that are byte-for-byte copies of core repo files (the updater, the migrate, backup and support
scripts, and the agent host's sudoers file and units). User-data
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

import base64
import copy
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zlib
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))

from burrow_install import agents, host_files, templates  # noqa: E402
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
        # A non-installer change (an updater edit, a unit edit) only changes
        # a fixed-length sha256 pin. (A burrow-cli re-pin no longer reaches
        # user-data at all: versions.env comes out of the agent-host image.)
        before = worst_user_data()
        updater = templates.updater_script() + "#" * 1999 + "\n"
        unit = agents.HOST_UNIT + "# " + "x" * 1997 + "\n"
        with (
            mock.patch.object(templates, "updater_script", return_value=updater),
            mock.patch.object(agents, "HOST_UNIT", unit),
        ):
            after = worst_user_data()

        # Positive control: the patches reached the render (both pins moved).
        # Only pin lines are compared: generated secrets differ per render.
        def pins(text):
            return {line for line in text.split("\n") if line.endswith((".py'", ".service'"))}

        moved = {line.split()[2] for line in pins(before) ^ pins(after)}
        self.assertEqual(
            moved,
            {"/opt/burrow/bin/burrow-update", f"/etc/systemd/system/{agents.HOST_UNIT_NAME}"},
        )
        self.assertEqual(len(after.encode()), len(before.encode()), diagnosis(after))

    def test_diagnosis_names_interpreter_zlib_and_largest_entries(self):
        text = diagnosis(worst_user_data())
        self.assertIn(sys.version.split()[0], text)
        self.assertIn(zlib.ZLIB_RUNTIME_VERSION, text)
        self.assertEqual(len(text.split("\n")) - 1, 10)
        self.assertIn("/opt/burrow/bin/burrow-host-files", text)


# Release-shaped renders (task 01a2566c): the manifests the provisioning service
# really sends, rendered from the installer laid out as its image holds it.
INSTALLER = os.path.dirname(HERE)
IMAGE_DIRS = ("burrow_install", "backup", "migrate", "updater", "support")
# A fixed fixture core commit written to the image's CORE_REF. Not a real commit.
IMAGE_CORE_REF = "fedcba9876543210fedcba9876543210fedcba98"

# Realistic maxima, not short fixtures. All fixture values on reserved domains.
ORG_NAME = ("Harbourside Community Bakery, Coffee Roasting and Catering Workers Co-operative")[:80]
ORG_NAME += "." * (80 - len(ORG_NAME))  # the builder caps org_name at 80 characters
SLUG = "harbourside-community-bakery-coffee-c"  # 37 characters
PRIMARY_HOST = "harbourside-community-bakery-and-coffee-co.example"  # 50 characters
ACME_EMAIL = "accounts-payable.infrastructure-notices+burrow-install@harbourside.example"
SSH_KEY = (
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureFixtureFixtureFixtureFixtureFixture0"
    " burrow-install"
)
LINK_TOKEN = "bcl_" + "f1x7ur3" * 6 + "q"  # 47 characters
# A ghcr pull credential: base64 of "<username up to 39>:<ghp_ classic token, 40>".
REGISTRY_AUTH_JSON = json.dumps(
    {
        "auths": {
            "ghcr.io": {
                "auth": base64.b64encode(
                    ("f" * 39 + ":ghp_" + "F1xtureF1xtureF1xtureF1xtureF1xture0").encode()
                ).decode()
            }
        }
    }
)
TRANSCRIBER_IMAGE = "ghcr.io/getburrowing/meeting-transcriber:0.1.1"
CLOUD_URL = "https://cloud.example"

# (name, vendor canary, transcription on, public images)
RELEASE_SHAPES = (
    ("customer, transcription on, registry auth", False, True, False),
    ("customer, transcription on, public", False, True, True),
    ("customer, transcription off, registry auth", False, False, False),
    ("customer, transcription off, public", False, False, True),
    ("vendor canary, public", True, False, True),
    ("vendor canary, registry auth", True, False, False),
)


def release_manifest(canary, transcription, public):
    """The install manifest exactly as the provisioning service writes it.

    Mirrors burrow-cloud lib/burrow_cloud/installs/render.ex, manifest/3 and
    its stt_tables/1 and hosting_table/1 (lines 88-182 at the time of
    writing): hosted = true, no [support], no [backup], [agents] full_machine,
    a vendor canary with modules = ["play"], the candidate channel, [feedback]
    and no [hosting]. livekit_host is set on every shape (the builder sets it
    for a customer domain), the larger of its two cases.
    """
    q = json.dumps
    transcription = transcription and not canary
    modules_line = '\nmodules = ["play"]' if canary else ""
    if canary:
        channel_tables = '\n[day2]\nupgrade_channel = "candidate"\n\n[feedback]\nenabled = true\n'
    else:
        channel_tables = '\n[day2]\nupgrade_channel = "stable"\n'
    public_line = "\npublic = true" if public else ""
    ref_lines = [f"meeting-transcriber = {q(TRANSCRIBER_IMAGE)}"] if transcription else []
    refs = "\n\n[images.refs]\n" + "\n".join(ref_lines) if ref_lines else ""
    livekit_host = f"\nlivekit_host = {q('livekit.' + SLUG + '.zone.example')}"
    if transcription:
        stt_tables = (
            '\n[meetings]\nmedia_reach = "public"\ntranscription = true\n'
            'stt_endpoint = "install-relay"\nstt_model = "whisper-1"'
        )
    else:
        stt_tables = '\n[meetings]\nmedia_reach = "public"\ntranscription = false'
    hosting_table = (
        ""
        if canary
        else f"\n\n[hosting]\ncloud_url = {q(CLOUD_URL)}\n"
        f'link_token_ref = "BURROW_CLOUD_LINK_TOKEN"'
    )
    return (
        f"""# Rendered by BurrowCloud.Installs for install 1234567.
schema_version = 1

[install]
name = {q(SLUG)}
size_tier = "small"
hosted = true
org_name = {q(ORG_NAME)}{modules_line}

[domain]
primary = {q(PRIMARY_HOST)}
tls = "acme"
acme_email = {q(ACME_EMAIL)}{livekit_host}

[host]
ssh_authorized_key = {q(SSH_KEY)}

[services]
files = true
memory = true
embeddings = true
voice = false
meetings = true

[embeddings]
mode = "local"
model_source = "download"
{stt_tables}{hosting_table}

[auth]
mode = "bundled-pocket-id"

[images]
registry = "ghcr.io/getburrowing"
source = "registry"{public_line}{refs}

[agents]
profile = "full_machine"

[push]
vapid = "generate-on-host"
"""
        + channel_tables
    )


def write_file(path, text):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    return path


def image_layout(dest):
    """Copy the installer as the provisioning image holds it: the five
    installer directories plus CORE_REF, with no .git and no tests."""
    for name in IMAGE_DIRS:
        shutil.copytree(os.path.join(INSTALLER, name), os.path.join(dest, name))
    write_file(os.path.join(dest, "CORE_REF"), IMAGE_CORE_REF + "\n")


def render_release_shape(image, work, canary, transcription, public):
    """Render one shape the way the service does: `python3 -m burrow_install
    render` with PYTHONPATH at the image dir and NO --host-files-ref, so the
    ref comes from CORE_REF. Returns (returncode, output, user-data or None)."""
    os.makedirs(work)
    manifest = write_file(
        os.path.join(work, "install.toml"), release_manifest(canary, transcription, public)
    )
    out = os.path.join(work, "out")
    args = [sys.executable, "-s", "-m", "burrow_install", "render", manifest, "--out", out]
    if not canary:
        secrets = os.path.join(work, "customer-secrets.env")
        write_file(secrets, f"BURROW_CLOUD_LINK_TOKEN={LINK_TOKEN}\n")
        args += ["--customer-secrets", secrets]
    if not public:
        args += ["--registry-auth", write_file(os.path.join(work, "auth.json"), REGISTRY_AUTH_JSON)]
    # Only PATH and PYTHONPATH: no inherited PYTHON* setting and the test's
    # own sys.path do not reach the render. cwd is the work dir, not the image.
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "PYTHONPATH": image}
    result = subprocess.run(args, cwd=work, env=env, capture_output=True, text=True, check=False)
    user_data = None
    if result.returncode == 0:
        with open(os.path.join(out, "user-data"), encoding="utf-8") as handle:
            user_data = handle.read()
    return result.returncode, result.stdout + result.stderr, user_data


class ReleaseShapedUserDataSize(unittest.TestCase):
    """Every manifest shape the provisioning service builds fits with 4 KiB to
    spare, rendered from the image-shaped installer (task 01a2566c).

    The support-plan tests above never measured these: the service sends no
    [support] block, and until task 01a2566c such a render kept every host
    script inline (about 61 KB, docstring table)."""

    # The same bound, floor and diagnosis() message as the support plans.
    assert_fits = HostedUserDataSize.assert_fits

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="release-shaped-")
        image = os.path.join(cls.tmp, "installer")
        os.makedirs(image)
        image_layout(image)
        cls.rendered = {}
        for index, (name, canary, transcription, public) in enumerate(RELEASE_SHAPES):
            work = os.path.join(cls.tmp, f"shape-{index}")
            cls.rendered[name] = render_release_shape(image, work, canary, transcription, public)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def user_data(self, name):
        returncode, output, user_data = self.rendered[name]
        # The CLI prints error codes and file names, never a value.
        self.assertEqual(returncode, 0, f"{name}: render failed:\n{output[-2000:]}")
        return user_data

    def test_image_layout_has_no_git_and_a_core_ref(self):
        image = os.path.join(self.tmp, "installer")
        self.assertEqual(sorted(os.listdir(image)), sorted((*IMAGE_DIRS, "CORE_REF")))

    def test_release_shapes_have_4096_headroom(self):
        for name, *_ in RELEASE_SHAPES:
            with self.subTest(shape=name):
                self.assert_fits(
                    f"release shape {name} (needs {HEADROOM_TARGET:,} B headroom)",
                    self.user_data(name),
                    limit=LIMIT - HEADROOM_TARGET,
                )

    def test_release_shapes_fetch_their_host_scripts(self):
        # Positive control: fetch mode fired, from the CORE_REF commit.
        for name, *_ in RELEASE_SHAPES:
            with self.subTest(shape=name):
                user_data = self.user_data(name)
                paths = {path for _size, path, _encoding in entry_sizes(user_data)}
                self.assertIn("/opt/burrow/bin/burrow-host-files", paths)
                self.assertNotIn("/opt/burrow/bin/burrow-update", paths)
                self.assertNotIn("/opt/burrow/bin/burrow-migrate", paths)
                pins = re.findall(r"'[0-9a-f]{64} [0-7]{4} (\S+) (https://\S+)'", user_data)
                self.assertGreaterEqual(len(pins), 6, f"{name}: too few pins")
                for dest, url in pins:
                    self.assertIn(f"/{IMAGE_CORE_REF}/", url, dest)
                self.assertIn("/opt/burrow/bin/burrow-update", {dest for dest, _url in pins})

    def test_release_shape_values_are_the_builder_maxima(self):
        # The bar only bites at the builder's real maxima (docstring).
        self.assertEqual(len(ORG_NAME), 80)
        self.assertEqual(len(SLUG), 37)
        self.assertEqual(len(LINK_TOKEN), 47)
        self.assertTrue(ACME_EMAIL.endswith(".example") and len(ACME_EMAIL) >= 70)
        self.assertTrue(PRIMARY_HOST.endswith(".example") and len(PRIMARY_HOST) >= 50)


if __name__ == "__main__":
    unittest.main()


# Renders that keep their host scripts inline (task 01a25c59 stage 3): a
# self-hosted render and any render whose images are preloaded. Fetch mode
# never applies to them, so they carry bin/burrow-update themselves; since
# this task it is the updater STUB (updater/burrow_update_stub.py), which
# fetches the full updater at its first run, sha256-pinned. Measured worst
# shapes, rendered with a core commit (--host-files-ref) so the stub applies:
#
#     shape                                              main      full updater   stub
#     1a self-hosted, meetings, medium, s3 backup        60,993    64,333 (*)     see the stage notes
#     2a hosted, preloaded, meetings, medium, s3         61,448    64,788 (*)
#     3a support, hosted, preloaded, s3                  68,519    71,859 (*)
#     3b support, self-hosted, preloaded, s3             68,491    71,831 (*)
#
# (*) at the stage-2 head, before the stub. 3a/3b were over DigitalOcean's
# cap on main already.
DROPLET_MEETINGS = os.path.join(RENDER_FIXTURES, "do-droplet-meetings.toml")
DROPLET_MEETINGS_CUSTOMER = os.path.join(RENDER_FIXTURES, "do-droplet-meetings-customer.env")
MEETINGS_BACKUP = {
    "target": "s3-compatible",
    "bucket": "example-bucket-for-the-largest-hosted-meetings-plan",
    "endpoint": "https://s3.example-region.example.test",
    "region": "r1",
    "access_key_ref": "BACKUP_ACCESS_KEY",
    "secret_key_ref": "BACKUP_SECRET_KEY",
}


def meetings_raw(hosted, preloaded):
    """The largest meetings plan: medium tier and an s3-compatible backup."""
    raw = copy.deepcopy(load(DROPLET_MEETINGS))
    raw["install"]["hosted"] = hosted
    raw["install"]["size_tier"] = "medium"
    raw["backup"] = dict(MEETINGS_BACKUP)
    if preloaded:
        raw["images"]["source"] = "preloaded"
    return raw


def support_raw(hosted):
    raw = copy.deepcopy(load(SUPPORT_FIXTURE))
    raw["install"]["hosted"] = hosted
    raw["backup"] = dict(S3)
    raw["images"]["source"] = "preloaded"
    return raw


def render_inline(raw, customer_env, **kwargs):
    kwargs.setdefault("host_files_ref", HOST_FILES_REF)
    with tempfile.TemporaryDirectory() as tmp:
        supplied = os.path.join(tmp, "customer.env")
        with open(supplied, "w", encoding="utf-8") as handle:
            handle.write(customer_env)
        rendered = build(
            valid(raw), registry_auth=REGISTRY_AUTH, customer_secrets=supplied, **kwargs
        )
    return rendered.files["user-data"][0]


def meetings_customer_env():
    with open(DROPLET_MEETINGS_CUSTOMER, encoding="utf-8") as handle:
        supplied = handle.read().rstrip("\n") + "\n"
    return supplied + "BACKUP_ACCESS_KEY=" + "a" * 40 + "\nBACKUP_SECRET_KEY=" + "b" * 60 + "\n"


INLINE_SHAPES = {
    "1a self-hosted, meetings, medium, s3 backup": (
        lambda: meetings_raw(hosted=False, preloaded=False),
        meetings_customer_env,
    ),
    "2a hosted, preloaded, meetings, medium, s3 backup": (
        lambda: meetings_raw(hosted=True, preloaded=True),
        meetings_customer_env,
    ),
    "3a support, hosted, preloaded, s3 backup": (
        lambda: support_raw(hosted=True),
        lambda: CUSTOMER_SECRETS,
    ),
    "3b support, self-hosted, preloaded, s3 backup": (
        lambda: support_raw(hosted=False),
        lambda: CUSTOMER_SECRETS,
    ),
}


def updater_entry(user_data):
    """The decoded bin/burrow-update entry of rendered user-data."""
    from test_host_files import write_files

    return write_files(user_data)[f"{templates.INSTALL_ROOT}/{templates.UPDATER_BIN}"]


class InlineRenderUserDataSize(unittest.TestCase):
    assert_fits = HostedUserDataSize.assert_fits

    @classmethod
    def setUpClass(cls):
        cls.rendered = {
            name: render_inline(raw(), env()) for name, (raw, env) in INLINE_SHAPES.items()
        }

    def test_inline_shapes_fit_under_the_limit(self):
        for name, user_data in self.rendered.items():
            with self.subTest(shape=name):
                self.assert_fits(f"inline shape {name}", user_data)

    def test_inline_render_embeds_the_stub_not_the_full_updater(self):
        full = templates.updater_script()
        sha = hashlib.sha256(full.encode("utf-8")).hexdigest()
        stub = templates.updater_stub_script(HOST_FILES_REF, host_files.default_url_base())
        for name, user_data in self.rendered.items():
            with self.subTest(shape=name):
                self.assertNotIn(f"{templates.INSTALL_ROOT}/{host_files.FETCH_BIN}", user_data)
                text, perms = updater_entry(user_data)
                self.assertEqual(perms, "0755")
                self.assertEqual(text, stub)
                self.assertNotEqual(text, full)
                self.assertIn(f'SHA256 = "{sha}"', text)
                self.assertIn(f"/{HOST_FILES_REF}/deployment/installer/updater/", text)
                self.assertIn('\n  - "curl"\n', user_data)

    def test_without_a_published_commit_the_full_updater_stays_inline(self):
        # No --host-files-ref and no CORE_REF (a local checkout's HEAD may not
        # be published): the stub could never fetch, so the updater is embedded.
        raw, env = INLINE_SHAPES["1a self-hosted, meetings, medium, s3 backup"]
        with tempfile.TemporaryDirectory() as tmp:
            absent = os.path.join(tmp, "absent")
            with mock.patch.object(host_files, "CORE_REF_FILE", absent):
                user_data = render_inline(raw(), env(), host_files_ref=None)
        self.assertEqual(updater_entry(user_data)[0], templates.updater_script())
