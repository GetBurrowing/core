import contextlib
import io
import subprocess
import traceback
import unittest
from unittest.mock import patch

import boot_check


class BootCheckTest(unittest.TestCase):
    def test_health_requires_the_built_revision(self):
        self.assertTrue(boot_check.healthy('{"status":"ok","commit":"abc"}', "abc"))
        for body in ('{}', '[]', 'broken', '{"status":"ok","commit":"old"}',
                     '{"status":"unavailable","commit":"abc"}'):
            self.assertFalse(boot_check.healthy(body, "abc"))

    def run_boot(self, running="true", exit_code="0"):
        calls = []

        def fake(*args, **kwargs):
            calls.append(args)
            out = ""
            if args[0] == "inspect":
                out = exit_code if "{{.State.ExitCode}}" in args else running
            if "curl" in args:
                out = '{"status":"ok","commit":"abc"}'
            return subprocess.CompletedProcess(args, 0, out, "")

        with patch.object(boot_check, "docker", side_effect=fake), patch("builtins.print"):
            if exit_code != "0":
                with self.assertRaisesRegex(RuntimeError, "didn't end by itself"):
                    boot_check.boot("registry/image@sha256:abc", "abc")
            elif running == "true":
                boot_check.boot("registry/image@sha256:abc", "abc")
            else:
                with self.assertRaisesRegex(RuntimeError, "exited before"):
                    boot_check.boot("registry/image@sha256:abc", "abc")
        return calls

    def test_stops_the_app_at_last_with_the_grace_period_of_an_install(self):
        calls = self.run_boot()
        stop = next(i for i, call in enumerate(calls) if call[0] == "stop")
        self.assertEqual(calls[stop][:3], ("stop", "--time", "10"))
        self.assertTrue(any("curl" in call for call in calls[:stop]))
        self.assertFalse(any("curl" in call for call in calls[stop:]))

    def test_an_app_that_has_to_be_killed_fails_the_release(self):
        for code in ("137", "1", ""):
            with self.subTest(code=code):
                calls = self.run_boot(exit_code=code)
                self.assertEqual(calls[-2][:2], ("rm", "-fv"))

    def test_real_image_command_and_disposable_database(self):
        calls = self.run_boot()
        app = next(call for call in calls if call[-1] == "registry/image@sha256:abc")
        self.assertIn("FEEDBACK_POLICY=trusted", app)
        self.assertNotIn("eval", app)
        self.assertNotIn("-p", app)
        self.assertEqual(calls[0], ("pull", boot_check.POSTGRES))
        self.assertEqual(calls[1][:3], ("network", "create", "--internal"))
        self.assertEqual(calls[-2][:2], ("rm", "-fv"))
        self.assertEqual(calls[-1][:2], ("network", "rm"))

    def test_early_boot_crash_fails_and_still_removes_every_resource(self):
        calls = self.run_boot(running="false")
        self.assertTrue(any(call[0] == "logs" for call in calls))
        self.assertFalse(any("curl" in call for call in calls))
        self.assertEqual(calls[-2][:2], ("rm", "-fv"))
        self.assertEqual(calls[-1][:2], ("network", "rm"))

    # Mutants: the code isn't checked, or before the app answers -> red.
    def test_a_module_that_cannot_be_loaded_stops_the_release(self):
        calls = self.run_boot()
        check = [i for i, call in enumerate(calls) if call[2:] == boot_check.CHECK_CODE]
        self.assertEqual(len(check), 1)
        self.assertGreater(check[0], max(i for i, call in enumerate(calls) if "curl" in call))

        seen = []

        def fake(*args, **kwargs):
            seen.append(args)
            if args[2:] == boot_check.CHECK_CODE:
                raise boot_check.DockerError("docker exec exited 1: can't be loaded")
            out = '{"status":"ok","commit":"abc"}' if "curl" in args else "true"
            return subprocess.CompletedProcess(args, 0, out, "")

        with patch.object(boot_check, "docker", side_effect=fake), patch("builtins.print"):
            with self.assertRaisesRegex(boot_check.DockerError, "can't be loaded"):
                boot_check.boot("registry/image@sha256:abc", "abc")
        self.assertEqual(seen[-2][:2], ("rm", "-fv"))
        self.assertEqual(seen[-1][:2], ("network", "rm"))

    def test_health_timeout_is_a_failure(self):
        with patch.object(boot_check.time, "monotonic", side_effect=[0, 1, 181]), \
             patch.object(boot_check.time, "sleep"):
            with self.assertRaisesRegex(RuntimeError, "did not become ready"):
                boot_check.wait_for(lambda: False, 180, "release")


