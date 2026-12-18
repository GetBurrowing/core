#!/usr/bin/env python3
"""Unit tests for asc_listing.py with the App Store Connect HTTP layer faked.

    cd clients/ios/scripts && /usr/bin/python3 -m unittest test_asc_listing -v
"""

import contextlib
import hashlib
import io
import json
import os
import re
import struct
import sys
import tempfile
import unittest
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import asc_listing  # noqa: E402

TOKEN = "eyJ.JWT-NEVER-PRINTED.sig"
DEMO_NAME = "demo-reviewer-NAME-7731"
DEMO_PASSWORD = "demo-PASSWORD-never-printed-5519"
PHONE = "+1 555 0100 4242"
SECRETS = (TOKEN, DEMO_NAME, DEMO_PASSWORD, PHONE)
IPHONE, IPAD = "APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129"


def png(width, height):
    """A PNG signature and IHDR chunk of the given size (all asc_listing reads)."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    chunk = struct.pack(">I", len(ihdr)) + b"IHDR" + ihdr + struct.pack(">I", zlib.crc32(b"IHDR" + ihdr))
    return b"\x89PNG\r\n\x1a\n" + chunk + bytes(range(40))


LISTING = {
    "name": "Burrow",
    "subtitle": "Your team and your agents",
    "promotionalText": "Chat, calls and tasks with your team.",
    "description": "Burrow is chat, calls and tasks.\n\nMore here.",
    "keywords": "team chat,agents,tasks",
    "reviewNotes": "Burrow signs in to the user's own install. A review install is provided.",
}
IMAGES = {IPHONE: [(1320, 2868)] * 3, IPAD: [(2064, 2752)] * 2}
REVIEW_DETAIL = {
    "demoAccountName": DEMO_NAME,
    "demoAccountPassword": DEMO_PASSWORD,
    "demoAccountRequired": True,
    "contactPhone": PHONE,
}


def make_dir(root, listing=None, images=None):
    with open(os.path.join(root, "listing.json"), "w") as f:
        json.dump(LISTING if listing is None else listing, f)
    for kind, sizes in (IMAGES if images is None else images).items():
        os.makedirs(os.path.join(root, "images", kind), exist_ok=True)
        for i, (w, h) in enumerate(sizes):
            with open(os.path.join(root, "images", kind, f"{i + 1:02d}.png"), "wb") as f:
                f.write(png(w, h))
    return root


class FakeAsc:
    """A small stateful App Store Connect: enough routes for the script's flow."""

    def __init__(self, fail_on=None, echo_secret_in_error=None):
        self.calls = []
        self.fail_on = fail_on
        self.echo = echo_secret_in_error
        self.n = 0
        self.info_loc = {"locale": "en-US", "name": "Old", "subtitle": "Old sub"}
        self.version = {"versionString": "1.0", "appStoreState": "PREPARE_FOR_SUBMISSION", "platform": "IOS"}
        self.version_loc = {"locale": "en-US", "description": "old", "keywords": "old", "promotionalText": "old"}
        self.build = None
        self.builds = {"27": {"id": "build27", "attributes": {"version": "27", "processingState": "VALID"}}}
        self.sets = {"set-old": {"type": IPHONE, "shots": ["shot-old-1", "shot-old-2"]}}
        self.shots = {
            "shot-old-1": {"fileName": "a.png", "width": 1290, "height": 2796, "data": b""},
            "shot-old-2": {"fileName": "b.png", "width": 1290, "height": 2796, "data": b""},
        }
        self.review = None
        self.submissions = {}

    def new_id(self, prefix):
        self.n += 1
        return f"{prefix}{self.n}"

    @property
    def writes(self):
        return [(m, u) for m, u in self.calls if m != "GET"]

    def __call__(self, method, url, headers, body):
        self.calls.append((method, url))
        if url.startswith("https://upload.example/"):
            assert "Authorization" not in headers, "upload URLs are Apple's; no bearer token"
            shot_id, part = url.rsplit("/", 2)[1:]
            self.shots[shot_id]["parts"][int(part)] = body
            return 200, b""
        assert headers.get("Authorization") == "Bearer " + TOKEN
        path = url[len(asc_listing.ASC_BASE):]
        if self.fail_on and re.search(self.fail_on, f"{method} {path}"):
            detail = "backend error" + (f" for {self.echo}" if self.echo else "")
            return 500, json.dumps({"errors": [{"title": "Server error", "detail": detail}]}).encode()
        payload = json.loads(body) if body else None
        status, doc = self.route(method, path.split("?")[0], path, payload)
        return status, (json.dumps(doc).encode() if doc is not None else b"")

    def shot_record(self, shot_id):
        s = self.shots[shot_id]
        return {"id": shot_id, "attributes": {
            "fileName": s["fileName"],
            "imageAsset": {"width": s["width"], "height": s["height"]},
            "assetDeliveryState": {"state": "COMPLETE"},
        }}

    def route(self, method, path, full, payload):
        g = method == "GET"
        if g and path == "/v1/apps":
            return 200, {"data": [{"id": "app1"}]}
        if g and path == "/v1/apps/app1/appInfos":
            return 200, {"data": [{"id": "info1", "attributes": {"state": "PREPARE_FOR_SUBMISSION"}}]}
        if g and path == "/v1/appInfos/info1/appInfoLocalizations":
            return 200, {"data": [{"id": "il1", "attributes": dict(self.info_loc)}]}
        if g and path == "/v1/apps/app1/appStoreVersions":
            return 200, {"data": [{"id": "v1", "attributes": dict(self.version)}]}
        if g and path == "/v1/appStoreVersions/v1/build":
            return 200, {"data": self.build}
        if g and path == "/v1/appStoreVersions/v1/appStoreVersionLocalizations":
            return 200, {"data": [{"id": "vl1", "attributes": dict(self.version_loc)}]}
        if g and path == "/v1/appStoreVersionLocalizations/vl1/appScreenshotSets":
            return 200, {"data": [{"id": k, "attributes": {"screenshotDisplayType": v["type"]}} for k, v in self.sets.items()]}
        m = re.fullmatch(r"/v1/appScreenshotSets/([^/]+)/appScreenshots", path)
        if g and m:
            return 200, {"data": [self.shot_record(i) for i in self.sets[m.group(1)]["shots"]]}
        if g and path == "/v1/appStoreVersions/v1/appStoreReviewDetail":
            return 200, {"data": self.review}
        if g and path == "/v1/builds":
            number = re.search(r"filter\[version\]=(\d+)", full).group(1)
            return 200, {"data": [self.builds[number]] if number in self.builds else []}
        if g and path == "/v1/reviewSubmissions":
            return 200, {"data": [{"id": k} for k, v in self.submissions.items() if not v["submitted"]]}
        if method == "PATCH" and path == "/v1/appInfoLocalizations/il1":
            self.info_loc.update(payload["data"]["attributes"])
            return 200, {"data": {}}
        if method == "PATCH" and path == "/v1/appStoreVersionLocalizations/vl1":
            self.version_loc.update(payload["data"]["attributes"])
            return 200, {"data": {}}
        if method == "PATCH" and path == "/v1/appStoreVersions/v1":
            self.version.update(payload["data"]["attributes"])
            return 200, {"data": {}}
        if method == "PATCH" and path == "/v1/appStoreVersions/v1/relationships/build":
            self.build = self.builds["27"] if payload["data"]["id"] == "build27" else None
            return 204, None
        if method == "POST" and path == "/v1/appScreenshotSets":
            set_id = self.new_id("set")
            self.sets[set_id] = {"type": payload["data"]["attributes"]["screenshotDisplayType"], "shots": []}
            return 201, {"data": {"id": set_id}}
        m = re.fullmatch(r"/v1/appScreenshots/([^/]+)", path)
        if method == "DELETE" and m:
            for s in self.sets.values():
                if m.group(1) in s["shots"]:
                    s["shots"].remove(m.group(1))
            del self.shots[m.group(1)]
            return 204, None
        if method == "POST" and path == "/v1/appScreenshots":
            shot_id = self.new_id("shot")
            attrs = payload["data"]["attributes"]
            size = attrs["fileSize"]
            half = size // 2
            self.shots[shot_id] = {"fileName": attrs["fileName"], "width": None, "height": None, "parts": {}, "size": size}
            self.sets[payload["data"]["relationships"]["appScreenshotSet"]["data"]["id"]]["shots"].append(shot_id)
            ops = [
                {"method": "PUT", "url": f"https://upload.example/{shot_id}/0", "offset": 0, "length": half,
                 "requestHeaders": [{"name": "Content-Type", "value": "image/png"}]},
                {"method": "PUT", "url": f"https://upload.example/{shot_id}/1", "offset": half, "length": size - half,
                 "requestHeaders": [{"name": "Content-Type", "value": "image/png"}]},
            ]
            return 201, {"data": {"id": shot_id, "attributes": {"uploadOperations": ops}}}
        if method == "PATCH" and m:
            shot = self.shots[m.group(1)]
            data = b"".join(shot["parts"][i] for i in sorted(shot["parts"]))
            attrs = payload["data"]["attributes"]
            assert attrs["uploaded"] is True
            assert attrs["sourceFileChecksum"] == hashlib.md5(data).hexdigest(), "checksum of the uploaded bytes"
            shot["width"], shot["height"] = asc_listing.png_size(data)
            return 200, {"data": {}}
        m = re.fullmatch(r"/v1/appScreenshotSets/([^/]+)/relationships/appScreenshots", path)
        if method == "PATCH" and m:
            self.sets[m.group(1)]["shots"] = [d["id"] for d in payload["data"]]
            return 204, None
        if method == "POST" and path == "/v1/appStoreReviewDetails":
            self.review = {"id": "rd1", "attributes": dict(payload["data"]["attributes"])}
            return 201, {"data": self.review}
        if method == "PATCH" and path == "/v1/appStoreReviewDetails/rd1":
            self.review["attributes"].update(payload["data"]["attributes"])
            return 200, {"data": self.review}
        if method == "POST" and path == "/v1/reviewSubmissions":
            sub_id = self.new_id("sub")
            self.submissions[sub_id] = {"items": [], "submitted": False}
            return 201, {"data": {"id": sub_id}}
        if method == "POST" and path == "/v1/reviewSubmissionItems":
            rel = payload["data"]["relationships"]
            self.submissions[rel["reviewSubmission"]["data"]["id"]]["items"].append(rel["appStoreVersion"]["data"]["id"])
            return 201, {"data": {"id": self.new_id("item")}}
        m = re.fullmatch(r"/v1/reviewSubmissions/([^/]+)", path)
        if method == "PATCH" and m:
            self.submissions[m.group(1)]["submitted"] = payload["data"]["attributes"]["submitted"]
            return 200, {"data": {}}
        return 404, {"errors": [{"title": "Not found", "detail": f"fake has no route {method} {path}"}]}


