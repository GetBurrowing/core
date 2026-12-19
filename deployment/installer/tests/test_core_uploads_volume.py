"""Chat uploads live on the core-data volume (core task 01a15070 stage 1).

Every render mounts ONE named volume on core-platform, core-data at
/data/platform. A VOLUME instruction in core's image at or below that target
gives each new container a fresh anonymous volume there, which hides what the
previous container wrote and which no backup snapshots (#195). So:

(a) for the render of EVERY golden profile, the image's final stage declares no
    VOLUME at or below any of core-platform's named-volume targets; and
(b) the uploads root runtime.exs defaults to sits below a core-platform
    named-volume target, that volume is one BACKUP_VOLUMES snapshots, and the
    hosted-default backup render lists it.

Run: PYTHONPATH=deployment/installer python3 -m unittest discover -s deployment/installer/tests
"""

import copy
import glob
import json
import os
import posixpath
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALLER = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(INSTALLER))
DOCKERFILE = os.path.join(REPO, "apps", "platform", "Dockerfile")
# Every image core-platform can run: core's, and each with-modules flavour
# (apps/*/Dockerfile, e.g. core:play), whose runtime stage mirrors core's.
IMAGE_DOCKERFILES = sorted(glob.glob(os.path.join(REPO, "apps", "*", "Dockerfile")))
RUNTIME_EXS = os.path.join(REPO, "apps", "platform", "config", "runtime.exs")
EXAMPLE = os.path.join(REPO, "deployment", "examples", "single-host.install.toml")

sys.path.insert(0, HERE)
sys.path.insert(0, INSTALLER)

import test_mac_render
import test_render

from burrow_install import templates
from burrow_install.manifest import load
from burrow_install.render import build
from burrow_install.validate import validate

CORE = "core-platform"


def golden_renders():
    """(case, rendered) for every golden profile, built as the golden tests build it."""
    for case, path in sorted(test_render.GOLDEN_CASES.items()):
        yield (
            case,
            build(
                test_render.manifest_from(path),
                registry_auth=test_render.GOLDEN_REGISTRY_AUTH.get(case),
                customer_secrets=test_render.GOLDEN_CUSTOMER_SECRETS.get(case),
                host_files_ref=test_render.GOLDEN_HOST_FILES_REF,
            ),
        )
    for case, path in sorted(test_mac_render.GOLDEN_CASES.items()):
        yield case, test_mac_render.mac_build(test_mac_render.manifest_from(path))


def golden_case_names():
    return set(test_render.GOLDEN_CASES) | set(test_mac_render.GOLDEN_CASES)


