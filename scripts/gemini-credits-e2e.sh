#!/usr/bin/env bash
# gemini-credits-e2e.sh: a Gemini agent on Burrow credits with every real piece
# but Google (core task 01a29ad3 stage 4). Manual check, never in CI.
#
#   scripts/gemini-credits-e2e.sh --cloud DIR --agent-image IMAGE
#       [--elixir-image IMAGE] [--mix-cache DIR] [--model ID]... [--out DIR]
#
#   --cloud DIR           a burrow-cloud checkout with the metered Gemini route.
#                         Its COMMITTED tree is used.
#   --agent-image IMAGE   the image built from this tree's services/agent-host:
#                         podman build -t IMAGE services/agent-host
#   --elixir-image IMAGE  Elixir 1.20 / OTP 28 with git, CA certificates and a C
#                         compiler (default docker.io/library/elixir:1.20.4-otp-28)
#   --mix-cache DIR       holds mix/ and hex/, copied in to save downloads
#   --model ID            repeatable; default gemini-4-carbon
#   --out DIR             where the logs go (default: a temp dir, printed)
#
# What is real: burrow-cli's bridge and the pi engine at the pins in
# services/agent-host/versions.env; the agent host's own parsing of agent.start
# and its env file; core's chat, relay, guard, MCP server and tool ledger, from
# this checkout's COMMITTED tree; Burrow Cloud's gateway with its request policy,
# holds, prices and ledger. What is not: Google (burrow-cloud's FakeGemini, which
# checks the key but not thought signatures or thinking levels), and the sandbox
# (the bridge starts the engine without one, as it needs a full machine).
#
# Everything runs in containers on a network of its own, with fake credentials
# and a throwaway Postgres, and all of it is removed at the end.
#
# Needs podman. Exit status 0 only when every check passed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
RIG="$ROOT/scripts/gemini_credits_e2e"
CLOUD="" AGENT_IMAGE="" MIX_CACHE="" OUT=""
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
MODELS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --cloud) CLOUD="$2"; shift 2 ;;
    --agent-image) AGENT_IMAGE="$2"; shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --model) MODELS+=("$2"); shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -d "$CLOUD" ] && [ -n "$AGENT_IMAGE" ] || { echo "--cloud and --agent-image are required (see --help)" >&2; exit 2; }
