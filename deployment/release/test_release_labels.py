"""release_labels.py, the two Dockerfile labels and the ci.yml build-args (task 01a25c59)."""

import hashlib
import importlib.util
import os
import re
import subprocess
import sys
import unittest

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
)
LABEL_STEP_RUN = 'run: python3 deployment/release/release_labels.py >> "$GITHUB_OUTPUT"'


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
        with open(UPDATER, "rb") as handle:
            want = hashlib.sha256(handle.read()).hexdigest()
        self.assertEqual(release_labels.lines()[1], f"updater_sha256={want}")
        # The label the updater reads is the one CI sets from this line.
        self.assertEqual(updater().UPDATER_SHA_LABEL, "burrow.updater.sha256")

    def test_an_empty_list_is_v1_alone(self):
        self.assertEqual(release_labels.irreversible_value("# only a comment\n\n"), "v1:")
        self.assertEqual(updater().parse_irreversible_label("v1:"), set())

    def test_the_script_prints_one_github_output_line(self):
        out = subprocess.run(
            [sys.executable, "-I", os.path.join(HERE, "release_labels.py")],
            capture_output=True, text=True, check=True,
        ).stdout  # fmt: skip
        self.assertRegex(out, r"^irreversible=v1:[0-9A-Za-z_,]*\nupdater_sha256=[0-9a-f]{64}\n$")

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
