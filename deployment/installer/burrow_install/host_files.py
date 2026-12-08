"""Static host scripts fetched at first boot, pinned by sha256 (fetch mode).

DigitalOcean caps user_data at 64 KiB. Most of a hosted or support render's
user-data is host scripts that are byte-for-byte copies of files in the public core
repository. In fetch mode those entries leave ``write_files``; user-data
instead carries ``bin/burrow-host-files``, which downloads each one from the
core commit the render was made from and installs them only after every
sha256 matches (all or nothing), then writes the ``host-files.ok`` stamp.
The stack unit runs ``--check`` first: no stamp, or a ``host-files.failed``
marker, and core does not start. ``--check`` does not rehash the files, so a
later legitimate rewrite of one (``support enable-host`` from a newer
installer, the agent host's unit template) cannot stop a restart; the full
rehash, ``--verify``, is a manual diagnostic.

Only entries whose rendered text is exactly the repository file's bytes are
in ``BUNDLE``; anything templated (plan name, header) stays inline.
"""

import hashlib
import os
import re
import shutil
import subprocess

from . import agents, support

INSTALL_ROOT = "/opt/burrow"
FETCH_BIN = "bin/burrow-host-files"
FAILED_MARKER = "/var/lib/burrow/host-files.failed"
OK_STAMP = "/var/lib/burrow/host-files.ok"
# Tests only: the fetch script installs under this directory instead of /.
ROOT_ENV = "BURROW_HOST_FILES_ROOT"

INSTALLER_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPO_ROOT = os.path.dirname(os.path.dirname(INSTALLER_DIR))
# burrow-cloud's image writes the core commit it checked out here, next to
# burrow_install (the installer directory).
CORE_REF_FILE = os.path.join(INSTALLER_DIR, "CORE_REF")

_UNIT_DIR = "/etc/systemd/system"
_REF_RE = re.compile(r"^[0-9a-f]{40}$")

# (path in user-data's entries: absolute or install-relative, repo path, mode)
BUNDLE = (
    ("bin/burrow-update", "deployment/installer/updater/burrow_update.py", 0o755),
    ("bin/burrow-migrate", "deployment/installer/migrate/suite-to-burrow.sh", 0o755),
    ("bin/burrow-backup", "deployment/installer/backup/burrow-backup.sh", 0o755),
    ("bin/burrow-restore-drill", "deployment/installer/backup/burrow-restore-drill.sh", 0o755),
    (support.SHELL_BIN, "deployment/installer/support/burrow-support-shell", 0o755),
    (support.PRINCIPALS_BIN, "deployment/installer/support/burrow-support-principals", 0o755),
    (support.SETUP_BIN, "deployment/installer/support/burrow-support-setup.sh", 0o755),
    (support.AGENT_SHELL_BIN, "deployment/installer/support/burrow-support-agent-shell", 0o755),
    (agents.VERSIONS_PATH, "services/agent-host/versions.env", 0o644),
    (agents.SUDOERS_PATH, "services/agent-host/packaging/sudoers-burrow-agents", 0o440),
    (
        f"{_UNIT_DIR}/{agents.HOST_UNIT_NAME}",
        "services/agent-host/packaging/burrow-agent-host.service",
        0o644,
    ),
    (
        f"{_UNIT_DIR}/{agents.AGENT_TEMPLATE_UNIT_NAME}",
        "services/agent-host/packaging/burrow-agent@.service",
        0o644,
    ),
)


def _error(code, path, message):
    from .render import RenderError  # render imports templates, which imports this

    return RenderError(code, path, message)


def _git():
    return shutil.which("git")


def _git_repo():
    return os.path.exists(os.path.join(REPO_ROOT, ".git")) and _git() is not None


