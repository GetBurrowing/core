"""release_labels.py, the Dockerfile labels and the ci.yml build-args (tasks 01a25c59, 01a27828).

The agent-host tree comes from git. The tests that check the OTHER lines, and
the script's output shape, put a fake `git` first on PATH, so they run in an
image without git (CI's installer job); the one test that checks the real
tree id needs a real git checkout and says so when it is skipped.
"""

import datetime
import hashlib
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import release_labels

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(os.path.dirname(HERE))
UPDATER = os.path.join(REPO_ROOT, "deployment", "installer", "updater", "burrow_update.py")
CI = os.path.join(REPO_ROOT, ".github", "workflows", "ci.yml")
DOCKERFILES = ("apps/platform/Dockerfile", "apps/burrow_release/Dockerfile")
RUNTIME_MARKER = "# ── Stage 2: Runtime ──────────────────────────────────────────"
BUILD_ARGS = (
    "BURROW_IRREVERSIBLE_MIGRATIONS=${{ steps.release-labels.outputs.irreversible }}",
    "BURROW_UPDATER_SHA256=${{ steps.release-labels.outputs.updater_sha256 }}",
    "AGENT_HOST_TREE=${{ steps.release-labels.outputs.agent_host_tree }}",
    "RUNTIME_PACKAGES=${{ steps.release-labels.outputs.runtime_packages }}",
)
LABEL_STEP_RUN = 'run: python3 deployment/release/release_labels.py >> "$GITHUB_OUTPUT"'
AGENT_HOST_DOCKERFILE = os.path.join(REPO_ROOT, "services", "agent-host", "Dockerfile")
FAKE_TREE = "0123456789abcdef0123456789abcdef01234567"


def fake_git(test, stdout, code=0):
    """A `git` that prints `stdout` and exits `code`, first on PATH for the test."""
    bindir = tempfile.mkdtemp(prefix="fake-git-")
    test.addCleanup(shutil.rmtree, bindir, True)
    path = os.path.join(bindir, "git")
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(f"#!/bin/sh\nprintf '%s\\n' '{stdout}'\nexit {code}\n")
    os.chmod(path, 0o755)
    env = mock.patch.dict(os.environ, {"PATH": bindir + os.pathsep + os.environ.get("PATH", "")})
    env.start()
    test.addCleanup(env.stop)
    return dict(os.environ)


def in_git_checkout():
    if shutil.which("git") is None:
        return False
    probe = subprocess.run(
        ["git", "-C", REPO_ROOT, "-c", f"safe.directory={REPO_ROOT}", "rev-parse", "--git-dir"],
        capture_output=True,
    )  # fmt: skip
    return probe.returncode == 0