# Obviously fake stand-ins for the generated secrets.
SENTINEL_HEX = "S3NTINELSECRETVALUEDONOTPRINT"
SENTINEL_BYTES = b"S3NTINEL-BYTES-DO-NOT-PRINT-000"


def fake_run(handler):
    """Stand in for subprocess.run, honouring check= like the real one."""
    calls = []

    def run(cmd, **kwargs):
        calls.append(cmd)
        code, out, err = handler(cmd)
        if kwargs.get("check") and code != 0:
            raise subprocess.CalledProcessError(code, cmd, out, err)
        return subprocess.CompletedProcess(cmd, code, out, err)

    return run, calls


def rendered(exc):
    return "".join(traceback.format_exception(type(exc), exc, exc.__traceback__))


class DockerFailureOutputTest(unittest.TestCase):
    def setUp(self):
        boot_check._SECRETS.clear()

    def test_failure_prints_docker_stderr_and_names_it_in_the_error(self):
        run, _ = fake_run(lambda cmd: (1, "", "Error response: manifest unknown SENTINEL-ERR\n"))
        out = io.StringIO()
        with patch.object(boot_check.subprocess, "run", side_effect=run), \
             contextlib.redirect_stdout(out):
            with self.assertRaises(boot_check.DockerError) as caught:
                boot_check.docker("pull", "registry/postgres:missing")
        self.assertIn("manifest unknown SENTINEL-ERR", out.getvalue())
        self.assertIn("docker pull failed (exit 1)", out.getvalue())
        self.assertIn("manifest unknown SENTINEL-ERR", str(caught.exception))
        self.assertNotIn("registry/postgres:missing", str(caught.exception))

    def boot_with_failing_database(self):
        def handler(cmd):
            if cmd[1] == "run" and boot_check.POSTGRES in cmd:
                echoed = " ".join(cmd)
                return 125, f"partial {echoed}\n", f"docker: refused {echoed}\n"
            if cmd[1] == "logs":
                return 1, "", f"Error response from daemon: No such container: {cmd[-1]}\n"
            return 0, "", ""

        run, calls = fake_run(handler)
        out = io.StringIO()
        with patch.object(boot_check.secrets, "token_hex", return_value=SENTINEL_HEX), \
             patch.object(boot_check.secrets, "token_bytes", return_value=SENTINEL_BYTES), \
             patch.object(boot_check.subprocess, "run", side_effect=run), \
             contextlib.redirect_stdout(out):
            with self.assertRaises(boot_check.DockerError) as caught:
                boot_check.boot("registry/image@sha256:abc", "abc")
        return out.getvalue(), caught.exception, calls

    def test_generated_secrets_never_reach_output_message_or_traceback(self):
        out, exc, calls = self.boot_with_failing_database()
        db_run = next(cmd for cmd in calls if cmd[1] == "run")
        self.assertIn(f"POSTGRES_PASSWORD={SENTINEL_HEX}", db_run)  # the leak path is live
        self.assertIn("docker run failed (exit 125)", out)
        self.assertIn("docker: refused", out)
        self.assertIn("docker run exited 125", str(exc))
        for text in (out, str(exc), rendered(exc)):
            self.assertNotIn(SENTINEL_HEX, text)
            self.assertNotIn("S3NTINEL-BYTES", text)
        self.assertEqual(boot_check._SECRETS, [])

    def test_non_secret_config_stays_readable(self):
        out, exc, calls = self.boot_with_failing_database()
        db_run = next(cmd for cmd in calls if cmd[1] == "run")
        db = db_run[db_run.index("--name") + 1]
        self.assertTrue(db.startswith("release-boot-") and db.endswith("-db"))
        self.assertIn(db, out)
        self.assertIn(db, str(exc))
        # Swap only the trailing "-db": the random hex in the middle can contain "db" too.
        self.assertIn(db[: -len("-db")] + "-app", out)
        self.assertIn("POSTGRES_DB=release_boot", out)
        self.assertEqual([cmd[1:3] for cmd in calls[-2:]], [["rm", "-fv"], ["network", "rm"]])

    def test_timeout_raises_docker_error_without_argv(self):
        def run(cmd, **kwargs):
            raise subprocess.TimeoutExpired(cmd, 120, output="", stderr="")

        boot_check._SECRETS.append(SENTINEL_HEX)
        out = io.StringIO()
        with patch.object(boot_check.subprocess, "run", side_effect=run), \
             contextlib.redirect_stdout(out):
            with self.assertRaises(boot_check.DockerError) as caught:
                boot_check.docker("run", "-d", "-e", f"POSTGRES_PASSWORD={SENTINEL_HEX}", "img")
        self.assertEqual(str(caught.exception), "docker run timed out after 120s")
        for text in (out.getvalue(), rendered(caught.exception)):
            self.assertNotIn(SENTINEL_HEX, text)
            self.assertNotIn("POSTGRES_PASSWORD", text)

    def test_unchecked_failure_returns_the_result(self):
        run, _ = fake_run(lambda cmd: (1, "", "not ready"))
        with patch.object(boot_check.subprocess, "run", side_effect=run):
            result = boot_check.docker("exec", "db", "pg_isready", check=False)
        self.assertEqual((result.returncode, result.stderr), (1, "not ready"))


