#!/usr/bin/env bash
# codex_conventions.sh: what the real Codex tells the model, with the agent
# host's conventions in its home (core task 01a29f4c). A manual check, never in CI.
#
#   services/agent-host/test/live/codex_conventions.sh [--agent-host-ref REF] [--out DIR]
#
#   --agent-host-ref REF  build the agent host from this commit instead of HEAD.
#                         THE CONTROL: with a commit from before this task the
#                         run must end in RESULT: FAIL, for the conventions.
#   --out DIR             where the logs go (default: a temp dir, printed)
#
# WHAT IS REAL: the agent host's own image under systemd (Dockerfile), its
# daemon, runner and users, the pinned Codex and burrow-cli.
# WHAT IS NOT: core and the model service, one stand-in on 127.0.0.1 in the
# same container (codex_conventions.ts). The agents run on credits with made-up
# keys, so nothing is paid for and no login is needed.
#
# Needs podman and git. Removes its container and image tag at the end.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd -P)"
REF="HEAD" OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --agent-host-ref) REF="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) sed -n '2,18p' "$0"; exit 2 ;;
  esac
done
SHA="$(git -C "$ROOT" rev-parse --verify "$REF^{commit}")"
TREE="$(git -C "$ROOT" rev-parse "$SHA:services/agent-host")"
ID="codex-conventions-$$"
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
timeout 1500 podman exec "$ID" bun run /live/codex_conventions.ts