def client(http, redact=()):
    return asc_listing.Asc(lambda: TOKEN, http=http, clock=lambda: 1_800_000_000, redact=redact)


class TmpCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def fresh(self):
        return tempfile.mkdtemp(dir=self.tmp.name)

    def listing(self, **kw):
        return asc_listing.load_listing(make_dir(self.fresh(), **kw))


class AscListingFlowTest(TmpCase):
    def test_commit_writes_every_field_then_replaces_each_set_in_file_order(self):
        http = FakeAsc()
        summary = asc_listing.run(client(http), self.listing(), commit=True, review_detail=REVIEW_DETAIL)
        self.assertTrue(summary["committed"])
        self.assertEqual(http.info_loc["name"], LISTING["name"])
        self.assertEqual(http.info_loc["subtitle"], LISTING["subtitle"])
        for field in ("description", "keywords", "promotionalText"):
            self.assertEqual(http.version_loc[field], LISTING[field])
        self.assertEqual(http.review["attributes"]["notes"], LISTING["reviewNotes"])
        self.assertEqual(http.review["attributes"]["demoAccountPassword"], DEMO_PASSWORD)
        self.assertNotIn("shot-old-1", http.shots)
        by_type = {v["type"]: v["shots"] for v in http.sets.values()}
        self.assertEqual([http.shots[i]["fileName"] for i in by_type[IPHONE]], ["01.png", "02.png", "03.png"])
        self.assertEqual({(http.shots[i]["width"], http.shots[i]["height"]) for i in by_type[IPAD]}, {(2064, 2752)})
        writes = [f"{m} {u}" for m, u in http.writes]
        first_reserve = next(i for i, w in enumerate(writes) if w.endswith("/v1/appScreenshots") and w.startswith("POST"))
        last_delete = max(i for i, w in enumerate(writes) if w.startswith("DELETE"))
        self.assertLess(last_delete, first_reserve, "old shots go before new ones are reserved")

    def test_dry_run_reads_only(self):
        http = FakeAsc()
        summary = asc_listing.run(client(http), self.listing(), commit=False)
        self.assertEqual(http.writes, [])
        self.assertFalse(summary["committed"])
        self.assertEqual(summary["screenshots"][IPHONE], {"delete": 2, "upload": 3})

    def test_commit_then_read_back_matches(self):
        http = FakeAsc()
        listing = self.listing()
        asc_listing.run(client(http), listing, commit=True)
        lines, mismatches = asc_listing.read_back(client(http), listing)
        self.assertEqual(mismatches, [])
        self.assertIn(f"screenshots {IPHONE}: 3 [1320x2868, 1320x2868, 1320x2868] states=['COMPLETE']", lines)

    def test_set_version_attach_build_and_submit_with_commit(self):
        http = FakeAsc()
        summary = asc_listing.run(client(http), None, commit=True, set_version="1.4", attach_build="27", do_submit=True)
        self.assertEqual(http.version["versionString"], "1.4")
        self.assertEqual(http.build["id"], "build27")
        sub = http.submissions[summary["reviewSubmission"]]
        self.assertEqual(sub, {"items": ["v1"], "submitted": True})

    def test_submit_refuses_without_an_attached_build(self):
        http = FakeAsc()
        with self.assertRaises(asc_listing.AscError):
            asc_listing.run(client(http), None, commit=True, do_submit=True)
        self.assertEqual(http.submissions, {})

    def test_attach_build_refuses_a_build_that_is_not_valid(self):
        http = FakeAsc()
        http.builds["27"]["attributes"]["processingState"] = "PROCESSING"
        with self.assertRaises(asc_listing.AscError):
            asc_listing.run(client(http), None, commit=True, attach_build="27")
        self.assertIsNone(http.build)

    def test_writes_refuse_without_a_prepare_for_submission_version(self):
        http = FakeAsc()
        http.version["appStoreState"] = "WAITING_FOR_REVIEW"
        with self.assertRaises(asc_listing.AscError):
            asc_listing.run(client(http), self.listing(), commit=True)
        self.assertEqual(http.writes, [])


