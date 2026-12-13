#!/usr/bin/env python3
"""Image label values for a release build (stdlib only).

Prints two lines for $GITHUB_OUTPUT.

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
"""

import hashlib
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
IRREVERSIBLE_PATH = os.path.join(HERE, "irreversible-migrations.txt")
LABEL_VERSION = "v1"
REPO_ROOT = os.path.dirname(os.path.dirname(HERE))
UPDATER_PATH = os.path.join(REPO_ROOT, "deployment", "installer", "updater", "burrow_update.py")


def parse_irreversible_text(text):
    return {ln.strip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")}


def irreversible_value(text):
    return f"{LABEL_VERSION}:" + ",".join(sorted(parse_irreversible_text(text)))


def updater_sha256(path=UPDATER_PATH):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def lines(path=IRREVERSIBLE_PATH, updater=UPDATER_PATH):
    with open(path, encoding="utf-8") as handle:
        irreversible = irreversible_value(handle.read())
    return [f"irreversible={irreversible}", f"updater_sha256={updater_sha256(updater)}"]


def main():
    for line in lines():
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