class DatabasePullTest(unittest.TestCase):
    def setUp(self):
        boot_check._SECRETS.clear()

    def boot(self, pull_failures):
        pulls = []

        def handler(cmd):
            if cmd[1] == "pull":
                pulls.append(cmd)
                if len(pulls) <= pull_failures:
                    return 1, "", "Error response from daemon: manifest unknown\n"
            if cmd[1] == "inspect":
                return 0, "0\n" if "{{.State.ExitCode}}" in cmd else "true\n", ""
            if "curl" in cmd:
                return 0, '{"status":"ok","commit":"abc"}', ""
            return 0, "", ""

        run, calls = fake_run(handler)
        out = io.StringIO()
        with patch.object(boot_check.subprocess, "run", side_effect=run), \
             patch.object(boot_check.time, "sleep") as sleep, \
             contextlib.redirect_stdout(out):
            if pull_failures >= 2:
                with self.assertRaisesRegex(RuntimeError, "database image pull failed twice"):
                    boot_check.boot("registry/image@sha256:abc", "abc")
            else:
                boot_check.boot("registry/image@sha256:abc", "abc")
        return out.getvalue(), calls, pulls, sleep

    def test_one_failed_pull_is_retried_once_then_boot_proceeds(self):
        out, calls, pulls, sleep = self.boot(pull_failures=1)
        self.assertEqual(len(pulls), 2)
        sleep.assert_called_once_with(5)
        self.assertIn("manifest unknown", out)
        self.assertIn("database image pull failed, retrying once in 5s", out)
        self.assertIn("RELEASE_BOOT_PASS: abc", out)

    def test_second_failed_pull_stops_before_creating_anything(self):
        out, calls, pulls, sleep = self.boot(pull_failures=2)
        self.assertEqual(len(pulls), 2)
        self.assertEqual(sleep.call_count, 1)
        self.assertEqual([cmd[1] for cmd in calls], ["pull", "pull"])

    def test_database_run_never_pulls_on_its_own(self):
        out, calls, pulls, sleep = self.boot(pull_failures=0)
        self.assertEqual(len(pulls), 1)
        sleep.assert_not_called()
        db_run = next(cmd for cmd in calls if cmd[1] == "run" and boot_check.POSTGRES in cmd)
        self.assertEqual(db_run[2:4], ["--pull", "never"])

    def test_pull_and_run_use_the_same_database_image(self):
        with patch.object(boot_check, "POSTGRES", "registry/postgres:other"):
            out, calls, pulls, sleep = self.boot(pull_failures=0)
        db_run = next(cmd for cmd in calls if "POSTGRES_DB=release_boot" in cmd)
        self.assertEqual(pulls, [["docker", "pull", "registry/postgres:other"]])
        self.assertEqual(db_run[-1], "registry/postgres:other")


if __name__ == "__main__":
    unittest.main()