def updater():
    spec = importlib.util.spec_from_file_location("burrow_update", UPDATER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


class ReleaseLabelsTest(unittest.TestCase):
    def test_value_equals_the_parsed_file(self):
        fake_git(self, FAKE_TREE)
        text = read(release_labels.IRREVERSIBLE_PATH)
        line = release_labels.lines()[0]
        key, _, value = line.partition("=")
        self.assertEqual(key, "irreversible")
        # What the updater reads from the label is what it reads from the file.
        upd = updater()
        self.assertEqual(upd.parse_irreversible_label(value), upd.parse_irreversible_text(text))
        self.assertTrue(upd.parse_irreversible_label(value))  # positive control: not empty
        self.assertEqual(value, "v1:" + ",".join(sorted(upd.parse_irreversible_text(text))))

    def test_updater_sha256_is_the_updater_files_sha256(self):
        fake_git(self, FAKE_TREE)
        with open(UPDATER, "rb") as handle:
            want = hashlib.sha256(handle.read()).hexdigest()
        self.assertEqual(release_labels.lines()[1], f"updater_sha256={want}")
        # The label the updater reads is the one CI sets from this line.
        self.assertEqual(updater().UPDATER_SHA_LABEL, "burrow.updater.sha256")

    def test_an_empty_list_is_v1_alone(self):
        self.assertEqual(release_labels.irreversible_value("# only a comment\n\n"), "v1:")
        self.assertEqual(updater().parse_irreversible_label("v1:"), set())

    def test_the_script_prints_one_github_output_line(self):
        env = fake_git(self, FAKE_TREE)
        out = subprocess.run(
            [sys.executable, "-I", os.path.join(HERE, "release_labels.py")],
            capture_output=True, text=True, check=True, env=env,
        ).stdout  # fmt: skip
        self.assertRegex(
            out,
            r"^irreversible=v1:[0-9A-Za-z_,]*\nupdater_sha256=[0-9a-f]{64}\n"
            rf"agent_host_tree={FAKE_TREE}\nruntime_packages=[0-9]{{4}}-W[0-9]{{2}}-[0-9]+\n$",
        )

    def test_agent_host_tree_line_is_what_git_says(self):
        fake_git(self, FAKE_TREE)
        self.assertEqual(release_labels.lines()[2], f"agent_host_tree={FAKE_TREE}")
        # A different answer from git is a different line: the value is read, not fixed.
        other = "fedcba9876543210fedcba9876543210fedcba98"
        fake_git(self, other)
        self.assertEqual(release_labels.lines()[2], f"agent_host_tree={other}")

    def test_no_tree_fails_the_script_and_prints_nothing(self):
        # git failing (no repo, no such path) and git answering garbage both
        # fail: a release is never labelled with a tree it was not cut from.
        for stdout, code in (("fatal: not a git repository", 128), ("unknown", 0), (FAKE_TREE[:39], 0)):
            with self.subTest(stdout=stdout, code=code):
                env = fake_git(self, stdout, code)
                run = subprocess.run(
                    [sys.executable, "-I", os.path.join(HERE, "release_labels.py")],
                    capture_output=True, text=True, env=env,
                )  # fmt: skip
                self.assertNotEqual(run.returncode, 0)
                self.assertEqual(run.stdout, "")

    @unittest.skipUnless(in_git_checkout(), "needs git and a git checkout of core")
    def test_agent_host_tree_is_the_tree_object_of_services_agent_host(self):
        # Independent of rev-parse: ls-tree lists the tree entry for the directory.
        listed = subprocess.run(
            ["git", "-C", REPO_ROOT, "-c", f"safe.directory={REPO_ROOT}", "ls-tree", "HEAD", "services/"],
            capture_output=True, text=True, check=True,
        ).stdout  # fmt: skip
        match = re.search(r"^040000 tree ([0-9a-f]{40})\tservices/agent-host$", listed, re.M)
        self.assertIsNotNone(match, listed)
        self.assertEqual(release_labels.agent_host_tree(), match.group(1))

    def test_the_agent_host_image_writes_its_tree_to_build_tree(self):
        text = read(AGENT_HOST_DOCKERFILE)
        self.assertRegex(text, r"(?m)^ARG AGENT_HOST_TREE$")
        arg = text.index("ARG AGENT_HOST_TREE")
        write = text.index("> /opt/burrow/agent-host/BUILD_TREE")
        self.assertLess(arg, write)
        self.assertIn('tree="${AGENT_HOST_TREE:-unknown}"', text)

    def test_both_dockerfiles_declare_the_arg_and_label_in_the_runtime_stage(self):
        for rel in DOCKERFILES:
            with self.subTest(dockerfile=rel):
                text = read(os.path.join(REPO_ROOT, rel))
                self.assertIn(RUNTIME_MARKER, text)
                runtime = text.split(RUNTIME_MARKER, 1)[1]
                self.assertRegex(runtime, r"(?m)^ARG BURROW_IRREVERSIBLE_MIGRATIONS$")
                self.assertRegex(runtime, r"(?m)^ARG BURROW_UPDATER_SHA256$")
                self.assertRegex(
                    runtime,
                    r'(?m)^LABEL burrow\.updater\.sha256="\$\{BURROW_UPDATER_SHA256\}"$',
                )
                self.assertRegex(
                    runtime,
                    r"(?m)^LABEL burrow\.release\.irreversible-migrations="
                    r'"\$\{BURROW_IRREVERSIBLE_MIGRATIONS\}"$',
                )
                self.assertRegex(runtime, r"(?m)^ARG AGENT_HOST_TREE$")
                self.assertRegex(
                    runtime,
                    r'(?m)^LABEL burrow\.agent-host\.tree="\$\{AGENT_HOST_TREE:-unknown\}"$',
                )
                build = text.split(RUNTIME_MARKER, 1)[0]
                self.assertRegex(build, r"(?m)^ARG AGENT_HOST_TREE$")
                self.assertRegex(
                    build,
                    r"""(?m)^RUN printf '%s' "\$\{AGENT_HOST_TREE:-unknown\}" > priv/agent_host_tree$""",
                )
                self.assertLess(build.index("priv/agent_host_tree"), build.index("RUN mix release"))

    def test_the_packages_value_is_the_utc_week_and_the_counter(self):
        def at(*args, tz=datetime.timezone.utc):
            return release_labels.runtime_packages(datetime.datetime(*args, tzinfo=tz))

        counter = at(2026, 12, 25).rsplit("-", 1)[1]
        self.assertEqual(at(2026, 12, 21), f"2026-W52-{counter}")  # Monday, 00:00
        self.assertEqual(at(2026, 12, 27, 23, 59), f"2026-W52-{counter}")
        self.assertEqual(at(2026, 12, 28), f"2026-W53-{counter}")
        # The ISO year, or the last days of a year would name a week twice.
        self.assertEqual(at(2027, 1, 3), f"2026-W53-{counter}")
        self.assertEqual(at(2027, 1, 4), f"2027-W01-{counter}")

    def test_the_counter_changes_the_value_and_garbage_fails(self):
        path = os.path.join(tempfile.mkdtemp(prefix="packages-"), "n.txt")
        self.addCleanup(shutil.rmtree, os.path.dirname(path), True)
        now = datetime.datetime(2026, 12, 25, tzinfo=datetime.timezone.utc)
        for text, want in (("# why\n1\n", "2026-W52-1"), ("2\n", "2026-W52-2"), ("\n", None), ("x\n", None)):
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(text)
            with self.subTest(text=text):
                if want:
                    self.assertEqual(release_labels.runtime_packages(now, path), want)
                else:
                    self.assertRaises(ValueError, release_labels.runtime_packages, now, path)

    def test_nothing_that_changes_with_a_commit_stands_above_a_layer(self):
        # Task 01a2adf9: an ARG is part of every step below it, used or not.
        per_commit = {
            "GIT_SHA", "BURROW_IRREVERSIBLE_MIGRATIONS", "BURROW_UPDATER_SHA256", "AGENT_HOST_TREE",
        }  # fmt: skip
        for rel in DOCKERFILES:
            with self.subTest(dockerfile=rel):
                text = read(os.path.join(REPO_ROOT, rel))
                text = re.sub(r"(?m)^\s*#.*\n", "", text.split(RUNTIME_MARKER, 1)[1])
                steps = re.findall(r"(?m)^([A-Z]+) (.*)$", text.replace("\\\n", " "))
                args = {v.split("=")[0]: i for i, (k, v) in enumerate(steps) if k == "ARG"}
                self.assertEqual(set(args), per_commit | {"RUNTIME_PACKAGES"})
                last = max(i for i, (k, _) in enumerate(steps) if k in ("RUN", "COPY", "ADD", "WORKDIR"))
                for name in per_commit:
                    self.assertGreater(args[name], last, name)
                # The week in front of both package steps, and right there: the
                # ffmpeg layer above doesn't change with it.
                installs = [i for i, (k, v) in enumerate(steps) if "apt-get install" in v]
                self.assertEqual(len(installs), 2)
                self.assertEqual(args["RUNTIME_PACKAGES"] + 1, installs[0])

    def test_ci_takes_the_packages_from_the_last_release(self):
        for rel, tag in zip(DOCKERFILES, ("core-edge", "play-edge"), strict=True):
            with self.subTest(dockerfile=rel):
                ((_, step),) = self.build_steps(rel)
                self.assertRegex(
                    step,
                    r"cache-from: \|\n\s+type=gha,scope=\S.*\n"
                    rf"\s+type=registry,ref=ghcr\.io/getburrowing/core:{tag}\n",
                )
                self.assertRegex(step, r"cache-to: \|\n\s+type=gha,mode=max,scope=\S.*\n\s+type=inline\n")

    def build_steps(self, dockerfile):
        """(job text, step text) for every ci.yml step that builds ``dockerfile``."""
        text = read(CI)
        lines = text.split("\n")
        out = []
        for i, line in enumerate(lines):
            if line.strip() != f"file: {dockerfile}":
                continue
            start = max(j for j in range(i + 1) if re.match(r"^      - ", lines[j]))
            end = next(
                (j for j in range(i + 1, len(lines)) if re.match(r"^      - |^  \S", lines[j])),
                len(lines),
            )
            job = max(j for j in range(i + 1) if re.match(r"^  [A-Za-z0-9_-]+:$", lines[j]))
            out.append(("\n".join(lines[job:start]), "\n".join(lines[start:end])))
        return out

    def test_ci_passes_the_build_arg_in_both_build_steps(self):
        for rel in DOCKERFILES:
            with self.subTest(dockerfile=rel):
                steps = self.build_steps(rel)
                self.assertEqual(len(steps), 1, f"{rel}: expected one build step")
                for before, step in steps:
                    self.assertIn("docker/build-push-action", step)
                    for arg in BUILD_ARGS:
                        self.assertIn(arg, step)
                    # The output it reads is set earlier in the same job.
                    self.assertIn("id: release-labels", before)
                    self.assertIn(LABEL_STEP_RUN, before)


if __name__ == "__main__":
    unittest.main()
