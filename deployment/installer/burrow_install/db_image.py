"""Refuse to recreate an existing database on a different image (core task 01a2557e).

core-postgres is pinned by digest (registry.POSTGRES_IMAGE). Compose recreates
a service whose config changed, so an existing install that re-renders and runs
``compose up`` would recreate its database onto the rendered image, which may
be a different base (C library, collation order) than the one its data
directory was initialised on. Every path that brings an existing install's
services up from a compose.yaml calls ``check`` first and stops on
``DbImageWouldChange``; the deliberate upgrade is
docs/runbooks/installer-postgres-image-upgrade.md.

The rule, given the ``image:`` the compose file will run:

- no core-postgres container for the project (a fresh install): proceed;
- a digest ref: proceed when the running image's RepoDigests carry that digest;
- a tag ref: proceed when the tag resolves locally to the running image's id
  (compose's default pull policy uses the local image, so nothing moves);
- anything else, including a running image that cannot be read: refuse.

A tag -> digest string change on the SAME image still recreates the container
once; that is a restart on the same image, not an image change.

migrate/suite-to-burrow.sh carries a POSIX sh port of this rule
(``db_image_guard``) because it runs on hosts with no checkout;
tests/test_db_image.py holds the two to the same verdicts.
"""

import json
import re

DB_SERVICE = "core-postgres"
CODE = "db_image_would_change"
RUNBOOK = "docs/runbooks/installer-postgres-image-upgrade.md"
_DIGEST = re.compile(r"@(sha256:[0-9a-f]{64})$")


class DbImageWouldChange(Exception):
    def __init__(self, message, running=None, rendered=None):
        super().__init__(message)
        self.code = CODE
        self.message = message
        self.running = running
        self.rendered = rendered


def compose_db_ref(compose_text):
    """The ``image:`` of the core-postgres service in a rendered compose.yaml, or None."""
    block = re.search(
        rf"^  {re.escape(DB_SERVICE)}:\n((?:(?:    .*)?\n)*)", compose_text or "", re.MULTILINE
    )
    if not block:
        return None
    image = re.search(r'^    image: "?([^"\n]+?)"?$', block.group(1), re.MULTILINE)
    return image.group(1) if image else None


def digest_of(ref):
    match = _DIGEST.search(ref or "")
    return match.group(1) if match else None


def _repo_digests(text):
    try:
        value = json.loads(text or "null")
    except ValueError:
        return []
    return [d for d in value or [] if isinstance(d, str) and "@sha256:" in d]


def _full(repo_digest):
    """``pgvector/pgvector@sha256:..`` as docker.io/pgvector/pgvector@sha256:.."""
    name, _, digest = repo_digest.partition("@")
    first = name.split("/", 1)[0]
    if "/" not in name:
        name = f"docker.io/library/{name}"
    elif "." not in first and ":" not in first and first != "localhost":
        name = f"docker.io/{name}"
    return f"{name}@{digest}"


def keep_line(running_digests):
    """The manifest line that keeps the running image, or None when it has no digest."""
    if not running_digests:
        return None
    return f'images.refs.{DB_SERVICE} = "{_full(running_digests[0])}"'


def check(rendered_ref, ps, docker):
    """Raise DbImageWouldChange if bringing the stack up would move the database image.

    ``ps()`` returns the output of ``docker compose ps --all -q core-postgres``
    for the install's project (container ids, one per line; empty when none).
    ``docker(*args)`` runs a READ-ONLY docker command and returns
    ``(returncode, stdout)``. Returns "no_container", "no_db_service" or "same".
    """
    if not rendered_ref:
        return "no_db_service"
    ids = [line.strip() for line in (ps() or "").splitlines() if line.strip()]
    if not ids:
        return "no_container"
    rc, image_id = docker("inspect", "--format", "{{.Image}}", ids[0])
    image_id = (image_id or "").strip()
    if rc != 0 or not image_id:
        raise DbImageWouldChange(
            f"a {DB_SERVICE} container exists but its image could not be read; refusing to "
            f"recreate it. Follow {RUNBOOK}.",
            rendered=rendered_ref,
        )
    rc, out = docker("image", "inspect", "--format", "{{json .RepoDigests}}", image_id)
    running = _repo_digests(out) if rc == 0 else []
    want = digest_of(rendered_ref)
    if want is not None:
        if any(d.endswith("@" + want) for d in running):
            return "same"
    else:
        rc, local_id = docker("image", "inspect", "--format", "{{.Id}}", rendered_ref)
        if rc == 0 and (local_id or "").strip() == image_id:
            return "same"
    keep = keep_line(running)
    shown = ", ".join(_full(d) for d in running) or f"image {image_id} (no repo digest)"
    how = (
        f"To keep the running image, set `{keep}` in the manifest (`{keep.split('.', 2)[2]}` "
        "under [images.refs]), re-render, and re-run."
        if keep
        else "The running image has no repo digest to pin."
    )
    raise DbImageWouldChange(
        f"the running {DB_SERVICE} is {shown}, but compose.yaml would run {rendered_ref}; "
        f"bringing the stack up would recreate the database on a different image. {how} "
        f"To change the database image on purpose, follow {RUNBOOK}.",
        running=running,
        rendered=rendered_ref,
    )
