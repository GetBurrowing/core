#!/usr/bin/env bash
# nested_runs.sh: a Codex run that an agent starts itself, and crontab, in the
# agent host's real container (core task 01a2a5fc). A manual check, never in CI.
#
#   services/agent-host/test/live/nested_runs.sh [--agent-host-ref REF] [--drop-default] [--out DIR]
#
#   --agent-host-ref REF  build the agent host from this commit instead of HEAD.
#                         THE CONTROL: with a commit from before this task the
#                         run must end in RESULT: FAIL. The nested run exits 0
#                         there and its file is missing.
#   --drop-default        remove /etc/codex/config.toml first: the mutation, and
#                         the nested run's file must be missing again.
#   --out DIR             where the logs go (default: a temp dir, printed)
#
# WHAT IS REAL: the image under systemd with podman's default flags, the agent
# host's daemon, runner and users, the pinned Codex and burrow-cli.
# WHAT IS NOT: core and the model service, one stand-in on 127.0.0.1 in the
# same container (nested_runs.ts). Every key is made up.
#
# Needs podman and git. Removes its container and image tag at the end.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd -P)"
REF="HEAD" OUT="" DROP=""
while [ $# -gt 0 ]; do
  case "$1" in
    --agent-host-ref) REF="$2"; shift 2 ;;
    --drop-default) DROP=1; shift ;;
    --out) OUT="$2"; shift 2 ;;
    *) sed -n '2,23p' "$0"; exit 2 ;;
  esac
done
SHA="$(git -C "$ROOT" rev-parse --verify "$REF^{commit}")"
TREE="$(git -C "$ROOT" rev-parse "$SHA:services/agent-host")"
ID="nested-runs-$$"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT"

cleanup() {
  rc=$?
  set +e
  podman exec "$ID" journalctl -u burrow-agent-host -u 'burrow-agent@*' --no-pager -o short-iso >"$OUT/journal.log" 2>/dev/null
  podman rm -f -t 5 "$ID" >/dev/null 2>&1
  podman rmi "localhost/$ID" >/dev/null 2>&1
  rm -rf "$WORK"
  echo "logs: $OUT"
  exit "$rc"
}
trap cleanup EXIT

echo "agent host $SHA ($REF), tree $TREE; script $(git -C "$ROOT" rev-parse HEAD)"
git -C "$ROOT" archive "$SHA" services/agent-host | tar -x -C "$WORK"
timeout 1500 podman build --build-arg "AGENT_HOST_TREE=$TREE" -t "localhost/$ID" "$WORK/services/agent-host" >"$OUT/build.log" 2>&1 ||
  { tail -20 "$OUT/build.log"; echo "RESULT: FAIL (the image was not built)"; exit 1; }
podman run -d --name "$ID" --systemd=always --tmpfs /run --tmpfs /tmp \
  -e BURROW_CORE_URL=http://127.0.0.1:4000 -e AGENT_HOST_TOKEN=made-up-agent-host-token \
  -v "$ROOT/services/agent-host/test/live:/live:ro" "localhost/$ID" >/dev/null
[ -z "$DROP" ] || podman exec "$ID" rm /etc/codex/config.toml
timeout 1500 podman exec "$ID" bun run /live/nested_runs.ts