class AscListingRefusalTest(TmpCase):
    """Every refusal happens before the first HTTP call."""

    def refused(self, needle, **kw):
        listing = self.listing(**kw)
        http = FakeAsc()
        with self.assertRaises(asc_listing.ListingRefused) as ctx:
            asc_listing.run(client(http), listing, commit=True)
        self.assertEqual(http.calls, [], "a refusal must come before any HTTP call")
        self.assertIn(needle, str(ctx.exception))

    def test_failing_checks_make_no_network_call(self):
        self.refused("name", listing=dict(LISTING, name="x" * 31))

    def test_length_refusals(self):
        for field, limit in (("name", 30), ("subtitle", 30), ("promotionalText", 170),
                             ("keywords", 100), ("description", 4000), ("reviewNotes", 4000)):
            self.refused(f"{field} is {limit + 1} characters", listing=dict(LISTING, **{field: "x" * (limit + 1)}))

    def test_lengths_at_the_limit_pass(self):
        at_limit = {f: "x" * n for f, n in asc_listing.LIMITS.items()}
        self.assertEqual(asc_listing.check(self.listing(listing=at_limit)), [])

    def test_required_fields(self):
        for field in ("name", "description", "keywords", "reviewNotes"):
            copy = dict(LISTING)
            del copy[field]
            self.refused(f"{field} is missing", listing=copy)
        self.refused("unknown field 'title'", listing=dict(LISTING, title="Burrow"))

    def test_wrong_pixel_size_is_refused(self):
        self.refused("is 1290x2796; expected 1320x2868", images=dict(IMAGES, **{IPHONE: [(1290, 2796)]}))
        self.refused("expected 2064x2752", images=dict(IMAGES, **{IPAD: [(2048, 2732)]}))

    def test_screenshot_counts_and_types(self):
        self.refused("11 files", images=dict(IMAGES, **{IPHONE: [(1320, 2868)] * 11}))
        self.refused("0 files", images=dict(IMAGES, **{IPAD: []}))
        self.refused(f"{IPAD}: no images", images={IPHONE: [(1320, 2868)]})
        self.refused("not a display type", images=dict(IMAGES, APP_IPHONE_69=[(1320, 2868)]))

    def test_a_file_that_is_not_a_png_is_refused(self):
        root = make_dir(self.fresh())
        with open(os.path.join(root, "images", IPHONE, "01.png"), "wb") as f:
            f.write(b"not a png")
        self.assertTrue(any("not a PNG" in p for p in asc_listing.check(asc_listing.load_listing(root))))

    def test_version_and_build_arguments_are_checked(self):
        self.assertTrue(asc_listing.check(set_version="1.4 beta"))
        self.assertTrue(asc_listing.check(attach_build="27a"))
        self.assertEqual(asc_listing.check(set_version="1.4", attach_build="27"), [])

    def test_submit_without_commit_is_refused_by_run(self):
        http = FakeAsc()
        with self.assertRaises(asc_listing.ListingRefused):
            asc_listing.run(client(http), None, commit=False, do_submit=True)
        self.assertEqual(http.calls, [])