def resolve_ref(explicit=None):
    """The core commit to fetch from: --host-files-ref, CORE_REF, or git HEAD."""
    if explicit is not None:
        if not _REF_RE.match(explicit):
            raise _error("invalid_value", "--host-files-ref", "must be a full 40-hex commit sha")
        return explicit
    if os.path.exists(CORE_REF_FILE):
        with open(CORE_REF_FILE, encoding="utf-8") as handle:
            ref = handle.read().strip()
        if not _REF_RE.match(ref):
            raise _error("invalid_value", CORE_REF_FILE, "must hold a full 40-hex commit sha")
        return ref
    if _git_repo():
        result = subprocess.run(
            [_git(), "-C", REPO_ROOT, "rev-parse", "HEAD"],
            capture_output=True,
            text=True,
            check=False,
        )
        ref = result.stdout.strip()
        if result.returncode == 0 and _REF_RE.match(ref):
            return ref
    raise _error(
        "host_files_ref_required",
        "--host-files-ref",
        "a hosted render, or one with vendor support access, fetches its host scripts "
        "at first boot from a core commit; pass --host-files-ref <40-hex sha> (no CORE_REF file and "
        "no git checkout to read it from)",
    )


def default_url_base():
    """The raw-content endpoint of the published core repository."""
    from . import registry, templates

    org = templates.PUBLISHED_CORE_REPO.split("/")[1]
    return f"https://raw.githubusercontent.com/{org}/{registry.REGISTRY_IMAGES['core']}"


def resolve_url_base(explicit=None):
    if explicit is None:
        return default_url_base()
    if not re.match(r"^https://[^\s/]+(/[^\s'\"]*)?$", explicit):
        raise _error("invalid_value", "--host-files-url-base", "must be an https:// URL")
    return explicit.rstrip("/")


def url(base, ref, repo_path):
    return f"{base}/{ref}/{repo_path}"


def self_check(ref, texts):
    """Compare each bundled entry's text with ``git show <ref>:<repo path>``.

    ``texts``: {repo path: text}. Catches a dirty tree, or a ref whose files
    are not the ones this render embeds, at render time instead of at first
    boot. Skipped silently when git or a .git is absent (the installer CI
    container and burrow-cloud's image have neither) and when the commit is
    not in the local repository (a fixture ref, a shallow checkout): the boot
    fetch's sha256 check still refuses wrong bytes.
    """
    if not _git_repo():
        return
    known = subprocess.run(
        [_git(), "-C", REPO_ROOT, "cat-file", "-e", f"{ref}^{{commit}}"],
        capture_output=True,
        check=False,
    )
    if known.returncode != 0:
        return
    for repo_path, text in texts.items():
        result = subprocess.run(
            [_git(), "-C", REPO_ROOT, "show", f"{ref}:{repo_path}"],
            capture_output=True,
            check=False,
        )
        if result.returncode != 0 or result.stdout != text.encode("utf-8"):
            raise _error(
                "host_files_ref_mismatch",
                repo_path,
                f"differs from (or is missing at) core commit {ref}; commit and push it, "
                "or pass the --host-files-ref this tree was built from",
            )


def _abs(rel):
    return rel if rel.startswith("/") else f"{INSTALL_ROOT}/{rel}"


def split(entries, ref, base):
    """Move the bundled entries out of ``entries`` (in place).

    Returns [(sha256, mode, dest, url)] in BUNDLE order, for the entries this
    plan renders. Runs the git self-check first.
    """
    present = [b for b in BUNDLE if b[0] in entries]
    self_check(ref, {repo: entries[rel][0] for rel, repo, _mode in present})
    pins = []
    for rel, repo, mode in present:
        text, entry_mode = entries.pop(rel)
        if entry_mode != mode:
            raise AssertionError(f"{rel}: rendered mode {entry_mode:o} != bundle mode {mode:o}")
        digest = hashlib.sha256(text.encode("utf-8")).hexdigest()
        pins.append((digest, f"{mode:04o}", _abs(rel), url(base, ref, repo)))
    return pins


