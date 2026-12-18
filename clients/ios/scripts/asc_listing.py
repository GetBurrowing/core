#!/usr/bin/env python3
"""Write Burrow's App Store listing with the App Store Connect API, and read it back.

    /usr/bin/python3 asc_listing.py --listing-dir <dir> [--dry-run | --commit]
        [--review-detail <json>] [--locale en-US] [--app-id <id>]
    /usr/bin/python3 asc_listing.py --listing-dir <dir> --read-back
        [--expect-version <x.y>] [--expect-build <n>]
    /usr/bin/python3 asc_listing.py --set-version <x.y> --attach-build <n> --commit
    /usr/bin/python3 asc_listing.py --submit --commit

The listing dir (kept OUTSIDE the repo; its assets can carry hostnames):

    listing.json   {"name", "subtitle", "promotionalText", "description",
                    "keywords", "reviewNotes"}  (subtitle and promotionalText optional)
    images/<displayType>/*.png, uploaded in file-name order. <displayType> is an
                   App Store Connect screenshotDisplayType:
                     APP_IPHONE_67          6.9" iPhone, 1320x2868
                     APP_IPAD_PRO_3GEN_129  13" iPad,    2064x2752
                   Without an images/ dir the screenshot sets are left alone;
                   with one, both types must be present.

--review-detail <json> (optional, read by path, never printed) carries the
appStoreReviewDetail fields that are private to Apple: demoAccountName,
demoAccountPassword, demoAccountRequired, contactFirstName, contactLastName,
contactPhone, contactEmail. Their values never appear in output or errors.

Writes, all on the PREPARE_FOR_SUBMISSION appStoreVersion and only with --commit:
    appInfoLocalizations(<locale>)          name, subtitle
    appStoreVersionLocalizations(<locale>)  description, keywords, promotionalText
    appScreenshotSets per display type      delete every shot in the set, then
                                            reserve, upload, commit each file in
                                            order, then pin that order
    appStoreReviewDetail                    notes (+ --review-detail fields)
    --set-version <x.y>                     the version's versionString
    --attach-build <n>                      the VALID build with that number
    --submit                                a reviewSubmission holding the version
Without --commit (or with --dry-run) the run checks, reads the current state
and prints what it would write; --set-version, --attach-build and --submit
refuse outright (exit 2) without --commit, before any HTTP call.

Every check runs BEFORE the first HTTP call and before the API key is read,
and any failure refuses the whole run (exit 4, every problem listed): name <= 30,
subtitle <= 30, promotionalText <= 170, keywords <= 100, description <= 4000,
reviewNotes <= 4000 characters; 1-10 screenshots per display type, each a PNG
at that type's exact size.

--read-back prints every field, the version, its build and each screenshot
set's count and pixel sizes, and exits 5 when anything differs from the listing
dir (or from --expect-version / --expect-build). Demo-account and contact
fields print only as "set" or "unset".

Exit codes: 0 ok, 1 App Store Connect error, 2 usage, 4 refused by a check,
5 read-back mismatch.

Secrets: asc.env and the .p8 are read by path through set_testflight_notes
(load_env, make_token) and never printed; the JWT never leaves the
Authorization header; errors carry the step, the HTTP status and Apple's
error title/detail only. Needs pyjwt + cryptography (the build host's
/usr/bin/python3 has them).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import set_testflight_notes  # noqa: E402  load_env, make_token, BUNDLE_ID, ASC_BASE

ASC_BASE = set_testflight_notes.ASC_BASE
BUNDLE_ID = set_testflight_notes.BUNDLE_ID

LIMITS = {
    "name": 30,
    "subtitle": 30,
    "promotionalText": 170,
    "keywords": 100,
    "description": 4000,
    "reviewNotes": 4000,
}
REQUIRED_FIELDS = ("name", "description", "keywords", "reviewNotes")
INFO_FIELDS = ("name", "subtitle")
VERSION_FIELDS = ("description", "keywords", "promotionalText")
# screenshotDisplayType -> the one portrait size this script accepts for it.
# App Store Connect files 6.9" iPhone shots under APP_IPHONE_67 and 13" iPad
# shots under APP_IPAD_PRO_3GEN_129; the enum has no separate 6.9"/13" names
# (Apple's ScreenshotDisplayType reference and "Screenshot specifications").
DISPLAY_TYPES = {
    "APP_IPHONE_67": (1320, 2868),
    "APP_IPAD_PRO_3GEN_129": (2064, 2752),
}
SHOTS_MIN, SHOTS_MAX = 1, 10
REVIEW_DETAIL_KEYS = (
    "demoAccountName",
    "demoAccountPassword",
    "demoAccountRequired",
    "contactFirstName",
    "contactLastName",
    "contactPhone",
    "contactEmail",
)
PRIVATE_REVIEW_KEYS = tuple(k for k in REVIEW_DETAIL_KEYS if k != "demoAccountRequired")
WRITABLE_STATE = "PREPARE_FOR_SUBMISSION"
LIVE_STATES = {"READY_FOR_SALE", "READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION",
               "REPLACED_WITH_NEW_INFO", "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE"}
VERSION_RE = re.compile(r"^\d+(\.\d+){1,2}$")
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


class ListingRefused(Exception):
    """The listing failed a check; nothing was sent to App Store Connect."""

    def __init__(self, problems):
        super().__init__("listing refused before any App Store Connect call:\n  " + "\n  ".join(problems))
        self.problems = problems


class AscError(Exception):
    """An App Store Connect call failed: step, HTTP status and Apple's message only."""

    def __init__(self, step, status, message):
        super().__init__(f"{step}: HTTP {status}: {message}")
        self.step, self.status, self.message = step, status, message


