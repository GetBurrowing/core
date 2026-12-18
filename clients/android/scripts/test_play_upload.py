#!/usr/bin/env python3
"""Unit tests for play_upload.py with the HTTP layer mocked.

    python3 -m unittest scripts/test_play_upload.py   (from clients/android)
"""

import contextlib
import io
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import play_upload  # noqa: E402

SECRET_KEY = "-----BEGIN PRIVATE KEY-----\nFAKEKEYMATERIAL\n-----END PRIVATE KEY-----\n"
ACCOUNT = {
    "client_email": "burrow-play-upload@example.iam.gserviceaccount.com",
    "private_key": SECRET_KEY,
    "token_uri": "https://oauth2.example/token",
}
ACCESS = "ya29.ACCESS-TOKEN-NEVER-PRINTED"


def fake_signer(_pem, message):
    return b"signature-over-" + message[:8]


class FakeHttp:
    """Answers the Play API; `commit_errors` are returned by commit in order."""

    def __init__(self, commit_errors=(), version_code=7, get_error=None):
        self.calls = []
        self.get_error = get_error
        self.commit_errors = list(commit_errors)
        self.version_code = version_code
        self.edits = 0
        self.deleted = []
        self.track_bodies = []
        self.track_list = [
            {"track": "production", "releases": []},
            {"track": "alpha", "releases": []},
            {"track": "internal", "releases": [{"status": "completed", "versionCodes": ["12"], "name": "1.0"}]},
        ]

    def __call__(self, method, url, headers, body):
        self.calls.append((method, url))
        if url == ACCOUNT["token_uri"]:
            return 200, {"access_token": ACCESS, "expires_in": 3600}
        assert headers.get("Authorization") == "Bearer " + ACCESS
        if method == "POST" and url.endswith("/edits"):
            self.edits += 1
            return 200, {"id": f"edit{self.edits}"}
        if "/bundles?uploadType=media" in url:
            return 200, {"versionCode": self.version_code}
        if method == "PUT" and "/tracks/" in url:
            self.track_bodies.append(json.loads(body))
            return 200, json.loads(body)
        if url.endswith(":validate"):
            return 200, {}
        if url.endswith(":commit"):
            if self.commit_errors:
                status, message = self.commit_errors.pop(0)
                return status, {"error": {"code": status, "message": message}}
            return 200, {}
        if method == "DELETE":
            self.deleted.append(url.rsplit("/", 1)[1])
            return 204, {}
        if method == "GET" and url.endswith("/tracks"):
            return 200, {"kind": "androidpublisher#tracksListResponse", "tracks": self.track_list}
        if method == "GET" and "/tracks/" in url:
            if self.get_error:
                status, message = self.get_error
                return status, {"error": {"code": status, "message": message}}
            status = self.track_bodies[-1]["releases"][0]["status"] if self.track_bodies else "completed"
            return 200, {"track": "internal", "releases": [{"status": status, "versionCodes": [str(self.version_code)]}]}
        raise AssertionError(f"unexpected call {method} {url}")


def steps(http):
    out = []
    for method, url in http.calls:
        if url == ACCOUNT["token_uri"]:
            out.append("token")
        elif url.endswith("/edits") and method == "POST":
            out.append("insert")
        elif "/bundles" in url:
            out.append("upload")
        elif method == "PUT":
            out.append("track")
        elif url.endswith(":validate"):
            out.append("validate")
        elif url.endswith(":commit"):
            out.append("commit")
        elif method == "DELETE":
            out.append("delete")
        elif method == "GET" and url.endswith("/tracks"):
            out.append("list")
        elif method == "GET":
            out.append("get")
    return out


