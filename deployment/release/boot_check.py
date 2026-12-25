#!/usr/bin/env python3
"""Boot a packaged release on an isolated disposable database before tagging it.

Unlike the NIF eval smoke, this runs the image's real migrate-and-start CMD,
with feedback enabled so extension validation exercises the boot-order guard.
A background worker that can't start doesn't end the app and doesn't show in
/health, so the check then asks the running app which of them had to rest.
At the end it stops the container the way a release does: the app has to end by
itself, before the grace period is over.
No customer credentials, host ports or persistent databases are used.
"""

import argparse
import base64
import json
import secrets
import subprocess
import time
import uuid

SECRET_ENV = (
    "DATABASE_URL", "SECRET_KEY_BASE", "VAULT_MASTER_KEY", "ATTACHMENT_SIGNING_KEY",
    "MEETING_GUEST_SIGNING_KEY", "MEETING_CALENDAR_SIGNING_KEY", "OIDC_CLIENT_SECRET",
)
POSTGRES = "ghcr.io/getburrowing/postgres:16-alpine@sha256:0cefaabd882e42bcb2a2f3dc56d3ce4770560ba62fd7f197f1a2e008fd5731ab"


TIMEOUT = 120

# Generated secret values for the boot in progress. Anything printed or raised
# goes through redact() so a failure never echoes them; non-secret config
# (container names, ports, flags) stays readable.
_SECRETS: list[str] = []


def redact(text):
    for value in sorted(_SECRETS, key=len, reverse=True):
        if value:
            text = text.replace(value, "<redacted>")
    return text


class DockerError(RuntimeError):
    """A docker command failed. The message names the subcommand, never the argv."""


def _subcommand(args):
    # The argv carries secrets via -e, so only the docker subcommand is named.
    if len(args) > 1 and args[0] in ("network", "container", "image", "volume"):
        return f"{args[0]} {args[1]}"
    return args[0] if args else ""


def docker(*args, check=True):
    name = _subcommand(args)
    try:
        return subprocess.run(
            ["docker", *args], capture_output=True, text=True, check=check, timeout=TIMEOUT
        )
    except subprocess.CalledProcessError as err:
        stdout, stderr = redact(err.stdout or ""), redact(err.stderr or "")
        print(f"docker {name} failed (exit {err.returncode})")
        if stdout.strip():
            print(stdout.rstrip())
        if stderr.strip():
            print(stderr.rstrip())
        lines = stderr.strip().splitlines()
        detail = f": {lines[-1]}" if lines else ""
        # from None: a chained CalledProcessError would render the argv again.
        raise DockerError(f"docker {name} exited {err.returncode}{detail}") from None
    except subprocess.TimeoutExpired:
        print(f"docker {name} timed out after {TIMEOUT}s")
        # from None: TimeoutExpired.cmd is the full argv.
        raise DockerError(f"docker {name} timed out after {TIMEOUT}s") from None


def pull_database(image=None, delay=5):
    """Pull the database image as its own step, retrying exactly once."""
    # Resolved at call time so the image the run uses is the image pulled.
    image = image or POSTGRES
    try:
        docker("pull", image)
        return
    except DockerError:
        print(f"database image pull failed, retrying once in {delay}s")
    time.sleep(delay)
    try:
        docker("pull", image)
    except DockerError as err:
        raise RuntimeError(f"database image pull failed twice: {err}") from None


def healthy(text, revision):
    try:
        body = json.loads(text)
        return body.get("status") == "ok" and body.get("commit") == revision
    except (ValueError, AttributeError):
        return False


# Long enough for a worker that starts, fails and rests again and again.
SETTLE = 120
RESTING = "WORKERS_RESTING="
ASK_RESTING = (
    f'IO.puts("{RESTING}" <> inspect(Enum.map('
    "Platform.BackgroundWorkers.resting(), & &1.id), limit: :infinity))"
)


