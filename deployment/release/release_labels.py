#!/usr/bin/env python3
"""Image label values for a release build (stdlib only).

Prints ``irreversible=v1:<comma-joined versions>`` for $GITHUB_OUTPUT: the
irreversible-migrations list (irreversible-migrations.txt beside this file),
parsed exactly as the host updater parses the file it reads from an image
(blank lines and lines starting with ``#`` skipped, each line stripped),
sorted. ``v1:`` alone is a real empty list. CI passes the value to both image
Dockerfiles as the BURROW_IRREVERSIBLE_MIGRATIONS build-arg, which sets the
``burrow.release.irreversible-migrations`` label the updater reads from the
image config without pulling the image.
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
IRREVERSIBLE_PATH = os.path.join(HERE, "irreversible-migrations.txt")
LABEL_VERSION = "v1"


def parse_irreversible_text(text):
    return {ln.strip() for ln in text.splitlines() if ln.strip() and not ln.startswith("#")}


def irreversible_value(text):
    return f"{LABEL_VERSION}:" + ",".join(sorted(parse_irreversible_text(text)))


def lines(path=IRREVERSIBLE_PATH):
    with open(path, encoding="utf-8") as handle:
        return [f"irreversible={irreversible_value(handle.read())}"]


def main():
    for line in lines():
        print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