class PlayUploadTest(unittest.TestCase):
    def play(self, http, logs):
        return play_upload.Play(ACCOUNT, "com.koboai.burrow", http=http, clock=lambda: 1_800_000_000, signer=fake_signer, log=logs.append)

    def test_edit_flow_order_and_track_body(self):
        http, logs = FakeHttp(), []
        summary = play_upload.run(self.play(http, logs), b"AAB", "internal", "Notes", dry_run=False)
        self.assertEqual(steps(http), ["token", "insert", "upload", "track", "commit", "insert", "get", "delete"])
        self.assertEqual(summary["status"], "completed")
        self.assertEqual(summary["versionCode"], 7)
        self.assertEqual(
            http.track_bodies[0],
            {"track": "internal", "releases": [{"versionCodes": ["7"], "status": "completed", "releaseNotes": [{"language": "en-US", "text": "Notes"}]}]},
        )
        self.assertTrue(all("com.koboai.burrow" in url for _m, url in http.calls[1:]))

    def test_draft_app_falls_back_to_a_draft_release(self):
        http, logs = FakeHttp(commit_errors=[(400, "Only releases with status draft may be created on draft app.")]), []
        summary = play_upload.run(self.play(http, logs), b"AAB", "internal", "", dry_run=False)
        self.assertEqual(summary["status"], "draft")
        self.assertIn("Play Console", summary["action"])
        self.assertEqual([b["releases"][0]["status"] for b in http.track_bodies], ["completed", "draft"])
        self.assertEqual(steps(http).count("commit"), 2)

    def test_draft_action_names_the_console_page_of_the_track(self):
        for track, page in (("internal", "Testing > Internal testing"), ("alpha", "Testing > Closed testing")):
            http, logs = FakeHttp(commit_errors=[(400, "Only releases with status draft may be created on draft app.")]), []
            summary = play_upload.run(self.play(http, logs), b"AAB", track, "", dry_run=False)
            self.assertEqual(summary["status"], "draft")
            self.assertIn(f"({page})", summary["action"])
        self.assertNotIn("Internal testing", play_upload.console_path("alpha"))

    def test_dry_run_validates_and_deletes_the_edit_never_commits(self):
        http, logs = FakeHttp(), []
        summary = play_upload.run(self.play(http, logs), b"AAB", "internal", "", dry_run=True)
        self.assertEqual(steps(http), ["token", "insert", "upload", "track", "validate", "delete"])
        self.assertNotIn("commit", steps(http))
        self.assertEqual(http.deleted, ["edit1"])
        self.assertFalse(summary["committed"])

    def test_another_commit_error_fails_and_the_edit_is_deleted(self):
        http, logs = FakeHttp(commit_errors=[(403, "The caller does not have permission")]), []
        with self.assertRaises(play_upload.PlayError) as ctx:
            play_upload.run(self.play(http, logs), b"AAB", "internal", "", dry_run=False)
        self.assertEqual(ctx.exception.status, 403)
        self.assertEqual(http.deleted, ["edit1"])

    def test_the_jwt_claims_and_that_no_secret_is_printed(self):
        jwt = play_upload.make_jwt(ACCOUNT, 1_800_000_000, fake_signer)
        claims = json.loads(play_upload.base64.urlsafe_b64decode(jwt.split(".")[1] + "=="))
        self.assertEqual(claims["iss"], ACCOUNT["client_email"])
        self.assertEqual(claims["aud"], ACCOUNT["token_uri"])
        self.assertEqual(claims["scope"], play_upload.SCOPE)
        self.assertEqual(claims["exp"] - claims["iat"], 3600)

        # The whole CLI, stdout and stderr captured, on success and failure.
        with tempfile.TemporaryDirectory() as d:
            key = os.path.join(d, "key.json")
            aab = os.path.join(d, "a.aab")
            with open(key, "w") as f:
                json.dump(ACCOUNT, f)
            with open(aab, "wb") as f:
                f.write(b"AAB")
            for http in (FakeHttp(), FakeHttp(commit_errors=[(403, "denied")])):
                out, err = io.StringIO(), io.StringIO()
                original = play_upload.make_play
                try:
                    play_upload.make_play = lambda account, package, h=http: play_upload.Play(
                        account, package, http=h, signer=fake_signer
                    )
                    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                        play_upload.main(["--key", key, "--aab", aab])
                finally:
                    play_upload.make_play = original
                printed = out.getvalue() + err.getvalue()
                self.assertTrue(printed)
                for secret in (ACCESS, "FAKEKEYMATERIAL", "BEGIN PRIVATE KEY", "signature-over"):
                    self.assertNotIn(secret, printed)

    def test_release_notes_take_the_top_section_capped(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "WHATSNEW.md")
            with open(path, "w") as f:
                f.write("# Title\n\nintro\n\n## v1.0\nFirst build.\n" + "x" * 600 + "\n\n## v0.9\nOld\n")
            notes = play_upload.release_notes(path)
        self.assertTrue(notes.startswith("First build."))
        self.assertNotIn("Old", notes)
        self.assertEqual(len(notes), play_upload.NOTES_LIMIT)

SECRETS = (ACCESS, "FAKEKEYMATERIAL", "BEGIN PRIVATE KEY", "signature-over")


