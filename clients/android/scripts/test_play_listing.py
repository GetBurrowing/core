#!/usr/bin/env python3
"""Unit tests for play_listing.py with the HTTP layer mocked.

    python3 -m unittest scripts/test_play_listing.py   (from clients/android)
"""

import contextlib
import io
import json
import os
import struct
import sys
import tempfile
import unittest
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import play_listing  # noqa: E402
import play_upload  # noqa: E402

SECRET_KEY = "-----BEGIN PRIVATE KEY-----\nFAKEKEYMATERIAL\n-----END PRIVATE KEY-----\n"
ACCOUNT = {
    "client_email": "listing-test@example.iam.gserviceaccount.com",
    "private_key": SECRET_KEY,
    "token_uri": "https://oauth2.example/token",
}
ACCESS = "ya29.ACCESS-TOKEN-NEVER-PRINTED"
SECRETS = (ACCESS, "FAKEKEYMATERIAL", "BEGIN PRIVATE KEY", "signature-over")


def fake_signer(_pem, message):
    return b"signature-over-" + message[:8]


def png(width, height):
    """A PNG signature and IHDR chunk of the given size (all play_listing reads)."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    chunk = struct.pack(">I", len(ihdr)) + b"IHDR" + ihdr + struct.pack(">I", zlib.crc32(b"IHDR" + ihdr))
    return b"\x89PNG\r\n\x1a\n" + chunk


LISTING = {
    "title": "Burrow",
    "shortDescription": "Chat, calls and tasks with your team and its AI agents.",
    "fullDescription": "Chat, calls and tasks with your team and its AI agents.\n\nMore here.",
    "captions": ["Your team, plus agents", "Review what agents did", "Talk to an agent", "Your day, calls included"],
}
DETAILS = {"contactEmail": "support@example.com", "contactWebsite": "https://example.com"}
IMAGES = {
    "icon": [(512, 512)],
    "featureGraphic": [(1024, 500)],
    "phoneScreenshots": [(1080, 1920)] * 4,
    "tenInchScreenshots": [(1600, 2560)] * 2,
}


def make_dir(root, listing=None, details=None, images=None):
    with open(os.path.join(root, "listing.json"), "w") as f:
        json.dump(LISTING if listing is None else listing, f)
    with open(os.path.join(root, "details.json"), "w") as f:
        json.dump(DETAILS if details is None else details, f)
    for kind, sizes in (IMAGES if images is None else images).items():
        os.makedirs(os.path.join(root, "images", kind), exist_ok=True)
        for i, (w, h) in enumerate(sizes):
            with open(os.path.join(root, "images", kind, f"{i + 1:02d}.png"), "wb") as f:
                f.write(png(w, h))
    return root


class FakeHttp:
    def __init__(self, fail_on=None, data_safety=(200, {})):
        self.calls = []
        self.fail_on = fail_on
        self.data_safety = data_safety
        self.edits = 0
        self.deleted_edits = []
        self.bodies = {}

    def __call__(self, method, url, headers, body):
        self.calls.append((method, url, headers.get("Content-Type")))
        if url == ACCOUNT["token_uri"]:
            return 200, {"access_token": ACCESS}
        assert headers.get("Authorization") == "Bearer " + ACCESS
        step = classify(method, url)
        if self.fail_on == step:
            return 500, {"error": {"code": 500, "message": "backend error"}}
        if step == "insert":
            self.edits += 1
            return 200, {"id": f"edit{self.edits}"}
        if step == "dataSafety":
            return self.data_safety
        if step in ("listing", "details"):
            self.bodies[step] = json.loads(body)
        if step == "delete":
            self.deleted_edits.append(url.rsplit("/", 1)[1])
            return 204, {}
        return 200, {}


def classify(method, url):
    if url == ACCOUNT["token_uri"]:
        return "token"
    if url.endswith("/dataSafety"):
        return "dataSafety"
    if method == "POST" and url.endswith("/edits"):
        return "insert"
    if "uploadType=media" in url:
        return "upload:" + url.split("?")[0].rsplit("/", 1)[1]
    if method == "DELETE" and "/listings/" in url:
        return "deleteall:" + url.rsplit("/", 1)[1]
    if method == "PUT" and "/listings/" in url:
        return "listing"
    if url.endswith("/details"):
        return "details"
    if url.endswith(":validate"):
        return "validate"
    if url.endswith(":commit"):
        return "commit"
    if method == "DELETE":
        return "delete"
    return f"? {method} {url}"


def steps(http):
    return [classify(m, u) for m, u, _ct in http.calls]


def play(http):
    return play_upload.Play(ACCOUNT, "com.koboai.burrow", http=http, clock=lambda: 1_800_000_000, signer=fake_signer, log=lambda m: None)


class PlayListingFlowTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def listing(self, **kw):
        return play_listing.load_listing(make_dir(self.tmp.name, **kw))

    def test_dry_run_writes_everything_validates_and_deletes_never_commits(self):
        http = FakeHttp()
        summary = play_listing.run(play(http), self.listing(), dry_run=True, data_safety=b"csv")
        got = steps(http)
        self.assertEqual(got[:3], ["token", "insert", "listing"])
        self.assertEqual(got[-3:], ["details", "validate", "delete"])
        self.assertNotIn("commit", got)
        self.assertNotIn("dataSafety", got)
        self.assertEqual(http.deleted_edits, ["edit1"])
        self.assertFalse(summary["committed"])

    def test_commit_replaces_each_image_type_then_commits(self):
        http = FakeHttp()
        summary = play_listing.run(play(http), self.listing(), dry_run=False)
        got = steps(http)
        for kind in ("icon", "featureGraphic", "phoneScreenshots", "tenInchScreenshots"):
            first_upload = got.index("upload:" + kind)
            self.assertLess(got.index("deleteall:" + kind), first_upload, kind)
        self.assertEqual(got.count("upload:phoneScreenshots"), 4)
        self.assertEqual(got[-2:], ["validate", "commit"])
        self.assertNotIn("delete", got)
        self.assertTrue(summary["committed"])
        self.assertEqual(
            http.bodies["listing"],
            {
                "language": "en-US",
                "title": LISTING["title"],
                "shortDescription": LISTING["shortDescription"],
                "fullDescription": LISTING["fullDescription"],
            },
        )
        self.assertEqual(http.bodies["details"], DETAILS)
        uploads = [ct for m, u, ct in http.calls if "uploadType=media" in u]
        self.assertEqual(set(uploads), {"image/png"})
        # Phone shots go up in file order.
        phone = [u for _m, u, _ct in http.calls if "/phoneScreenshots?" in u]
        self.assertEqual(len(phone), 4)

    def test_a_failure_mid_flow_deletes_the_edit(self):
        http = FakeHttp(fail_on="upload:featureGraphic")
        with self.assertRaises(play_upload.PlayError) as ctx:
            play_listing.run(play(http), self.listing(), dry_run=False)
        self.assertEqual(ctx.exception.status, 500)
        self.assertEqual(steps(http)[-1], "delete")
        self.assertNotIn("commit", steps(http))

    def test_data_safety_is_sent_after_the_commit_when_play_accepts_it(self):
        http = FakeHttp()
        summary = play_listing.run(play(http), self.listing(), dry_run=False, data_safety=b"Question,Answer\n")
        self.assertEqual(steps(http)[-2:], ["commit", "dataSafety"])
        self.assertEqual(summary["dataSafety"], "submitted")

    def test_data_safety_refused_for_the_service_account_goes_to_the_console(self):
        http = FakeHttp(data_safety=(403, {"error": {"code": 403, "message": "The caller does not have permission"}}))
        summary = play_listing.run(play(http), self.listing(), dry_run=False, data_safety=b"csv")
        self.assertTrue(summary["committed"])
        self.assertIn("Play Console", summary["dataSafety"])
        self.assertIn("403", summary["dataSafety"])


class PlayListingRefusalTest(unittest.TestCase):
    """Every refusal happens before edits.insert: no HTTP call at all."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def fresh(self):
        return tempfile.mkdtemp(dir=self.tmp.name)

    def refused(self, needle, **kw):
        listing = play_listing.load_listing(make_dir(self.fresh(), **kw))
        http = FakeHttp()
        with self.assertRaises(play_listing.ListingRefused) as ctx:
            play_listing.run(play(http), listing, dry_run=True)
        self.assertEqual(http.calls, [], "a refusal must come before any HTTP call")
        self.assertIn(needle, str(ctx.exception))
        return ctx.exception

    def with_listing(self, **fields):
        return dict(LISTING, **fields)

    def test_a_short_description_over_80_characters_is_refused_before_edits_insert(self):
        self.refused("shortDescription", listing=self.with_listing(shortDescription="x" * 81))

    def test_title_over_30_and_full_description_over_4000_are_refused(self):
        self.refused("title", listing=self.with_listing(title="x" * 31))
        self.refused("fullDescription", listing=self.with_listing(fullDescription="x" * 4001))
        self.refused("shortDescription", listing=self.with_listing(shortDescription=""))

    def test_lengths_at_the_limit_pass(self):
        listing = play_listing.load_listing(
            make_dir(
                self.fresh(),
                listing=self.with_listing(title="x" * 30, shortDescription="x" * 80, fullDescription="x" * 4000),
            )
        )
        self.assertEqual(play_listing.check(listing), [])

    def test_banned_words_are_refused_in_copy_and_captions(self):
        for word in ("#1", "Best", "free", "Download now", "NEW", "Top", "discounted", "sale", "million downloads", "Try now"):
            self.refused("banned", listing=self.with_listing(shortDescription=f"The {word} team chat"))
            self.refused("banned", listing=self.with_listing(captions=[f"{word} agents"]))

    def test_a_banned_word_inside_another_word_is_not_refused(self):
        listing = play_listing.load_listing(
            make_dir(self.fresh(), listing=self.with_listing(fullDescription="News, renewals and freedom, bestowed; topics, wholesale."))
        )
        self.assertEqual(play_listing.check(listing), [])

    def test_image_sizes_are_exact(self):
        self.refused("featureGraphic", images=dict(IMAGES, featureGraphic=[(1024, 501)]))
        self.refused("icon", images=dict(IMAGES, icon=[(511, 512)]))
        self.refused("phoneScreenshots", images=dict(IMAGES, phoneScreenshots=[(1080, 1921)] * 4))

    def test_image_counts(self):
        self.refused("phoneScreenshots", images=dict(IMAGES, phoneScreenshots=[(1080, 1920)]))
        self.refused("phoneScreenshots", images=dict(IMAGES, phoneScreenshots=[(1080, 1920)] * 9))
        self.refused("tenInchScreenshots", images=dict(IMAGES, tenInchScreenshots=[(1600, 2560)]))
        self.refused("icon", images=dict(IMAGES, icon=[(512, 512)] * 2))
        no_graphic = dict(IMAGES)
        del no_graphic["featureGraphic"]
        self.refused("featureGraphic", images=no_graphic)

    def test_a_file_that_is_not_a_png_is_refused(self):
        root = make_dir(self.fresh())
        with open(os.path.join(root, "images", "icon", "01.png"), "wb") as f:
            f.write(b"not a png")
        listing = play_listing.load_listing(root)
        self.assertTrue(any("icon" in p and "PNG" in p for p in play_listing.check(listing)))

    def test_details_need_an_email_and_an_https_website(self):
        self.refused("contactEmail", details={"contactEmail": "nobody", "contactWebsite": "https://example.com"})
        self.refused("contactWebsite", details={"contactEmail": "a@example.com", "contactWebsite": "http://example.com"})