class AscListingCliTest(TmpCase):
    def run_cli(self, http, extra, review_detail=None, **kw):
        out, err = io.StringIO(), io.StringIO()
        listing_dir = make_dir(self.fresh(), **kw)
        argv = ["--listing-dir", listing_dir] + extra
        if review_detail is not None:
            path = os.path.join(self.fresh(), "review.json")
            with open(path, "w") as f:
                json.dump(review_detail, f)
            argv += ["--review-detail", path]
        self.made = []
        original = asc_listing.make_asc

        def fake_make_asc(redact=()):
            self.made.append(True)
            return client(http, redact)

        asc_listing.make_asc = fake_make_asc
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    code = asc_listing.main(argv)
                except SystemExit as e:
                    code = e.code
        finally:
            asc_listing.make_asc = original
        return code, out.getvalue(), err.getvalue()

    def assert_no_secret(self, text):
        for secret in SECRETS:
            self.assertNotIn(secret, text)

    def test_cli_refusal_exits_4_lists_every_problem_and_never_reads_the_key(self):
        http = FakeAsc()
        code, _out, err = self.run_cli(http, ["--commit"], listing=dict(LISTING, name="x" * 31, keywords="k" * 101))
        self.assertEqual(code, 4)
        self.assertEqual(http.calls, [])
        self.assertEqual(self.made, [], "the API key is not read before the checks pass")
        self.assertIn("name is 31", err)
        self.assertIn("keywords is 101", err)

    def test_submit_without_commit_writes_nothing(self):
        http = FakeAsc()
        code, _out, err = self.run_cli(http, ["--submit"])
        self.assertEqual(code, 2)
        self.assertEqual(http.calls, [])
        self.assertIn("refuse without --commit", err)
        for flags in (["--set-version", "1.4"], ["--attach-build", "27"]):
            code, _out, _err = self.run_cli(http, flags)
            self.assertEqual(code, 2)
        self.assertEqual(http.calls, [])

    def test_read_back_mismatch_exits_non_zero(self):
        http = FakeAsc()
        code, out, err = self.run_cli(http, ["--read-back"])
        self.assertEqual(code, 5)
        self.assertIn("name differs", err)
        self.assertIn(f"screenshots {IPHONE}: 2 [1290x2796, 1290x2796]", out)
        self.assertIn(f"{IPHONE}: a shot is not 1320x2868", err)
        self.assertEqual(http.writes, [])

    def test_read_back_matches_after_commit_and_checks_version_and_build(self):
        http = FakeAsc()
        code, _out, err = self.run_cli(http, ["--commit"])
        self.assertEqual(code, 0, err)
        asc_listing.run(client(http), None, commit=True, set_version="1.4", attach_build="27")
        code, out, err = self.run_cli(http, ["--read-back", "--expect-version", "1.4", "--expect-build", "27"])
        self.assertEqual(code, 0, err)
        self.assertIn("appStoreVersion: 1.4 PREPARE_FOR_SUBMISSION", out)
        code, _out, err = self.run_cli(http, ["--read-back", "--expect-build", "28"])
        self.assertEqual(code, 5)
        self.assertIn("build is '27'; expected '28'", err)

    def test_credentials_never_in_stdout_or_stderr(self):
        http = FakeAsc()
        code, out, err = self.run_cli(http, ["--commit"], review_detail=REVIEW_DETAIL)
        self.assertEqual(code, 0, err)
        self.assert_no_secret(out + err)
        self.assertEqual(http.review["attributes"]["demoAccountName"], DEMO_NAME)
        # Even a review note that quotes the password is masked on read-back.
        http.review["attributes"]["notes"] = f"Sign in with {DEMO_NAME} / {DEMO_PASSWORD}"
        code, out, err = self.run_cli(http, ["--read-back"])
        self.assertIn("reviewDetail.demoAccountPassword: set", out)
        self.assertIn("reviewDetail.contactPhone: set", out)
        self.assert_no_secret(out + err)

    def test_an_error_that_echoes_a_credential_is_redacted(self):
        http = FakeAsc(fail_on=r"appStoreReviewDetails", echo_secret_in_error=DEMO_PASSWORD)
        code, out, err = self.run_cli(http, ["--commit"], review_detail=REVIEW_DETAIL)
        self.assertEqual(code, 1)
        self.assertIn("appStoreReviewDetails.create: HTTP 500", err)
        self.assert_no_secret(out + err)

    def test_dry_run_flag_and_default_write_nothing(self):
        for extra in (["--dry-run"], []):
            http = FakeAsc()
            code, out, err = self.run_cli(http, extra, review_detail=REVIEW_DETAIL)
            self.assertEqual(code, 0, err)
            self.assertEqual(http.writes, [])
            self.assertFalse(json.loads(out)["committed"])
            self.assert_no_secret(out + err)

    def test_usage_errors_send_nothing(self):
        http = FakeAsc()
        for extra in (["--commit", "--dry-run"], ["--read-back", "--commit"]):
            code, _out, _err = self.run_cli(http, extra)
            self.assertEqual(code, 2, extra)
        self.assertEqual(http.calls, [])


if __name__ == "__main__":
    unittest.main()