def run_cli(http, argv):
    """main(argv) against `http`: (exit code, stdout, stderr). A key file is made and passed."""
    out, err = io.StringIO(), io.StringIO()
    original = play_upload.make_play
    with tempfile.TemporaryDirectory() as d:
        key = os.path.join(d, "key.json")
        with open(key, "w") as f:
            json.dump(ACCOUNT, f)
        aab = os.path.join(d, "a.aab")
        with open(aab, "wb") as f:
            f.write(b"AAB")
        argv = [aab if a == "AAB_PATH" else a for a in argv]
        try:
            play_upload.make_play = lambda account, package, h=http: play_upload.Play(account, package, http=h, signer=fake_signer)
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    code = play_upload.main(["--key", key] + argv)
                except SystemExit as e:
                    code = e.code
        finally:
            play_upload.make_play = original
    return code, out.getvalue(), err.getvalue()


class ReadTrackTest(unittest.TestCase):
    def assert_no_secret(self, printed):
        for secret in SECRETS:
            self.assertNotIn(secret, printed)

    def test_read_track_reads_in_a_fresh_edit_and_deletes_it_never_uploads(self):
        http = FakeHttp()
        code, out, err = run_cli(http, ["--read-track", "--track", "internal"])
        self.assertEqual(code, 0, err)
        self.assertEqual(steps(http), ["token", "insert", "get", "delete"])
        self.assertNotIn("upload", steps(http))
        self.assertNotIn("commit", steps(http))
        self.assertEqual(http.deleted, ["edit1"])
        self.assert_no_secret(out + err)

    def test_read_track_prints_one_json_line_of_releases(self):
        http = FakeHttp(version_code=42)
        code, out, err = run_cli(http, ["--read-track", "--track", "internal"])
        self.assertEqual(code, 0, err)
        lines = out.strip().splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(
            json.loads(lines[0]),
            {"track": "internal", "releases": [{"status": "completed", "versionCodes": ["42"]}]},
        )
        self.assert_no_secret(out + err)

    def test_read_track_play_error_exits_1_and_the_edit_is_still_deleted(self):
        http = FakeHttp(get_error=(500, "backend error"))
        code, out, err = run_cli(http, ["--read-track", "--track", "internal"])
        self.assertEqual(code, 1)
        self.assertEqual(steps(http), ["token", "insert", "get", "delete"])
        self.assertEqual(http.deleted, ["edit1"])
        self.assertEqual(out, "")
        self.assertIn("edits.tracks.get: HTTP 500: backend error", err)
        self.assert_no_secret(out + err)

    def test_read_track_with_aab_is_refused_with_exit_2(self):
        http = FakeHttp()
        code, out, err = run_cli(http, ["--read-track", "--aab", "AAB_PATH"])
        self.assertEqual(code, 2)
        self.assertEqual(http.calls, [])
        self.assertNotIn("unrecognized", err)
        self.assertIn("--read-track", err)
        self.assertIn("--aab", err)
        self.assert_no_secret(out + err)

    def test_aab_is_still_required_without_read_track(self):
        http = FakeHttp()
        code, _out, err = run_cli(http, [])
        self.assertEqual(code, 2)
        self.assertEqual(http.calls, [])
        self.assertIn("--aab", err)

    def test_release_shaping_is_one_helper_shared_with_run(self):
        state = {"track": "internal", "releases": [{"status": "draft", "versionCodes": ["9"], "releaseNotes": []}, {"status": "completed"}]}
        self.assertEqual(
            play_upload.shape_releases(state),
            [{"status": "draft", "versionCodes": ["9"]}, {"status": "completed", "versionCodes": []}],
        )


class ListTracksTest(unittest.TestCase):
    def test_list_tracks_reads_every_track_in_an_edit_it_deletes(self):
        http = FakeHttp()
        code, out, err = run_cli(http, ["--list-tracks"])
        self.assertEqual(code, 0, err)
        self.assertEqual(steps(http), ["token", "insert", "list", "delete"])
        self.assertEqual(http.deleted, ["edit1"])
        for forbidden in ("upload", "track", "commit", "validate"):
            self.assertNotIn(forbidden, steps(http))
        lines = [json.loads(line) for line in out.strip().splitlines()]
        self.assertEqual(
            lines,
            [
                {"track": "production", "releases": []},
                {"track": "alpha", "releases": []},
                {"track": "internal", "releases": [{"status": "completed", "versionCodes": ["12"]}]},
            ],
        )
        for secret in SECRETS:
            self.assertNotIn(secret, out + err)

    def test_list_tracks_takes_no_aab(self):
        http = FakeHttp()
        code, _out, err = run_cli(http, ["--list-tracks", "--aab", "AAB_PATH"])
        self.assertEqual(code, 2)
        self.assertEqual(http.calls, [])
        self.assertNotIn("unrecognized", err)
        self.assertIn("--list-tracks", err)