command -v podman >/dev/null || { echo "podman is required" >&2; exit 2; }
[ ${#MODELS[@]} -gt 0 ] || MODELS=(gemini-4-carbon)

ID="gemini-e2e-$$"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT" "$WORK/core" "$WORK/cloud" "$WORK/rig" "$WORK/mix" "$WORK/hex"
say() { echo "$(date -u +%H:%M:%S) [gemini-e2e] $*"; }

cleanup() {
  rc=$?
  set +e
  podman rm -f "$ID-agent" "$ID-core" "$ID-cloud" "$ID-pg" >/dev/null 2>&1
  podman network rm -f "$ID" >/dev/null 2>&1
  # Files the containers wrote belong to their root.
  podman unshare rm -rf "$WORK" 2>/dev/null || rm -rf "$WORK"
  say "removed the containers, the network and the work dir; logs in $OUT"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

git -C "$ROOT" archive HEAD | tar -x -C "$WORK/core"
git -C "$CLOUD" archive HEAD | tar -x -C "$WORK/cloud"
cp "$RIG"/* "$WORK/rig/"
if [ -n "$MIX_CACHE" ]; then cp -a "$MIX_CACHE/mix/." "$WORK/mix/"; cp -a "$MIX_CACHE/hex/." "$WORK/hex/"; fi
cp -a "$WORK/mix" "$WORK/mix2"; cp -a "$WORK/hex" "$WORK/hex2"
say "core $(git -C "$ROOT" rev-parse HEAD)"
say "burrow-cloud $(git -C "$CLOUD" rev-parse HEAD)"
say "agent image $AGENT_IMAGE: burrow $(podman run --rm "$AGENT_IMAGE" burrow --version), pi $(podman run --rm "$AGENT_IMAGE" pi --version 2>/dev/null | tail -1)"

podman network create "$ID" >/dev/null
podman run -d --name "$ID-pg" --network "$ID" --network-alias pg -e POSTGRES_PASSWORD=postgres "$PG_IMAGE" >/dev/null

elixir_run() { # elixir_run <name> <source dir> <workdir> <mix dir> <hex dir> <port> <script>, extra podman args after
  local name="$1" src="$2" dir="$3" mix="$4" hex="$5" port="$6" script="$7"; shift 7
  podman run -d --name "$ID-$name" --network "$ID" --network-alias "$name" \
    -v "$src:/app:z" -v "$WORK/rig:/rig:z" -v "$mix:/root/.mix:z" -v "$hex:/root/.hex:z" -w "$dir" \
    -e MIX_HOME=/root/.mix -e HEX_HOME=/root/.hex -e MIX_ENV=dev -e LANG=C.UTF-8 \
    -e PGHOST=pg -e PGUSER=postgres -e PGPASSWORD=postgres -e PORT="$port" -e E2E_MODELS="${MODELS[*]}" "$@" \
    "$ELIXIR_IMAGE" bash -c "
      set -euo pipefail
      mix local.hex --force --if-missing >/dev/null; mix local.rebar --force --if-missing >/dev/null
      mix deps.get >/dev/null; mix compile >/dev/null
      until mix ecto.create >/dev/null 2>&1; do sleep 1; done
      mix ecto.migrate >/dev/null
      exec mix run --no-start /rig/$script" >/dev/null
}
say "starting Burrow Cloud's gateway and core (two cold compiles)"
elixir_run cloud "$WORK/cloud" /app "$WORK/mix" "$WORK/hex" 4123 cloud.exs \
  -e BURROW_CLOUD_DEV_DATABASE=cloud -e BURROW_CLOUD_FAKE=1 -e BURROW_CLOUD_START_INSTALLS=0 -e BURROW_CLOUD_DEV_LISTEN_ALL=1
elixir_run core "$WORK/core" /app/apps/platform "$WORK/mix2" "$WORK/hex2" 4000 core.exs \
  -e PLATFORM_DEV_DATABASE=core -e PHX_BIND_IP=0.0.0.0 -e AGENT_HOST_CORE_URL=http://core:4000
podman run -d --name "$ID-agent" --network "$ID" -v "$WORK/rig:/rig:z" --entrypoint bun "$AGENT_IMAGE" run /rig/agent.ts >/dev/null

deadline=$(( $(date +%s) + 2400 ))
until [ "$(podman inspect --format '{{.State.Status}}' "$ID-core")" = exited ]; do
  for c in cloud agent pg; do
    [ "$(podman inspect --format '{{.State.Status}}' "$ID-$c")" = running ] || { say "$c stopped early"; break 2; }
  done
  [ "$(date +%s)" -lt "$deadline" ] || { say "timed out"; break; }
  sleep 3
done
for c in cloud core agent; do podman logs "$ID-$c" >"$OUT/$c.log" 2>&1 || true; done
sed -n 's/^E2E //p' "$OUT/core.log"

# The fake credentials, all of them distinctive, are in no log.
leaks=0 searched=0
for f in "$WORK"/rig/secret.*; do
  [ -s "$f" ] || continue
  searched=$((searched + 1))
  # Positive control: the same search finds the value in a file that holds it.
  [ "$(cat "$OUT"/*.log "$f" | grep -cF -f "$f")" != 0 ] || { echo "FAIL  the search cannot find $(basename "$f")"; leaks=1; }
  n="$(cat "$OUT"/*.log | grep -cF -f "$f" || true)"
  [ "$n" = 0 ] || { echo "FAIL  $(basename "$f") is on $n log lines"; leaks=1; }
done
[ "$leaks" = 1 ] || echo "ok    no key or token in the logs of the three ($searched values searched)"

rc="$(podman inspect --format '{{.State.ExitCode}}' "$ID-core")"
if [ "$rc" = 0 ] && [ "$leaks" = 0 ] && grep -q '^E2E DONE' "$OUT/core.log"; then
  say "RESULT: PASS"
else
  say "RESULT: FAIL (core exit $rc)"
  tail -30 "$OUT/core.log"
  exit 1
fi
