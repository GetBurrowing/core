#!/usr/bin/env python3
"""Image label values for a release build (stdlib only).

Prints four lines for $GITHUB_OUTPUT.

``irreversible=v1:<comma-joined versions>``: the
irreversible-migrations list (irreversible-migrations.txt beside this file),
parsed exactly as the host updater parses the file it reads from an image
(blank lines and lines starting with ``#`` skipped, each line stripped),
sorted. ``v1:`` alone is a real empty list. CI passes the value to both image
Dockerfiles as the BURROW_IRREVERSIBLE_MIGRATIONS build-arg, which sets the
``burrow.release.irreversible-migrations`` label the updater reads from the
image config without pulling the image.

``updater_sha256=<hex>``: the sha256 of deployment/installer/updater/burrow_update.py
at this commit. CI passes it as BURROW_UPDATER_SHA256, which sets the
``burrow.updater.sha256`` label; the host updater replaces itself only with
the file of that sha256, fetched from the image's revision.

``agent_host_tree=<40 hex>``: the git TREE id of services/agent-host at this
commit (``git rev-parse HEAD:services/agent-host``; works at checkout depth 1).
CI passes it as AGENT_HOST_TREE, which sets the ``burrow.agent-host.tree``
label and core's priv/agent_host_tree. The agent-host image built from the
same content is tagged ``tree-<id>`` and carries the id in its BUILD_TREE
file, so the id names that image whatever core commit is being built. No git,
or no such tree, fails the script: a release must never be labelled with a
tree it was not cut from.

``runtime_packages=<ISO year>-W<ISO week>-<counter>``: not a label. CI passes it
as RUNTIME_PACKAGES, which stands in front of the images' system packages: a new
value installs them afresh, so they get their security updates once a week, and
releases of one week share those layers (task 01a2adf9). The week is UTC; the
counter in runtime-packages.txt forces it in between.
"""

import datetime
import hashlib
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
IRREVERSIBLE_PATH = os.path.join(HERE, "irreversible-migrations.txt")
PACKAGES_PATH = os.path.join(HERE, "runtime-packages.txt")
LABEL_VERSION = "v1"
REPO_ROOT = os.path.dirname(os.path.dirname(HERE))
UPDATER_PATH = os.path.join(REPO_ROOT, "deployment", "installer", "updater", "burrow_update.py")
AGENT_HOST_DIR = "services/agent-host"
TREE_ID = re.compile(r"[0-9a-f]{40}")


def parse_irreversible_text(text):
    return {ln.strip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")}


def irreversible_value(text):
    return f"{LABEL_VERSION}:" + ",".join(sorted(parse_irreversible_text(text)))


def updater_sha256(path=UPDATER_PATH):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def agent_host_tree(repo=REPO_ROOT):
    """The tree id of services/agent-host at HEAD; raises when git cannot say."""
    out = subprocess.run(
        ["git", "-C", repo, "-c", f"safe.directory={repo}", "rev-parse", f"HEAD:{AGENT_HOST_DIR}"],
        capture_output=True, text=True, check=True,
    ).stdout.strip()  # fmt: skip
    if not TREE_ID.fullmatch(out):
        raise ValueError(f"git rev-parse HEAD:{AGENT_HOST_DIR} gave {out!r}, not a 40-hex tree id")
    return out


def runtime_packages(now=None, path=PACKAGES_PATH):
    """`2026-W52-1`: the ISO year (not the calendar year), its week, the counter."""
    with open(path, encoding="utf-8") as handle:
        counter = "".join(ln for ln in handle.read().splitlines() if not ln.startswith("#"))
    if not re.fullmatch(r"[0-9]+", counter):
        raise ValueError(f"{path} holds {counter!r}, not one number")
    year, week, _ = (now or datetime.datetime.now(datetime.timezone.utc)).isocalendar()
    return f"{year}-W{week:02d}-{counter}"


def lines(path=IRREVERSIBLE_PATH, updater=UPDATER_PATH, repo=REPO_ROOT):
    with open(path, encoding="utf-8") as handle:
        irreversible = irreversible_value(handle.read())
    return [
        f"irreversible={irreversible}",
        f"updater_sha256={updater_sha256(updater)}",
        f"agent_host_tree={agent_host_tree(repo)}",
        f"runtime_packages={runtime_packages()}",
    ]


def main():
    for line in lines():
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
