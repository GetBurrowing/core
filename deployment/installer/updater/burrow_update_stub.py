#!/usr/bin/env python3
"""burrow-update stub (stdlib only): installs the full updater, then runs it.

A render that keeps its host scripts in user-data (a self-hosted render, or
one whose images are preloaded) writes this stub to /opt/burrow/bin/burrow-update
in place of the full updater, which alone would take a large share of the
64 KiB user-data cap. The render fills in SOURCE_URL (the updater file at the
core commit the render was made from) and SHA256 (that file's sha256).

The first run (burrow-updater.service, from its timer or path unit):

1. downloads SOURCE_URL with curl, https only, as the first-boot host-files
   fetch (host_files.py) does;
2. checks the bytes' sha256 against SHA256;
3. installs them over this file atomically (mode 0755; no temp file is left
   behind when a write fails);
4. runs the installed updater with the same arguments.

From then on bin/burrow-update is the full updater, which replaces itself
with newer releases' updaters (self_update). A re-render writes the stub
back; its next run installs its pinned updater again, which then
self-updates again.

A failed download, a sha256 mismatch or a failed install records the reason
in the updater's published status.json (``error``, and ``updater`` with
version 0: no updater installed yet) and exits 75
(EX_TEMPFAIL); the next timer run tries again. The stub never runs a file
whose sha256 is not SHA256, and never installs one.

Test-only env: BURROW_UPDATE_ROOT (prefix of every path), BURROW_UPDATE_STUB_URL
(replaces SOURCE_URL; may be http://127.0.0.1).
"""

import hashlib
import json
import os
import subprocess
import sys
import time
import urllib.parse

SOURCE_URL = "@SOURCE_URL@"
SHA256 = "@SHA256@"

SELF = "/opt/burrow/bin/burrow-update"
# The status core reads (outbox); the full updater keeps its own copy in state/.
STATUS = "/var/lib/burrow-updater/outbox/status.json"
EXIT_RETRY = 75


def P(path):
    return os.environ.get("BURROW_UPDATE_ROOT", "") + path


def write_atomic(path, data, mode):
    """Write ``data`` beside ``path``, fsync, rename over it; unlink the temp on failure."""
    tmp = f"{path}.tmp.{os.getpid()}"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, mode)
        try:
            os.fchmod(fd, mode)
            view = memoryview(data)
            while view:
                written = os.write(fd, view)
                if written <= 0:
                    raise OSError(f"short write to {tmp}")
                view = view[written:]
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def download(url):
    """The bytes at ``url`` (curl, https only); RuntimeError on failure."""
    proto = "=https"
    if os.environ.get("BURROW_UPDATE_STUB_URL") and urllib.parse.urlsplit(url).hostname in (
        "127.0.0.1",
    ):
        proto = "=http,https"  # tests only: a loopback source server
    argv = [
        "curl", "--fail", "--silent", "--show-error", "--location",
        "--proto", proto, "--proto-redir", "=https", "--tlsv1.2",
        "--retry", "3", "--retry-delay", "5", "--max-time", "120", url,
    ]  # fmt: skip
    try:
        proc = subprocess.run(argv, capture_output=True, stdin=subprocess.DEVNULL, check=False)
    except OSError as exc:
        raise RuntimeError(f"download failed: {exc}") from exc
    if proc.returncode != 0:
        tail = proc.stderr.decode("utf-8", "replace").strip().splitlines()[-1:] or ["no output"]
        raise RuntimeError(f"download failed: curl exit {proc.returncode}: {tail[0]}")
    return proc.stdout


def record(error):
    """Put ``error`` in the published status.json, keeping its other keys."""
    path = P(STATUS)
    try:
        with open(path, encoding="utf-8") as handle:
            status = json.load(handle)
    except (OSError, ValueError):
        status = None
    if not isinstance(status, dict):
        status = {}
    status["error"] = error
    # The stub is not an updater yet: version 0 until the full one installs.
    status["updater"] = {
        "version": 0,
        "available_version": None,
        "replaced_at": None,
        "error": error,
    }
    status["last_checked_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    text = json.dumps(status, indent=2, sort_keys=True) + "\n"
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        write_atomic(path, text.encode("utf-8"), 0o644)
    except OSError:
        pass  # stderr (the journal) still has it


def main(argv):
    url = os.environ.get("BURROW_UPDATE_STUB_URL") or SOURCE_URL
    target = P(SELF)
    try:
        body = download(url)
        got = hashlib.sha256(body).hexdigest()
        if got != SHA256:
            raise RuntimeError(f"sha256 mismatch (want {SHA256}, got {got})")
        write_atomic(target, body, 0o755)
    except (OSError, RuntimeError) as exc:
        error = f"updater_fetch_failed: {exc} from {url}"
        print(f"burrow-update stub: {error}", file=sys.stderr)
        record(error)
        return EXIT_RETRY
    # The verified updater now sits at bin/burrow-update: hand this run to it.
    os.execv(sys.executable, [sys.executable, target, *argv])
    return 0  # not reached


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
