#!/usr/bin/env python3
"""Write Burrow's Google Play store listing with the Play Developer API v3.

    play_listing.py --key <service-account.json> --listing-dir <dir> \\
        [--package com.koboai.burrow] [--language en-US] [--dry-run] [--data-safety <csv>]

The listing dir (kept OUTSIDE the repo; its assets can carry hostnames):

    listing.json   {"title", "shortDescription", "fullDescription", "captions": [...]}
                   ("captions" is optional: the text set in the screenshots, checked only)
    details.json   {"contactEmail", "contactWebsite"}
    images/<type>/*.png, <type> one of icon, featureGraphic, phoneScreenshots,
                   sevenInchScreenshots, tenInchScreenshots; uploaded in file-name order

The flow is one edit:
    edits.insert -> edits.listings.update(<language>)
    -> per image type present: edits.images.deleteall + edits.images.upload
    -> edits.details.patch -> edits.validate -> edits.commit
--dry-run runs every step, validates, then DELETES the edit: nothing is written.

Every check runs BEFORE the first HTTP call, and any failure refuses the whole
run (exit 4, every problem listed): title <= 30, short description <= 80, full
description <= 4000 characters; icon exactly one 512x512, feature graphic
exactly one 1024x500, phone shots 1080x1920; 2-8 shots per screenshot type
(tablet shots: each side 320-3840 px, at most 2:1); no '#1', 'best', 'free',
'download now', 'new', 'top', 'discount', 'sale', 'million downloads' or
'try now' in the copy or captions (Play's ban on ranking, price and promo words).

--data-safety <csv> posts the Data safety form (applications.dataSafety) after
the commit, never on --dry-run. If Play refuses it for the service account, the
summary says the form goes to the Play Console instead; the listing stays.

Secrets: reuses play_upload.Play, so the key, JWT and access token are never
printed, logged or put in argv; errors carry HTTP status and Google's message.
"""

import argparse
import json
import os
import re
import struct
import sys
import urllib.parse

import play_upload
from play_upload import API, UPLOAD_API, PlayError

TITLE_LIMIT = 30
SHORT_LIMIT = 80
FULL_LIMIT = 4000
SCREENSHOT_TYPES = ("phoneScreenshots", "sevenInchScreenshots", "tenInchScreenshots")
IMAGE_TYPES = ("icon", "featureGraphic") + SCREENSHOT_TYPES
EXACT_SIZES = {"icon": (512, 512), "featureGraphic": (1024, 500), "phoneScreenshots": (1080, 1920)}
REQUIRED_TYPES = ("icon", "featureGraphic", "phoneScreenshots")
SCREENSHOTS_MIN, SCREENSHOTS_MAX = 2, 8
BANNED = [
    ("#1", re.compile(r"#\s*1\b")),
    ("best", re.compile(r"\bbest\b", re.IGNORECASE)),
    ("free", re.compile(r"\bfree\b", re.IGNORECASE)),
    ("download now", re.compile(r"\bdownload\s+now\b", re.IGNORECASE)),
    ("new", re.compile(r"\bnew\b", re.IGNORECASE)),
    # Also named by Play's graphic-assets help (read 2026-12-11).
    ("top", re.compile(r"\btop\b", re.IGNORECASE)),
    ("discount", re.compile(r"\bdiscount", re.IGNORECASE)),
    ("sale", re.compile(r"\bsale\b", re.IGNORECASE)),
    ("million downloads", re.compile(r"\bmillion\s+downloads\b", re.IGNORECASE)),
    ("try now", re.compile(r"\btry\s+now\b", re.IGNORECASE)),
]
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


class ListingRefused(Exception):
    """The listing failed a check; nothing was sent to Play."""

    def __init__(self, problems):
        super().__init__("listing refused before any Play call:\n  " + "\n  ".join(problems))
        self.problems = problems


def png_size(data):
    """(width, height) from a PNG's IHDR, or None when `data` is not a PNG."""
    if len(data) < 24 or not data.startswith(PNG_SIGNATURE) or data[12:16] != b"IHDR":
        return None
    return struct.unpack(">II", data[16:24])


def load_listing(directory):
    """The listing dir as a dict: listing, details, images {type: [(name, bytes)]}."""
    with open(os.path.join(directory, "listing.json"), encoding="utf-8") as f:
        listing = json.load(f)
    with open(os.path.join(directory, "details.json"), encoding="utf-8") as f:
        details = json.load(f)
    images = {}
    for kind in IMAGE_TYPES:
        folder = os.path.join(directory, "images", kind)
        if not os.path.isdir(folder):
            continue
        files = []
        for name in sorted(os.listdir(folder)):
            if name.startswith("."):
                continue
            with open(os.path.join(folder, name), "rb") as f:
                files.append((name, f.read()))
        if files:
            images[kind] = files
    return {"listing": listing, "details": details, "images": images}


def banned_in(text):
    return [word for word, pattern in BANNED if pattern.search(text or "")]