def png_size(data):
    """(width, height) from a PNG's IHDR, or None when `data` is not a PNG."""
    if len(data) < 24 or not data.startswith(PNG_SIGNATURE) or data[12:16] != b"IHDR":
        return None
    return struct.unpack(">II", data[16:24])


# ---------------------------------------------------------------- listing dir

def load_listing(directory):
    """The listing dir as {"listing": {...}, "images": {type: [(name, bytes)]} or None}."""
    with open(os.path.join(directory, "listing.json"), encoding="utf-8") as f:
        listing = json.load(f)
    root = os.path.join(directory, "images")
    images = None
    if os.path.isdir(root):
        images = {}
        for kind in sorted(os.listdir(root)):
            folder = os.path.join(root, kind)
            if kind.startswith(".") or not os.path.isdir(folder):
                continue
            files = []
            for name in sorted(os.listdir(folder)):
                if name.startswith("."):
                    continue
                with open(os.path.join(folder, name), "rb") as f:
                    files.append((name, f.read()))
            images[kind] = files
    return {"listing": listing, "images": images}


def load_review_detail(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def check(listing=None, review_detail=None, set_version=None, attach_build=None):
    """Every problem, as sentences; [] when the run may proceed. Never echoes a private value."""
    problems = []
    if listing is not None:
        copy = listing["listing"]
        if not isinstance(copy, dict):
            return ["listing.json is not a JSON object"]
        for field in sorted(set(copy) - set(LIMITS)):
            problems.append(f"listing.json has unknown field {field!r}")
        for field, limit in LIMITS.items():
            value = copy.get(field)
            if value is None:
                if field in REQUIRED_FIELDS:
                    problems.append(f"{field} is missing")
                continue
            if not isinstance(value, str) or (field in REQUIRED_FIELDS and not value.strip()):
                problems.append(f"{field} is missing or not text")
            elif len(value) > limit:
                problems.append(f"{field} is {len(value)} characters; App Store Connect allows {limit}")
        images = listing["images"]
        if images is not None:
            for kind in DISPLAY_TYPES:
                if kind not in images:
                    problems.append(f"{kind}: no images/{kind}/*.png")
            for kind, files in images.items():
                expected = DISPLAY_TYPES.get(kind)
                if expected is None:
                    problems.append(f"images/{kind}: not a display type this script writes ({', '.join(DISPLAY_TYPES)})")
                    continue
                if not SHOTS_MIN <= len(files) <= SHOTS_MAX:
                    problems.append(f"{kind}: {len(files)} files; App Store Connect takes {SHOTS_MIN}-{SHOTS_MAX}")
                for name, data in files:
                    size = png_size(data)
                    if size is None:
                        problems.append(f"{kind}/{name} is not a PNG")
                    elif size != expected:
                        problems.append(f"{kind}/{name} is {size[0]}x{size[1]}; expected {expected[0]}x{expected[1]}")
    if review_detail is not None:
        if not isinstance(review_detail, dict):
            problems.append("--review-detail is not a JSON object")
        else:
            for key in sorted(set(review_detail) - set(REVIEW_DETAIL_KEYS)):
                problems.append(f"--review-detail has unknown field {key!r}")
            required = review_detail.get("demoAccountRequired")
            if required is not None and not isinstance(required, bool):
                problems.append("--review-detail demoAccountRequired must be true or false")
            if required is True and not (review_detail.get("demoAccountName") and review_detail.get("demoAccountPassword")):
                problems.append("--review-detail demoAccountRequired is true but the demo account name or password is empty")
    if set_version is not None and not VERSION_RE.match(set_version):
        problems.append(f"--set-version {set_version!r} is not x.y or x.y.z")
    if attach_build is not None and not re.fullmatch(r"\d+", attach_build):
        problems.append(f"--attach-build {attach_build!r} is not a build number")
    return problems


# ---------------------------------------------------------------- HTTP client

def urllib_http(method, url, headers, body):
    """(status, bytes). Never raises for an HTTP status; the caller decides."""
    req = urllib.request.Request(url, data=body, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def apple_message(raw):
    """Apple's JSON:API errors as 'title: detail'; never the request."""
    try:
        doc = json.loads(raw or b"{}")
    except ValueError:
        return "non-JSON error body"
    errors = doc.get("errors") if isinstance(doc, dict) else None
    if not errors:
        return "no error detail"
    return "; ".join(f"{e.get('title', '')}: {e.get('detail', '')}".strip(": ") for e in errors)


class Asc:
    """App Store Connect calls. `http` and `token_fn` are injectable for tests."""

    def __init__(self, token_fn, http=urllib_http, clock=time.time, redact=()):
        self.token_fn = token_fn
        self.http = http
        self.clock = clock
        self.redact = [s for s in redact if isinstance(s, str) and s]
        self._token = None
        self._minted = 0.0

    def _scrub(self, text):
        for secret in self.redact:
            text = text.replace(secret, "****")
        return text

    def token(self):
        # ES256 JWTs last 20 min; mint a fresh one after 15.
        if self._token is None or self.clock() - self._minted > 900:
            self._token, self._minted = self.token_fn(), self.clock()
        return self._token

    def call(self, step, method, path, body=None):
        url = path if path.startswith("https://") else ASC_BASE + path
        headers = {"Authorization": "Bearer " + self.token(), "Content-Type": "application/json"}
        data = json.dumps(body).encode() if body is not None else None
        status, raw = self.http(method, url, headers, data)
        if status >= 400:
            raise AscError(step, status, self._scrub(apple_message(raw)))
        return json.loads(raw) if raw else {}

    def get(self, step, path):
        return self.call(step, "GET", path)

    def upload(self, step, operation, data):
        """One part of an asset reservation; the URL is Apple's, so no Authorization."""
        offset, length = operation.get("offset", 0), operation.get("length", len(data))
        headers = {h["name"]: h["value"] for h in operation.get("requestHeaders") or []}
        status, raw = self.http(operation.get("method", "PUT"), operation["url"], headers, data[offset:offset + length])
        if status >= 400:
            raise AscError(step, status, "upload refused")


def make_asc(redact=()):
    """The client main() uses; tests replace this to mock the HTTP layer and the key."""
    env = set_testflight_notes.load_env()
    return Asc(lambda: set_testflight_notes.make_token(env), redact=redact)


# ---------------------------------------------------------------- reads

def _state(attrs):
    return attrs.get("appStoreState") or attrs.get("appVersionState") or attrs.get("state")


def _by_locale(items, locale, what):
    for item in items:
        if item.get("attributes", {}).get("locale") == locale:
            return item
    raise AscError(what, 404, f"no {locale} localization")


def resolve(asc, locale="en-US", app_id=None, for_write=False):
    """The records a run touches, read-only."""
    if app_id is None:
        apps = asc.get("apps", "/v1/apps?filter[bundleId]=" + urllib.parse.quote(BUNDLE_ID))["data"]
        if not apps:
            raise AscError("apps", 404, f"no app record for {BUNDLE_ID}")
        app_id = apps[0]["id"]
    ctx = {"app_id": app_id, "locale": locale}

    infos = asc.get("appInfos", f"/v1/apps/{app_id}/appInfos")["data"]
    open_infos = [i for i in infos if _state(i.get("attributes", {})) not in LIVE_STATES]
    if not (open_infos or infos):
        raise AscError("appInfos", 404, "no appInfo")
    info = (open_infos or infos)[0]
    ctx["info_loc"] = _by_locale(
        asc.get("appInfoLocalizations", f"/v1/appInfos/{info['id']}/appInfoLocalizations?limit=50")["data"],
        locale, "appInfoLocalizations")

    versions = asc.get("appStoreVersions", f"/v1/apps/{app_id}/appStoreVersions?filter[platform]=IOS&limit=50")["data"]
    writable = [v for v in versions if _state(v["attributes"]) == WRITABLE_STATE]
    if for_write:
        if not writable:
            raise AscError("appStoreVersions", 409, f"no {WRITABLE_STATE} iOS appStoreVersion")
        version = writable[0]
    else:
        pending = [v for v in versions if _state(v["attributes"]) not in LIVE_STATES]
        if not (writable or pending or versions):
            raise AscError("appStoreVersions", 404, "no iOS appStoreVersion")
        version = (writable or pending or versions)[0]
    ctx["version"] = version
    ctx["build"] = asc.get("build", f"/v1/appStoreVersions/{version['id']}/build").get("data")
    ctx["version_loc"] = _by_locale(
        asc.get("appStoreVersionLocalizations", f"/v1/appStoreVersions/{version['id']}/appStoreVersionLocalizations?limit=50")["data"],
        locale, "appStoreVersionLocalizations")
    sets = asc.get("appScreenshotSets", f"/v1/appStoreVersionLocalizations/{ctx['version_loc']['id']}/appScreenshotSets?limit=50")["data"]
    ctx["sets"] = {s["attributes"]["screenshotDisplayType"]: s["id"] for s in sets}
    try:
        ctx["review"] = asc.get("appStoreReviewDetail", f"/v1/appStoreVersions/{version['id']}/appStoreReviewDetail").get("data")
    except AscError as e:
        if e.status != 404:
            raise
        ctx["review"] = None
    return ctx


def screenshots(asc, set_id):
    return asc.get("appScreenshots", f"/v1/appScreenshotSets/{set_id}/appScreenshots?limit=50")["data"]


# ---------------------------------------------------------------- writes

def _patch(asc, step, kind, record_id, attributes):
    asc.call(step, "PATCH", f"/v1/{kind}/{record_id}",
             {"data": {"type": kind, "id": record_id, "attributes": attributes}})


def write_screenshot_set(asc, ctx, kind, files):
    set_id = ctx["sets"].get(kind)
    if set_id is None:
        set_id = asc.call("appScreenshotSets.create", "POST", "/v1/appScreenshotSets", {"data": {
            "type": "appScreenshotSets",
            "attributes": {"screenshotDisplayType": kind},
            "relationships": {"appStoreVersionLocalization": {
                "data": {"type": "appStoreVersionLocalizations", "id": ctx["version_loc"]["id"]}}},
        }})["data"]["id"]
        ctx["sets"][kind] = set_id
    for shot in screenshots(asc, set_id):
        asc.call("appScreenshots.delete", "DELETE", f"/v1/appScreenshots/{shot['id']}")
    ids = []
    for name, data in files:
        shot = asc.call("appScreenshots.reserve", "POST", "/v1/appScreenshots", {"data": {
            "type": "appScreenshots",
            "attributes": {"fileName": name, "fileSize": len(data)},
            "relationships": {"appScreenshotSet": {"data": {"type": "appScreenshotSets", "id": set_id}}},
        }})["data"]
        for operation in shot["attributes"].get("uploadOperations") or []:
            asc.upload("appScreenshots.upload", operation, data)
        _patch(asc, "appScreenshots.commit", "appScreenshots", shot["id"],
               {"uploaded": True, "sourceFileChecksum": hashlib.md5(data).hexdigest()})
        ids.append(shot["id"])
    asc.call("appScreenshotSets.order", "PATCH", f"/v1/appScreenshotSets/{set_id}/relationships/appScreenshots",
             {"data": [{"type": "appScreenshots", "id": i} for i in ids]})
    return len(ids)


def write_review_detail(asc, ctx, notes, review_detail):
    attributes = dict(review_detail or {})
    if notes is not None:
        attributes["notes"] = notes
    if not attributes:
        return
    if ctx["review"]:
        _patch(asc, "appStoreReviewDetails.update", "appStoreReviewDetails", ctx["review"]["id"], attributes)
    else:
        asc.call("appStoreReviewDetails.create", "POST", "/v1/appStoreReviewDetails", {"data": {
            "type": "appStoreReviewDetails",
            "attributes": attributes,
            "relationships": {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": ctx["version"]["id"]}}},
        }})


def find_build(asc, app_id, number):
    builds = asc.get("builds", f"/v1/builds?filter[app]={app_id}&filter[version]={number}&limit=10")["data"]
    if len(builds) != 1:
        raise AscError("builds", 404, f"{len(builds)} builds numbered {number}; expected exactly 1")
    state = builds[0]["attributes"].get("processingState")
    if state != "VALID":
        raise AscError("builds", 409, f"build {number} is {state}, not VALID")
    return builds[0]


def submit(asc, ctx):
    app_id, version_id = ctx["app_id"], ctx["version"]["id"]
    if not asc.get("build", f"/v1/appStoreVersions/{version_id}/build").get("data"):
        raise AscError("reviewSubmissions", 409, "the appStoreVersion has no build attached")
    open_subs = asc.get("reviewSubmissions",
                        f"/v1/reviewSubmissions?filter[app]={app_id}&filter[platform]=IOS&filter[state]=READY_FOR_REVIEW")["data"]
    if open_subs:
        sub_id = open_subs[0]["id"]
        items = asc.get("reviewSubmissionItems", f"/v1/reviewSubmissions/{sub_id}/items?include=appStoreVersion")["data"]
        linked = [(((i.get("relationships") or {}).get("appStoreVersion") or {}).get("data") or {}).get("id")
                  for i in items]
        has_version = version_id in linked
    else:
        sub_id = asc.call("reviewSubmissions.create", "POST", "/v1/reviewSubmissions", {"data": {
            "type": "reviewSubmissions",
            "attributes": {"platform": "IOS"},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
        }})["data"]["id"]
        has_version = False
    if not has_version:
        asc.call("reviewSubmissionItems.create", "POST", "/v1/reviewSubmissionItems", {"data": {
            "type": "reviewSubmissionItems",
            "relationships": {
                "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sub_id}},
                "appStoreVersion": {"data": {"type": "appStoreVersions", "id": version_id}},
            },
        }})
    _patch(asc, "reviewSubmissions.submit", "reviewSubmissions", sub_id, {"submitted": True})
    return sub_id


def run(asc, listing=None, commit=False, review_detail=None, set_version=None, attach_build=None,
        do_submit=False, locale="en-US", app_id=None):
    """Check, then (with commit) write. Returns a summary; raises ListingRefused or AscError."""
    problems = check(listing, review_detail, set_version, attach_build)
    if problems:
        raise ListingRefused(problems)
    if not commit and (set_version or attach_build or do_submit):
        raise ListingRefused(["--set-version, --attach-build and --submit refuse without --commit"])

    ctx = resolve(asc, locale, app_id, for_write=True)
    summary = {"committed": commit, "appStoreVersion": ctx["version"]["id"],
               "versionString": ctx["version"]["attributes"].get("versionString")}
    if listing is not None:
        copy = listing["listing"]
        info = {f: copy[f] for f in INFO_FIELDS if f in copy}
        version_copy = {f: copy[f] for f in VERSION_FIELDS if f in copy}
        images = listing["images"] or {}
        existing = {kind: len(screenshots(asc, ctx["sets"][kind])) if kind in ctx["sets"] else 0 for kind in images}
        summary["appInfoLocalization"] = sorted(info)
        summary["appStoreVersionLocalization"] = sorted(version_copy)
        summary["screenshots"] = {k: {"delete": existing[k], "upload": len(images[k])} for k in images}
        summary["reviewDetail"] = sorted({"notes"} | set(review_detail or {}))
        if commit:
            _patch(asc, "appInfoLocalizations.update", "appInfoLocalizations", ctx["info_loc"]["id"], info)
            _patch(asc, "appStoreVersionLocalizations.update", "appStoreVersionLocalizations",
                   ctx["version_loc"]["id"], version_copy)
            for kind in DISPLAY_TYPES:
                if kind in images:
                    write_screenshot_set(asc, ctx, kind, images[kind])
            write_review_detail(asc, ctx, copy.get("reviewNotes"), review_detail)
    elif review_detail is not None:
        summary["reviewDetail"] = sorted(review_detail)
        if commit:
            write_review_detail(asc, ctx, None, review_detail)
    if set_version:
        _patch(asc, "appStoreVersions.update", "appStoreVersions", ctx["version"]["id"], {"versionString": set_version})
        summary["versionString"] = set_version
    if attach_build:
        build = find_build(asc, ctx["app_id"], attach_build)
        asc.call("appStoreVersions.build", "PATCH", f"/v1/appStoreVersions/{ctx['version']['id']}/relationships/build",
                 {"data": {"type": "builds", "id": build["id"]}})
        summary["build"] = attach_build
    if do_submit:
        summary["reviewSubmission"] = submit(asc, ctx)
    return summary


# ---------------------------------------------------------------- read-back

def read_back(asc, listing, locale="en-US", app_id=None, expect_version=None, expect_build=None):
    """(lines, mismatches). Read-only; private review fields print as set/unset."""
    ctx = resolve(asc, locale, app_id)
    lines, mismatches = [], []
    copy = listing["listing"]
    remote = dict(ctx["info_loc"]["attributes"])
    remote.update(ctx["version_loc"]["attributes"])
    review_attrs = (ctx["review"] or {}).get("attributes") or {}
    remote["reviewNotes"] = review_attrs.get("notes")

    version_attrs = ctx["version"]["attributes"]
    build_number = (ctx["build"] or {}).get("attributes", {}).get("version")
    lines.append(f"appStoreVersion: {version_attrs.get('versionString')} {_state(version_attrs)}")
    lines.append(f"build: {build_number or 'none attached'}")
    if expect_version is not None and version_attrs.get("versionString") != expect_version:
        mismatches.append(f"versionString is {version_attrs.get('versionString')!r}; expected {expect_version!r}")
    if expect_build is not None and build_number != expect_build:
        mismatches.append(f"build is {build_number!r}; expected {expect_build!r}")

    for field in LIMITS:
        value = remote.get(field)
        lines.append(f"{field} ({len(value or '')} chars): {json.dumps(value)}")
        if field in copy and (value or "") != copy[field]:
            mismatches.append(f"{field} differs from listing.json")
    for key in REVIEW_DETAIL_KEYS:
        value = review_attrs.get(key)
        if key in PRIVATE_REVIEW_KEYS:
            lines.append(f"reviewDetail.{key}: {'set' if value else 'unset'}")
        else:
            lines.append(f"reviewDetail.{key}: {json.dumps(value)}")

    local_images = listing["images"] or {}
    for kind in sorted(set(ctx["sets"]) | set(local_images)):
        shots = screenshots(asc, ctx["sets"][kind]) if kind in ctx["sets"] else []
        sizes, names, states = [], [], []
        for shot in shots:
            attrs = shot.get("attributes") or {}
            asset = attrs.get("imageAsset") or {}
            sizes.append((asset.get("width"), asset.get("height")))
            names.append(attrs.get("fileName"))
            states.append(((attrs.get("assetDeliveryState") or {}).get("state")) or "UNKNOWN")
        shown = ", ".join(f"{w}x{h}" for w, h in sizes) or "-"
        lines.append(f"screenshots {kind}: {len(shots)} [{shown}] states={sorted(set(states)) or '-'}")
        if kind not in local_images:
            continue
        files = local_images[kind]
        if len(shots) != len(files):
            mismatches.append(f"{kind}: {len(shots)} shots; listing has {len(files)}")
        expected = DISPLAY_TYPES.get(kind)
        if expected and any(s != expected for s in sizes):
            mismatches.append(f"{kind}: a shot is not {expected[0]}x{expected[1]}")
        if names != [n for n, _ in files]:
            mismatches.append(f"{kind}: file order differs from images/{kind}")
        if "FAILED" in states:
            mismatches.append(f"{kind}: a shot failed processing")
    # A private value pasted into the notes or a name field is still masked.
    private = [str(review_attrs[k]) for k in PRIVATE_REVIEW_KEYS if review_attrs.get(k)]
    for secret in private:
        lines = [line.replace(secret, "****") for line in lines]
        lines = [line.replace(json.dumps(secret)[1:-1], "****") for line in lines]
    return lines, mismatches


# ---------------------------------------------------------------- CLI

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--listing-dir")
    parser.add_argument("--review-detail", help="JSON of private review fields (never printed)")
    parser.add_argument("--locale", default="en-US")
    parser.add_argument("--app-id", help="App Store Connect app id (default: looked up by bundle id)")
    parser.add_argument("--dry-run", action="store_true", help="check and read only (the default without --commit)")
    parser.add_argument("--commit", action="store_true", help="write")
    parser.add_argument("--read-back", action="store_true")
    parser.add_argument("--expect-version")
    parser.add_argument("--expect-build")
    parser.add_argument("--set-version")
    parser.add_argument("--attach-build")
    parser.add_argument("--submit", action="store_true")
    args = parser.parse_args(argv)

    def usage(message):
        print(f"asc_listing: {message}", file=sys.stderr)
        return 2

    writes = args.set_version or args.attach_build or args.submit
    if args.commit and args.dry_run:
        return usage("--commit and --dry-run are exclusive")
    if args.read_back and (args.commit or writes or args.review_detail):
        return usage("--read-back only reads; drop --commit, --set-version, --attach-build, --submit, --review-detail")
    if args.read_back and not args.listing_dir:
        return usage("--read-back needs --listing-dir to compare against")
    if writes and not args.commit:
        return usage("--set-version, --attach-build and --submit refuse without --commit; nothing was sent")
    if not (args.listing_dir or args.review_detail or writes):
        return usage("nothing to do: pass --listing-dir, --review-detail, --set-version, --attach-build or --submit")

    listing = load_listing(args.listing_dir) if args.listing_dir else None
    review_detail = load_review_detail(args.review_detail) if args.review_detail else None
    problems = check(listing, review_detail, args.set_version, args.attach_build)
    if problems:
        print("asc_listing: " + str(ListingRefused(problems)), file=sys.stderr)
        return 4
    redact = [str(v) for k, v in (review_detail or {}).items() if k in PRIVATE_REVIEW_KEYS and v]
    try:
        asc = make_asc(redact)
        if args.read_back:
            lines, mismatches = read_back(asc, listing, args.locale, args.app_id, args.expect_version, args.expect_build)
            print("\n".join(lines))
            if mismatches:
                print("asc_listing: read-back MISMATCH:\n  " + "\n  ".join(mismatches), file=sys.stderr)
                return 5
            print("read-back: matches the listing dir")
            return 0
        if not args.commit:
            print("asc_listing: dry run (no --commit): checked and read only; nothing written", file=sys.stderr)
        summary = run(asc, listing, args.commit, review_detail, args.set_version, args.attach_build,
                      args.submit, args.locale, args.app_id)
    except ListingRefused as e:
        print(f"asc_listing: {e}", file=sys.stderr)
        return 4
    except AscError as e:
        print(f"asc_listing: {e}", file=sys.stderr)
        return 1
    print(json.dumps(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