class PlayListingCliTest(unittest.TestCase):
    def run_cli(self, http, extra, **kw):
        out, err = io.StringIO(), io.StringIO()
        original = play_listing.make_play
        with tempfile.TemporaryDirectory() as d:
            key = os.path.join(d, "key.json")
            with open(key, "w") as f:
                json.dump(ACCOUNT, f)
            listing_dir = os.path.join(d, "listing")
            os.makedirs(listing_dir)
            make_dir(listing_dir, **kw)
            try:
                play_listing.make_play = lambda account, package, h=http: play_upload.Play(
                    account, package, http=h, signer=fake_signer
                )
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    try:
                        code = play_listing.main(["--key", key, "--listing-dir", listing_dir] + extra)
                    except SystemExit as e:
                        code = e.code
            finally:
                play_listing.make_play = original
        return code, out.getvalue(), err.getvalue()

    def test_cli_dry_run_prints_a_summary_and_no_secret(self):
        http = FakeHttp()
        code, out, err = self.run_cli(http, ["--dry-run"])
        self.assertEqual(code, 0, err)
        self.assertFalse(json.loads(out)["committed"])
        for secret in SECRETS:
            self.assertNotIn(secret, out + err)

    def test_cli_refusal_exits_4_with_every_problem_and_no_http(self):
        http = FakeHttp()
        code, out, err = self.run_cli(http, [], listing=dict(LISTING, title="x" * 31, shortDescription="best " * 20))
        self.assertEqual(code, 4)
        self.assertEqual(http.calls, [])
        self.assertIn("title", err)
        self.assertIn("shortDescription", err)

    def test_cli_play_error_is_status_and_message_only(self):
        http = FakeHttp(fail_on="commit")
        code, out, err = self.run_cli(http, [])
        self.assertEqual(code, 1)
        self.assertIn("edits.commit: HTTP 500: backend error", err)
        for secret in SECRETS:
            self.assertNotIn(secret, out + err)


if __name__ == "__main__":
    unittest.main()