def check(listing):
    """Every problem with the listing, as sentences; [] when it may be sent."""
    problems = []
    copy = listing["listing"]
    for field, limit in (("title", TITLE_LIMIT), ("shortDescription", SHORT_LIMIT), ("fullDescription", FULL_LIMIT)):
        value = copy.get(field)
        if not isinstance(value, str) or not value.strip():
            problems.append(f"{field} is missing")
        elif len(value) > limit:
            problems.append(f"{field} is {len(value)} characters; Play allows {limit}")
    texts = [(field, copy.get(field) or "") for field in ("title", "shortDescription", "fullDescription")]
    texts += [(f"caption {i + 1}", c) for i, c in enumerate(copy.get("captions") or [])]
    for field, text in texts:
        words = banned_in(text)
        if words:
            problems.append(f"{field} contains banned word(s) {', '.join(repr(w) for w in words)}")

    details = listing["details"]
    email = details.get("contactEmail") or ""
    if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", email):
        problems.append("contactEmail is missing or not an email address")
    website = details.get("contactWebsite")
    if website is not None and not str(website).startswith("https://"):
        problems.append("contactWebsite must be an https:// URL")

    images = listing["images"]
    for kind in REQUIRED_TYPES:
        if kind not in images:
            problems.append(f"{kind}: no images/{kind}/*.png")
    for kind, files in images.items():
        if kind in ("icon", "featureGraphic") and len(files) != 1:
            problems.append(f"{kind}: {len(files)} files; Play takes exactly 1")
        if kind in SCREENSHOT_TYPES and not SCREENSHOTS_MIN <= len(files) <= SCREENSHOTS_MAX:
            problems.append(f"{kind}: {len(files)} files; Play takes {SCREENSHOTS_MIN}-{SCREENSHOTS_MAX}")
        for name, data in files:
            size = png_size(data)
            if size is None:
                problems.append(f"{kind}/{name} is not a PNG")
                continue
            width, height = size
            expected = EXACT_SIZES.get(kind)
            if expected and size != expected:
                problems.append(f"{kind}/{name} is {width}x{height}; expected {expected[0]}x{expected[1]}")
            elif not expected:
                if not (320 <= width <= 3840 and 320 <= height <= 3840) or max(size) > 2 * min(size):
                    problems.append(f"{kind}/{name} is {width}x{height}; sides must be 320-3840 px, at most 2:1")
    return problems


def run(play, listing, dry_run, language="en-US", data_safety=None):
    """Check, then write the listing in one edit. Returns a summary; raises ListingRefused or PlayError."""
    problems = check(listing)
    if problems:
        raise ListingRefused(problems)

    package = urllib.parse.quote(play.package)
    lang = urllib.parse.quote(language)
    edit = play.insert_edit()
    try:
        copy = listing["listing"]
        body = {"language": language}
        for field in ("title", "shortDescription", "fullDescription"):
            body[field] = copy[field]
        play.call("edits.listings.update", "PUT", f"{play.base()}/{edit}/listings/{lang}", body)
        uploaded = {}
        for kind in IMAGE_TYPES:
            files = listing["images"].get(kind)
            if not files:
                continue
            play.call("edits.images.deleteall", "DELETE", f"{play.base()}/{edit}/listings/{lang}/{kind}")
            url = f"{UPLOAD_API}/{package}/edits/{edit}/listings/{lang}/{kind}?uploadType=media"
            for _name, data in files:
                play.call("edits.images.upload", "POST", url, data, "image/png")
            uploaded[kind] = len(files)
        details = {k: v for k, v in listing["details"].items() if k in ("contactEmail", "contactWebsite", "contactPhone")}
        play.call("edits.details.patch", "PATCH", f"{play.base()}/{edit}/details", details)
        play.validate(edit)
        if dry_run:
            play.log("dry run: listing validated; deleting the edit (nothing written)")
            play.delete(edit)
            edit = None
            return {"language": language, "images": uploaded, "committed": False}
        play.commit(edit)
        edit = None
    finally:
        if edit is not None:
            try:
                play.delete(edit)
            except PlayError:
                pass
    summary = {"language": language, "images": uploaded, "committed": True}
    if data_safety is not None:
        summary["dataSafety"] = send_data_safety(play, data_safety)
    return summary


def send_data_safety(play, csv_bytes):
    """applications.dataSafety; a refusal for the service account is reported, not raised."""
    url = f"{API}/{urllib.parse.quote(play.package)}/dataSafety"
    try:
        play.call("applications.dataSafety", "POST", url, {"safetyLabels": csv_bytes.decode("utf-8")})
    except PlayError as e:
        return f"not accepted for this account (HTTP {e.status}: {e.message}); enter the Data safety form in the Play Console"
    return "submitted"


def make_play(account, package):
    """The Play client main() uses; tests replace this to mock the HTTP layer."""
    return play_upload.Play(account, package)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--key", required=True, help="service-account JSON path (never printed)")
    parser.add_argument("--package", default="com.koboai.burrow")
    parser.add_argument("--listing-dir", required=True)
    parser.add_argument("--language", default="en-US")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--data-safety", help="Data safety CSV exported from the Play Console form")
    args = parser.parse_args(argv)

    listing = load_listing(args.listing_dir)
    problems = check(listing)
    if problems:
        print("play_listing: " + str(ListingRefused(problems)), file=sys.stderr)
        return 4
    data_safety = None
    if args.data_safety:
        with open(args.data_safety, "rb") as f:
            data_safety = f.read()
    with open(args.key, encoding="utf-8") as f:
        account = json.load(f)
    for field in ("client_email", "private_key", "token_uri"):
        if not account.get(field):
            print(f"play_listing: the key file lacks {field}", file=sys.stderr)
            return 3
    try:
        summary = run(make_play(account, args.package), listing, args.dry_run, args.language, data_safety)
    except ListingRefused as e:
        print(f"play_listing: {e}", file=sys.stderr)
        return 4
    except PlayError as e:
        print(f"play_listing: {e}", file=sys.stderr)
        return 1
    print(json.dumps(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
