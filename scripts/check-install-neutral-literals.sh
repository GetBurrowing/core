#!/bin/sh
# Install-neutral literals guard.
#
# Core is the open-source distribution. An install's own brand or show names
# are install data, never core source. This check fails when a known
# install-specific literal appears in shipped code: apps/*/lib, apps/*/priv,
# apps/*/config, services/ and clients/. Tests and docs are out of scope.
#
# The pattern is case-insensitive and separator-tolerant, so "How to
# Computer", how_to_computer, how-to-computer and HowToComputer all match.
#
# Only tracked files are scanned (git ls-files) when the root is a git work
# tree; otherwise every file under the root is scanned, which lets the
# self-test use a plain temp dir. Binary files are skipped.
#
# Exceptions live in scripts/install-neutral-allowlist.txt (override with
# INSTALL_NEUTRAL_ALLOWLIST): one repo-relative path per line, each with a
# trailing "# reason". The root defaults to the repo root (override with
# INSTALL_NEUTRAL_ROOT). Emits one ::error file=<path>:: per hit; exits 1 on
# any hit or on a malformed allow-list line.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(dirname "$script_dir")

ROOT=${INSTALL_NEUTRAL_ROOT:-$repo_root}
ALLOWLIST=${INSTALL_NEUTRAL_ALLOWLIST:-"$script_dir/install-neutral-allowlist.txt"}

PATTERN='how[ _-]?to[ _-]?computer'
SCOPE='^(apps/[^/]+/(lib|priv|config)/|services/|clients/)'

failed=0
allowed=""

if [ -f "$ALLOWLIST" ]; then
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    case "$line" in
      ''|\#*) continue ;;
    esac
    entry=$(printf '%s\n' "$line" | sed 's/#.*$//' | awk '{print $1}')
    reason=$(printf '%s\n' "$line" | sed -n 's/^[^#]*#[[:space:]]*//p')
    if [ -z "$entry" ]; then
      continue
    fi
    if [ -z "$reason" ]; then
      echo "::error file=$ALLOWLIST::Allow-list line $n has no '# reason': $line"
      failed=1
      continue
    fi
    allowed="$allowed
$entry"
  done < "$ALLOWLIST"
fi

cd "$ROOT"

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  list_files() { git ls-files; }
else
  list_files() { find . -type f | sed 's|^\./||'; }
fi

hits=$(list_files | grep -E "$SCOPE" | tr '\n' '\0' |
  xargs -0 grep -IilsE "$PATTERN" -- 2>/dev/null || true)

count=0
if [ -n "$hits" ]; then
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if printf '%s\n' "$allowed" | grep -qxF -- "$path"; then
      echo "allowed: $path"
      continue
    fi
    echo "::error file=$path::Install-specific literal matching /$PATTERN/i in core source. Move it to install data, or add the path to scripts/install-neutral-allowlist.txt with a '# reason'."
    count=$((count + 1))
    failed=1
  done <<HITS
$hits
HITS
fi

if [ "$failed" -ne 0 ]; then
  echo "Install-neutral literal check failed: $count file(s) with hits."
  exit 1
fi

echo "No install-specific literals in core source."