def require_running_workers(app):
    """Fail the release when a background worker rests, or can't be asked about."""
    reply = docker("exec", app, "/app/bin/platform", "rpc", ASK_RESTING, check=False)
    for line in reply.stdout.splitlines():
        if line.startswith(RESTING):
            resting = line[len(RESTING):].strip()
            if resting != "[]":
                raise RuntimeError(f"background workers can't run: {resting}")
            return
    raise RuntimeError(f"the app didn't say which background workers rest (exit {reply.returncode})")


# Docker's default grace period, which every install that already runs has.
GRACE = 10


def require_clean_stop(app):
    """Fail the release when a stop ends in a kill: the signal must reach the app."""
    docker("stop", "--time", str(GRACE), app)
    code = docker("inspect", "--format", "{{.State.ExitCode}}", app).stdout.strip()
    if code != "0":
        raise RuntimeError(f"the app didn't end by itself when it was stopped (exit {code})")


def wait_for(check, seconds, label):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(2)
    raise RuntimeError(f"{label} did not become ready within {seconds}s")


def boot(image, revision):
    suffix = uuid.uuid4().hex[:12]
    network, db, app = (f"release-boot-{suffix}-{kind}" for kind in ("net", "db", "app"))
    password = secrets.token_hex(24)
    env = {
        "DATABASE_URL": f"ecto://postgres:{password}@{db}:5432/release_boot",
        "SECRET_KEY_BASE": secrets.token_hex(64),
        "VAULT_MASTER_KEY": base64.b64encode(secrets.token_bytes(32)).decode(),
        "ATTACHMENT_SIGNING_KEY": secrets.token_hex(48),
        "MEETING_GUEST_SIGNING_KEY": secrets.token_hex(48),
        "MEETING_CALENDAR_SIGNING_KEY": secrets.token_hex(48),
        "OIDC_ISSUER": "https://auth.example.invalid",
        "OIDC_CLIENT_ID": "release-boot",
        "OIDC_CLIENT_SECRET": secrets.token_hex(24),
        "APP_URL": "https://release.example.invalid",
        "PHX_HOST": "release.example.invalid",
        "PHX_SERVER": "true",
        "PORT": "4000",
        "FEEDBACK_POLICY": "trusted",
    }
    # Pull first: a registry failure then names itself and leaves nothing to clean up.
    pull_database()
    _SECRETS.extend([password, *(env[key] for key in SECRET_ENV)])
    try:
        docker("network", "create", "--internal", network)
        docker(
            "run", "--pull", "never", "-d", "--name", db, "--network", network,
            "-e", f"POSTGRES_PASSWORD={password}", "-e", "POSTGRES_DB=release_boot", POSTGRES,
        )
        wait_for(
            lambda: docker("exec", db, "pg_isready", "-U", "postgres", check=False).returncode == 0,
            60, "database",
        )
        args = ["run", "-d", "--name", app, "--network", network]
        for key, value in env.items():
            args.extend(["-e", f"{key}={value}"])
        # No command override: test the shipped migration and application boot.
        docker(*args, image)

        def ready():
            running = docker("inspect", "--format", "{{.State.Running}}", app).stdout.strip()
            if running != "true":
                raise RuntimeError("release exited before reaching /health")
            reply = docker(
                "exec", app, "curl", "-fsS", "--max-time", "3",
                "http://127.0.0.1:4000/health", check=False,
            )
            return reply.returncode == 0 and healthy(reply.stdout, revision)

        wait_for(ready, 180, "release HTTP health with expected revision")
        time.sleep(SETTLE)
        require_running_workers(app)
        require_clean_stop(app)
        print(
            f"RELEASE_BOOT_PASS: {revision}; fresh database; feedback enabled; "
            "no worker rests; stops by itself"
        )
    except Exception:
        # The generated values are not useful credentials, but redact them anyway.
        logs = docker("logs", "--tail", "100", app, check=False)
        print(redact(logs.stdout + logs.stderr))
        raise
    finally:
        try:
            docker("rm", "-fv", app, db, check=False)
            docker("network", "rm", network, check=False)
        finally:
            _SECRETS.clear()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image")
    parser.add_argument("revision")
    args = parser.parse_args()
    boot(args.image, args.revision)