class PromoteTest(unittest.TestCase):
    def test_promote_to_alpha_never_uploads_updates_commits_and_reads_back(self):
        http = FakeHttp(version_code=13)
        code, out, err = run_cli(http, ["--promote", "--version-code", "13", "--track", "alpha", "--status", "completed"])
        self.assertEqual(code, 0, err)
        self.assertEqual(steps(http), ["token", "insert", "track", "commit", "insert", "get", "delete"])
        self.assertNotIn("upload", steps(http))
        self.assertEqual(http.track_bodies[0], {"track": "alpha", "releases": [{"versionCodes": ["13"], "status": "completed"}]})
        self.assertTrue(any(url.endswith("/tracks/alpha") for _m, url in http.calls))
        summary = json.loads(out)
        self.assertEqual(summary["track"], "alpha")
        self.assertTrue(summary["committed"])

    def test_production_promote_without_the_access_flag_refuses_before_any_http_call(self):
        http = FakeHttp()
        code, out, err = run_cli(
            http, ["--promote", "--version-code", "13", "--track", "production", "--status", "completed", "--commit"]
        )
        self.assertEqual(code, 2)
        self.assertEqual(http.calls, [])
        self.assertIn("--production-access-confirmed", err)

    def test_production_promote_is_a_dry_run_without_commit(self):
        http = FakeHttp()
        code, out, err = run_cli(
            http,
            ["--promote", "--version-code", "13", "--track", "production", "--status", "completed", "--production-access-confirmed"],
        )
        self.assertEqual(code, 0, err)
        self.assertEqual(steps(http), ["token", "insert", "track", "validate", "delete"])
        self.assertNotIn("commit", steps(http))
        self.assertFalse(json.loads(out)["committed"])

    def test_production_staged_rollout_commits_with_its_fraction(self):
        http = FakeHttp()
        code, out, err = run_cli(
            http,
            [
                "--promote", "--version-code", "13", "--track", "production", "--status", "inProgress",
                "--user-fraction", "0.2", "--production-access-confirmed", "--commit",
            ],
        )
        self.assertEqual(code, 0, err)
        self.assertIn("commit", steps(http))
        self.assertEqual(
            http.track_bodies[0],
            {"track": "production", "releases": [{"versionCodes": ["13"], "status": "inProgress", "userFraction": 0.2}]},
        )

    def test_promote_refuses_bad_shapes_before_any_http_call(self):
        cases = [
            ["--promote", "--version-code", "13", "--track", "internal", "--status", "completed"],
            ["--promote", "--version-code", "13", "--track", "beta", "--status", "completed"],
            ["--promote", "--track", "alpha", "--status", "completed"],
            ["--promote", "--version-code", "13", "--track", "alpha", "--status", "inProgress"],
            ["--promote", "--version-code", "13", "--track", "alpha", "--status", "inProgress", "--user-fraction", "1.5"],
            ["--promote", "--version-code", "13", "--track", "alpha", "--status", "completed", "--user-fraction", "0.2"],
            ["--promote", "--version-code", "13", "--track", "alpha", "--status", "completed", "--aab", "AAB_PATH"],
        ]
        for argv in cases:
            http = FakeHttp()
            code, _out, err = run_cli(http, argv)
            self.assertEqual(code, 2, argv)
            self.assertEqual(http.calls, [], argv)
            self.assertNotIn("unrecognized", err, argv)

    def test_a_refused_promote_deletes_its_edit_and_prints_status_and_message_only(self):
        http = FakeHttp(commit_errors=[(403, "The caller does not have permission")])
        code, out, err = run_cli(http, ["--promote", "--version-code", "13", "--track", "alpha", "--status", "completed"])
        self.assertEqual(code, 1)
        self.assertEqual(http.deleted, ["edit1"])
        self.assertIn("edits.commit: HTTP 403: The caller does not have permission", err)
        for secret in SECRETS:
            self.assertNotIn(secret, out + err)


if __name__ == "__main__":
    unittest.main()