def _unquote(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "\"'":
        return json.loads(text) if text[0] == '"' else text[1:-1]
    return text


def compose_named_volume_targets(compose, service):
    """Container paths a rendered compose.yaml mounts NAMED volumes at, for `service`.

    The renderer's compose layout is fixed (two-space indents, one quoted
    "src:dst[:mode]" per list item), so a line reader is enough and keeps the
    test stdlib-only. A source is a named volume when it is a key of the
    top-level `volumes:` map; bind mounts (./x, /x) are not.
    """
    lines = compose.splitlines()
    top_volumes = set()
    in_top = False
    for line in lines:
        if line == "volumes:":
            in_top = True
            continue
        if in_top:
            m = re.match(r"^  ([A-Za-z0-9_.-]+):", line)
            if m:
                top_volumes.add(m.group(1))
            elif line and not line.startswith(" "):
                in_top = False

    mounts = []
    in_service = in_volumes = False
    for line in lines:
        if re.match(r"^  [A-Za-z0-9_.-]+:\s*$", line):
            in_service = line.strip() == f"{service}:"
            in_volumes = False
            continue
        if not in_service:
            continue
        if re.match(r"^    [A-Za-z_]+:", line):
            in_volumes = line.strip() == "volumes:"
            continue
        if in_volumes:
            m = re.match(r"^      - (.+)$", line)
            if m:
                mounts.append(_unquote(m.group(1)))
    targets = set()
    for mount in mounts:
        source, target = mount.split(":")[:2]
        if source in top_volumes:
            targets.add(posixpath.normpath(target))
    return targets


def final_stage_volumes(dockerfile_text, stage="app"):
    """Paths every VOLUME instruction in the `AS <stage>` build stage declares."""
    text = re.sub(r"\\\n", " ", dockerfile_text)
    stages, current = {}, None
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        m = re.match(r"(?i)^FROM\s+\S+(?:\s+AS\s+(\S+))?", stripped)
        if m:
            current = (m.group(1) or "").lower()
            stages[current] = []
            continue
        if current is not None:
            stages[current].append(stripped)
    if stage not in stages:
        raise AssertionError(f"no `AS {stage}` stage in the Dockerfile")
    paths = []
    for instr in stages[stage]:
        m = re.match(r"(?i)^VOLUME\s+(.+)$", instr)
        if not m:
            continue
        arg = m.group(1).strip()
        if arg.startswith("["):
            paths.extend(json.loads(arg))
        else:
            paths.extend(arg.split())
    return [posixpath.normpath(p) for p in paths]


def at_or_below(path, target):
    path, target = posixpath.normpath(path), posixpath.normpath(target)
    return path == target or path.startswith(target.rstrip("/") + "/")


def runtime_uploads_default():
    with open(RUNTIME_EXS, encoding="utf-8") as handle:
        text = handle.read()
    found = re.findall(
        r'chat_attachments_root:\s*System\.get_env\(\s*"CHAT_ATTACHMENTS_ROOT"\s*,\s*"([^"]+)"\s*\)',
        text,
    )
    if len(found) != 1:
        raise AssertionError(
            f"expected one CHAT_ATTACHMENTS_ROOT default in runtime.exs, found {found}"
        )
    return found[0]


def core_named_volumes(rendered):
    """{volume name: target} core-platform mounts, read back from compose.yaml."""
    compose = rendered.files["compose.yaml"][0]
    by_target = compose_named_volume_targets(compose, CORE)
    named = {}
    for name, target in re.findall(r'^      - "([A-Za-z0-9_.-]+):([^:"]+)', compose, re.MULTILINE):
        if posixpath.normpath(target) in by_target:
            named[name] = posixpath.normpath(target)
    return named


class ParserControls(unittest.TestCase):
    """The readers find what they look for, so an absence below means something."""

    def test_volume_reader_sees_both_forms_in_the_named_stage_only(self):
        text = (
            "FROM a AS build\nVOLUME /in/build\n"
            'FROM b AS app\nRUN true\nVOLUME ["/data/platform/x"]\nVOLUME /y /z\n'
        )
        self.assertEqual(final_stage_volumes(text), ["/data/platform/x", "/y", "/z"])

    def test_compose_reader_skips_bind_mounts(self):
        compose = (
            "services:\n  core-platform:\n    image: x\n    volumes:\n"
            '      - "core-data:/data/platform"\n      - "./tls/ca.pem:/etc/ca.pem:ro"\n'
            '  other:\n    volumes:\n      - "other-data:/o"\n'
            "volumes:\n  core-data: {}\n  other-data: {}\n"
        )
        self.assertEqual(compose_named_volume_targets(compose, CORE), {"/data/platform"})

    def test_at_or_below(self):
        self.assertTrue(at_or_below("/data/platform", "/data/platform"))
        self.assertTrue(at_or_below("/data/platform/chat_uploads", "/data/platform/"))
        self.assertFalse(at_or_below("/data/platformx", "/data/platform"))
        self.assertFalse(at_or_below("/data", "/data/platform"))


class ImageDeclaresNoVolumeUnderCoreMounts(unittest.TestCase):
    def test_every_golden_profile(self):
        self.assertIn(DOCKERFILE, IMAGE_DOCKERFILES)
        declared = []
        for path in IMAGE_DOCKERFILES:
            with open(path, encoding="utf-8") as handle:
                rel = os.path.relpath(path, REPO)
                declared += [(rel, v) for v in final_stage_volumes(handle.read())]
        seen = set()
        for case, rendered in golden_renders():
            seen.add(case)
            with self.subTest(case=case):
                targets = compose_named_volume_targets(rendered.files["compose.yaml"][0], CORE)
                # Positive control: the render does mount a named volume on core.
                self.assertTrue(targets, f"{case}: core-platform mounts no named volume")
                shadowing = [d for d in declared for t in targets if at_or_below(d[1], t)]
                self.assertEqual(
                    shadowing,
                    [],
                    f"{case}: image VOLUME(s) {shadowing} sit at or below core-platform's "
                    f"named-volume target(s) {sorted(targets)}; every new container would get "
                    "a fresh anonymous volume there (#195)",
                )
        self.assertEqual(seen, golden_case_names())
        self.assertGreaterEqual(len(seen), 12)


class UploadsRootIsBackedUp(unittest.TestCase):
    def test_runtime_default_sits_on_a_backed_up_core_volume(self):
        root = runtime_uploads_default()
        for case, rendered in golden_renders():
            with self.subTest(case=case):
                named = core_named_volumes(rendered)
                holding = sorted(n for n, t in named.items() if at_or_below(root, t))
                self.assertTrue(
                    holding,
                    f"{case}: uploads root {root} is under none of core-platform's "
                    f"named volumes {named}",
                )
                self.assertTrue(
                    [n for n in holding if n in templates.BACKUP_VOLUMES],
                    f"{case}: {holding} holds {root} but is not in BACKUP_VOLUMES "
                    f"{templates.BACKUP_VOLUMES}",
                )

    def test_hosted_default_backup_conf_lists_that_volume(self):
        raw = copy.deepcopy(load(EXAMPLE))
        raw["install"]["hosted"] = True
        raw.pop("backup", None)
        errors, manifest = validate(raw)
        self.assertFalse(errors, [e.line() for e in errors])
        rendered = build(manifest)
        conf = rendered.files["backup.conf"][0]
        m = re.search(r'^VOLUMES="([^"]*)"$', conf, re.MULTILINE)
        self.assertIsNotNone(m, "backup.conf has no VOLUMES line")
        listed = m.group(1).split()

        root = runtime_uploads_default()
        holding = [n for n, t in core_named_volumes(rendered).items() if at_or_below(root, t)]
        self.assertTrue(holding)
        name = manifest["install"]["name"]
        self.assertTrue(
            [n for n in holding if f"{name}_{n}" in listed],
            f"backup.conf VOLUMES {listed} snapshots none of {holding}, which hold {root}",
        )


if __name__ == "__main__":
    unittest.main()