def fetch_script(pins, ref):
    """The text of bin/burrow-host-files for ``pins`` from ``split``."""
    lines = "\n".join(f"  '{sha} {mode} {dest} {u}'" for sha, mode, dest, u in pins)
    return f"""#!/bin/bash
# burrow-host-files: the install's static host scripts, fetched at first boot
# from core commit {ref} and installed only when EVERY sha256
# matches (all or nothing); then it writes the {OK_STAMP} stamp.
#   (no argument)  fetch, check and install (cloud-init runcmd, first boot)
#   --check        the stack unit's start check: the stamp exists and
#                  {FAILED_MARKER} does not. It does not rehash.
#   --verify       manual diagnostic: rehash every installed file against
#                  its pin. A file rewritten since first boot (support
#                  enable-host, the agent host's unit template) shows here.
set -euo pipefail
root="${{{ROOT_ENV}:-/}}"
root="${{root%/}}"
marker="$root{FAILED_MARKER}"
stamp="$root{OK_STAMP}"
# sha256 mode dest url
files=(
{lines}
)

fail() {{
  local line="burrow-host-files: FAILED $1"
  echo "$line" >&2
  if [ -z "$root" ] && [ -w /dev/console ]; then
    echo "$line" >/dev/console || true
  fi
  if [ "${{2:-}}" != verify ]; then
    rm -f "$stamp"
    mkdir -p "${{marker%/*}}"
    printf '%s\\n' "$line" >"$marker"
  fi
  exit 1
}}

case "${{1:-}}" in
  "" | --check | --verify) ;;
  *)
    echo "usage: burrow-host-files [--check | --verify]" >&2
    exit 2
    ;;
esac

if [ "${{1:-}}" = --check ]; then
  if [ -e "$marker" ]; then
    # The failed fetch's own line, so `systemctl status` names the file.
    echo "burrow-host-files: refusing to start: $(cat "$marker")" >&2
    exit 1
  fi
  if [ ! -f "$stamp" ]; then
    echo "burrow-host-files: refusing to start: no completed fetch ($stamp is missing)" >&2
    exit 1
  fi
  exit 0
fi

if [ "${{1:-}}" = --verify ]; then
  for entry in "${{files[@]}}"; do
    read -r want mode dest url <<<"$entry"
    if [ ! -f "$root$dest" ]; then
      fail "$dest: missing (want $want, got none) from $url" verify
    fi
    got=$(sha256sum "$root$dest" | cut -d' ' -f1)
    if [ "$got" != "$want" ]; then
      fail "$dest: sha256 mismatch (want $want, got $got) from $url" verify
    fi
  done
  exit 0
fi

# Until this run succeeds there is no completed fetch: a run that dies part
# way (or fails below) never leaves the stamp behind.
rm -f "$stamp"
mkdir -p "$root{INSTALL_ROOT}"
tmp=$(mktemp -d "$root{INSTALL_ROOT}/.host-files.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
owner=(-o root -g root)
if [ -n "$root" ]; then
  owner=()
fi
i=0
for entry in "${{files[@]}}"; do
  read -r want mode dest url <<<"$entry"
  i=$((i + 1))
  if ! curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \\
    --retry 8 --retry-delay 5 --retry-all-errors --max-time 60 \\
    --output "$tmp/$i" "$url" 2>"$tmp/err"; then
    fail "$dest: download failed: $(tail -n 1 "$tmp/err") (want $want, got none) from $url"
  fi
done
i=0
for entry in "${{files[@]}}"; do
  read -r want mode dest url <<<"$entry"
  i=$((i + 1))
  got=$(sha256sum "$tmp/$i" | cut -d' ' -f1)
  if [ "$got" != "$want" ]; then
    fail "$dest: sha256 mismatch (want $want, got $got) from $url"
  fi
done
i=0
for entry in "${{files[@]}}"; do
  read -r want mode dest url <<<"$entry"
  i=$((i + 1))
  mkdir -p "$(dirname "$root$dest")"
  install ${{owner[@]+"${{owner[@]}}"}} -m "$mode" "$tmp/$i" "$root$dest"
done
# Every file is in place: clear an earlier failure, then write the stamp
# atomically (a reader never sees a partial one).
rm -f "$marker"
mkdir -p "${{stamp%/*}}"
printf 'core {ref}\n' >"$stamp.tmp"
mv -f "$stamp.tmp" "$stamp"
echo "burrow-host-files: installed ${{#files[@]}} files from core {ref}"
"""
