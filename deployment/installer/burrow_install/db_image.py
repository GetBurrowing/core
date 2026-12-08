"""Keep an existing install's database on the image it runs (core task 01a2557e).

core-postgres is pinned by digest (registry.POSTGRES_IMAGE), but an install
created earlier runs whatever pg16 image it first pulled, and its data
directory was initialised under that image's C library. Compose recreates a
service whose image changed, so an existing install that re-renders and brings
its stack up would recreate its database on the pin. Every path that brings an
existing install's services up from a compose.yaml asks ``decide`` first:

- no core-postgres container for the project (a fresh install), or the running
  image already is the one compose.yaml names: proceed as rendered, no notice;
- the running image differs: KEEP it. The caller rewrites core-postgres's
  ``image:`` in the compose.yaml it leaves on disk to ``keep_ref`` (the
  string the container was created from when that still resolves to the
  running image, else the running repo digest), brings up every OTHER service
  as it normally would, never stops, pulls, creates or recreates
  core-postgres, and shows ``notice`` once;
- the running image cannot be read: fail closed (``DbImageUnreadable``).

Because the compose.yaml left on disk names the running image by the same
string the container was created from, the next plain ``compose up`` (the
burrow-stack unit at boot) leaves core-postgres alone too. Moving it to a new
image is the deliberate step in docs/runbooks/installer-postgres-image-upgrade.md.

migrate/suite-to-burrow.sh carries a POSIX sh port of this rule
(``db_image_keep``) because it runs on hosts with no checkout;
tests/test_db_image.py holds the two to the same decisions.
"""

import json
import re

DB_SERVICE = "core-postgres"
UNREADABLE = "db_image_unreadable"
RUNBOOK = "docs/runbooks/installer-postgres-image-upgrade.md"
_DIGEST = re.compile(r"@(sha256:[0-9a-f]{64})$")
_BLOCK = re.compile(rf"^  {re.escape(DB_SERVICE)}:\n((?:(?:    .*)?\n)*)", re.MULTILINE)
_IMAGE = re.compile(r'^    image: "?([^"\n]+?)"?$', re.MULTILINE)


class DbImageUnreadable(Exception):
    def __init__(self, message):
        super().__init__(message)
        self.code = UNREADABLE
        self.message = message


def compose_db_ref(compose_text):
    """The ``image:`` of the core-postgres service in a rendered compose.yaml, or None."""
    block = _BLOCK.search(compose_text or "")
    if not block:
        return None
    image = _IMAGE.search(block.group(1))
    return image.group(1) if image else None


def set_compose_db_ref(compose_text, ref):
    """``compose_text`` with core-postgres's ``image:`` line naming ``ref``."""
    block = _BLOCK.search(compose_text)
    if not block:
        raise ValueError(f"no {DB_SERVICE} service in compose.yaml")
    image = _IMAGE.search(block.group(1))
    if not image:
        raise ValueError(f"no image line in the {DB_SERVICE} service")
    start = block.start(1) + image.start()
    end = block.start(1) + image.end()
    return compose_text[:start] + f'    image: "{ref}"' + compose_text[end:]


def compose_services(compose_text):
    """The top-level service names of a rendered compose.yaml, in file order."""
    section = re.search(r"^services:\n((?:(?: .*)?\n)*)", compose_text or "", re.MULTILINE)
    if not section:
        return []
    return re.findall(r"^  ([A-Za-z0-9._-]+):$", section.group(1), re.MULTILINE)


def services_except_db(compose_text):
    return [s for s in compose_services(compose_text) if s != DB_SERVICE]


def digest_of(ref):
    match = _DIGEST.search(ref or "")
    return match.group(1) if match else None


def _repo_digests(text):
    try:
        value = json.loads(text or "null")
    except ValueError:
        return []
    return [d for d in value or [] if isinstance(d, str) and "@sha256:" in d]


def full_ref(repo_digest):
    """``pgvector/pgvector@sha256:..`` as docker.io/pgvector/pgvector@sha256:.."""
    name, _, digest = repo_digest.partition("@")
    first = name.split("/", 1)[0]
    if "/" not in name:
        name = f"docker.io/library/{name}"
    elif "." not in first and ":" not in first and first != "localhost":
        name = f"docker.io/{name}"
    return f"{name}@{digest}"


def _resolves_to(ref, image_id, running, docker):
    """True when ``ref`` names the running image on this host."""
    want = digest_of(ref)
    if want is not None:
        return any(d.endswith("@" + want) for d in running)
    rc, local_id = docker("image", "inspect", "--format", "{{.Id}}", ref)
    return rc == 0 and (local_id or "").strip() == image_id


def decide(rendered_ref, ps, docker):
    """What bringing the stack up may do to the database.

    ``ps()`` returns ``docker compose ps --all -q core-postgres`` for the
    install's project (container ids, one per line; empty when none).
    ``docker(*args)`` runs a READ-ONLY docker command and returns
    ``(returncode, stdout)``. Returns a dict: ``action`` "proceed" or "keep";
    ``reason``; for "keep", ``keep_ref``, ``running`` and ``notice``.
    """
    if not rendered_ref:
        return {"action": "proceed", "reason": "no_db_service"}
    ids = [line.strip() for line in (ps() or "").splitlines() if line.strip()]
    if not ids:
        return {"action": "proceed", "reason": "no_container"}
    rc, image_id = docker("inspect", "--format", "{{.Image}}", ids[0])
    image_id = (image_id or "").strip()
    if rc != 0 or not image_id:
        raise DbImageUnreadable(
            f"a {DB_SERVICE} container exists but its image could not be read, so it cannot "
            f"be kept on that image; nothing was changed. See {RUNBOOK}."
        )
    rc, out = docker("image", "inspect", "--format", "{{json .RepoDigests}}", image_id)
    running = _repo_digests(out) if rc == 0 else []
    if _resolves_to(rendered_ref, image_id, running, docker):
        return {"action": "proceed", "reason": "same"}
    rc, created_from = docker("inspect", "--format", "{{.Config.Image}}", ids[0])
    created_from = (created_from or "").strip() if rc == 0 else ""
    if created_from and _resolves_to(created_from, image_id, running, docker):
        keep_ref = created_from
    elif running:
        keep_ref = full_ref(running[0])
    else:
        raise DbImageUnreadable(
            f"the running {DB_SERVICE} image {image_id} has no repo digest and the reference "
            f"it was created from no longer resolves to it, so it cannot be named in "
            f"compose.yaml; nothing was changed. See {RUNBOOK}."
        )
    shown = ", ".join(full_ref(d) for d in running) or image_id
    return {
        "action": "keep",
        "reason": "kept_running_image",
        "keep_ref": keep_ref,
        "running": [full_ref(d) for d in running],
        "notice": (
            f"notice: the database was kept on its current image ({shown}); "
            f"compose.yaml names it as {keep_ref} instead of {rendered_ref}, and "
            f"{DB_SERVICE} was not restarted. To move it to a new image on purpose, "
            f"follow {RUNBOOK}."
        ),
    }
