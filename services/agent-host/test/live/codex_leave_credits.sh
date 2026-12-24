#!/usr/bin/env bash
# codex_leave_credits.sh: a Codex agent goes from Burrow credits to its own
# login and back, twice (core task 01a2a006). A manual check, never in CI.
#
#   services/agent-host/test/live/codex_leave_credits.sh [--agent-host-ref REF] [--older-ref REF] [--out DIR]
#
#   --older-ref REF       also: agents started by the agent host of this commit
#                         (one from before login_kind), then the host updated under
#                         them. Without it that part is NOT RUN.
#   --agent-host-ref REF  build the agent host from this commit instead of HEAD.
#                         THE CONTROL: with a commit from before this task the
#                         run must end in RESULT: FAIL, at the first sign-in.
#   --out DIR             where the logs go (default: a temp dir, printed)
#
# WHAT IS REAL: the agent host's own image under systemd (Dockerfile), its
# daemon, runner and users, the pinned Codex and burrow-cli, and OpenAI's
# sign-in host, which is asked for a one-time code. Nobody enters that code.
# WHAT IS NOT: core and every model service, one stand-in on 127.0.0.1 in the
# same container (codex_leave_credits.ts). Every key is made up.
#
# Needs podman and git. Removes its container and image tag at the end. Its
# output holds no key, sign-in link or code: only whether each was there.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd -P)"
REF="HEAD" OLDER="" OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --agent-host-ref) REF="$2"; shift 2 ;;
    --older-ref) OLDER="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) sed -n '2,27p' "$0"; exit 2 ;;
  esac
done
SHA="$(git -C "$ROOT" rev-parse --verify "$REF^{commit}")"
TREE="$(git -C "$ROOT" rev-parse "$SHA:services/agent-host")"
ID="leave-credits-$$"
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
mkdir -p "$WORK/older"
[ -z "$OLDER" ] || git -C "$ROOT" archive "$(git -C "$ROOT" rev-parse --verify "$OLDER^{commit}")" services/agent-host/src | tar -x -C "$WORK/older" --strip-components=2
timeout 1500 podman build --build-arg "AGENT_HOST_TREE=$TREE" -t "localhost/$ID" "$WORK/services/agent-host" >"$OUT/build.log" 2>&1 ||
  { tail -20 "$OUT/build.log"; echo "RESULT: FAIL (the image was not built)"; exit 1; }
podman run -d --name "$ID" --systemd=always --tmpfs /run --tmpfs /tmp \
  -e BURROW_CORE_URL=http://127.0.0.1:4000 -e AGENT_HOST_TOKEN=made-up-agent-host-token \
  -v "$ROOT/services/agent-host/test/live:/live:ro" -v "$WORK/older:/older:ro" "localhost/$ID" >/dev/null
timeout 1500 podman exec "$ID" bun run /live/codex_leave_credits.ts
