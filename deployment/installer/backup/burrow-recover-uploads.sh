#!/bin/bash
# Burrow chat-uploads recovery (core task 01a15070 stage 3). Rendered into an
# install as bin/burrow-recover-uploads next to bin/burrow-backup. Nothing runs
# it on its own: not setup, not the updater, not boot. An operator runs it.
# Uploads made before the fix sit in dangling anonymous volumes. No args: list
# them (read-only). --copy VOL: copy VOL into <core-data>/chat_uploads/,
# no-clobber. Never deletes anything. Core-data is $BURROW_CORE_DATA_VOLUME,
# else STATUS_VOLUME in backup.conf. See docs/runbooks/installer-chat-uploads.md.
set -euo pipefail

conf=${BURROW_BACKUP_CONF:-/opt/burrow/backup.conf}
if [ -r "$conf" ]; then
  # shellcheck disable=SC1090
  . "$conf"
fi
core=${BURROW_CORE_DATA_VOLUME:-${STATUS_VOLUME:-}}
helper=${BURROW_RECOVER_HELPER_IMAGE:-${HELPER_IMAGE:-busybox:1.36}}

# Top-level key namespaces the app writes under CHAT_ATTACHMENTS_ROOT.
UPLOAD_DIRS="chat files agent-avatars install-branding prototypes"

usage() {
  cat <<EOF
usage: burrow-recover-uploads              list dangling volumes holding uploads (read-only)
       burrow-recover-uploads --copy VOL   copy VOL into the core-data volume's chat_uploads/
                                           (no-clobber; never deletes)
core-data volume: \$BURROW_CORE_DATA_VOLUME, else STATUS_VOLUME in $conf
EOF
}

# --rm=true removes the container only.
helper_run() {
  docker run --rm=true --network none --entrypoint sh "$@"
}

# "files <n> kib <n> newest <utc>" if /src looks like an uploads root.
# shellcheck disable=SC2016 # expands inside the helper container
INSPECT='
found=
for d in '"$UPLOAD_DIRS"'; do [ -d "/src/$d" ] && found=1; done
[ -n "$found" ] || exit 0
n=$(find /src -type f | wc -l)
kib=$(du -sk /src | cut -f1)
t=$(find /src -type f -exec stat -c %Y {} + | sort -n | tail -n 1)
if [ -n "$t" ]; then newest=$(date -u -d "@$t" +%Y-%m-%dT%H:%M:%SZ); else newest=none; fi
echo "files $n kib $kib newest $newest"
'

inspect() {
  helper_run -v "$1:/src:ro" "$helper" -c "$INSPECT"
}

list() {
  echo "dangling volumes that look like an uploads root (helper $helper):"
  local shown=0 vol info
  for vol in $(docker volume ls -qf dangling=true); do
    [ "$vol" = "$core" ] && continue
    info=$(inspect "$vol") || { echo "warning: could not read $vol" >&2; continue; }
    [ -n "$info" ] || continue
    echo "$vol $info"
    shown=$((shown + 1))
  done
  echo "candidates $shown"
  if [ -n "$core" ]; then
    echo "copy target: $core (chat_uploads/)"
  else
    echo "copy target: unknown; set BURROW_CORE_DATA_VOLUME=<install>_core-data"
  fi
  echo "next: burrow-recover-uploads --copy <volume>"
}

# File by file (busybox `cp -rn` skips an existing directory whole). Missing
# dirs get the source's owner and mode; files use `cp -an` (no-clobber, keeps
# owner, so uid 1000 stays 1000).
# shellcheck disable=SC2016 # expands inside the helper container
COPY='
set -eu
dst=/dst/chat_uploads
mkdir -p "$dst"
chown 1000:1000 "$dst"
cd /src
find . -type d >/tmp/dirs
find . -type f >/tmp/files
while IFS= read -r d; do
  if [ ! -d "$dst/$d" ]; then
    mkdir "$dst/$d"
    chown "$(stat -c %u:%g "$d")" "$dst/$d"
    chmod "$(stat -c %a "$d")" "$dst/$d"
  fi
done </tmp/dirs
copied=0 skipped=0 failed=0
while IFS= read -r f; do
  if [ -e "$dst/$f" ] || [ -L "$dst/$f" ]; then
    skipped=$((skipped + 1))
  elif cp -an "$f" "$dst/$f"; then
    copied=$((copied + 1))
  else
    failed=$((failed + 1))
  fi
done </tmp/files
echo "copied $copied skipped $skipped failed $failed"
[ "$failed" -eq 0 ]
'

copy() {
  local vol=$1
  if [ -z "$core" ]; then
    echo "error: no core-data volume: set BURROW_CORE_DATA_VOLUME=<install>_core-data" >&2
    exit 2
  fi
  if ! docker volume inspect "$core" >/dev/null 2>&1; then
    echo "error: core-data volume $core not found; refusing to copy" >&2
    exit 2
  fi
  if [ "$vol" = "$core" ]; then
    echo "error: $vol is the core-data volume itself" >&2
    exit 2
  fi
  if ! docker volume inspect "$vol" >/dev/null 2>&1; then
    echo "error: volume $vol not found" >&2
    exit 2
  fi
  if [ -z "$(inspect "$vol")" ]; then
    echo "error: $vol does not look like an uploads root ($UPLOAD_DIRS); refusing" >&2
    exit 2
  fi
  echo "copy $vol -> $core:chat_uploads/ (no-clobber)"
  helper_run -v "$vol:/src:ro" -v "$core:/dst" "$helper" -c "$COPY"
  echo "source $vol left in place; delete it by hand only after checking the copy"
}

case "${1:-}" in
  "") list ;;
  --copy)
    [ $# -eq 2 ] || { usage >&2; exit 64; }
    copy "$2"
    ;;
  -h | --help) usage ;;
  *) usage >&2; exit 64 ;;
esac
