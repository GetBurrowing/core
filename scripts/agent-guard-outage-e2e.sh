#!/usr/bin/env bash
# agent-guard-outage-e2e.sh: what people read, and what the guard does, when a
# credits agent's model calls keep failing (task 01a29bff), or find no free
# connection to the gateway (task 01a29e90), or get no answer (task 01a29e21). Manual
# check, never in CI. No real provider and no money: the gateway is a stub on
# 127.0.0.1 and every credential is fake.
#
#   scripts/agent-guard-outage-e2e.sh [--case N]... [--ref REF]
#       [--elixir-image IMAGE] [--mix-cache DIR] [--core-build DIR] [--out DIR]
#       [--subnet A.B.C] [--to-the-cap] [--answer-start SECONDS]
#
#   --case N              1 to 7, silent, silent-claude, silent-kept-alive, slow,
#                         long-pause, one-hangs or unreachable; repeatable;
#                         default 1 to 7
#   --ref REF             test core at this commit instead of HEAD, with this
#                         checkout's rig and agent host (for the control on main)
#   --elixir-image IMAGE  Elixir 1.20 / OTP 28 with git, CA certificates and a C
#                         compiler (default docker.io/library/elixir:1.20.4-otp-28)
#   --mix-cache DIR       holds mix/ and hex/, and maybe rustler_precompiled/ and
#                         elixir_make/, copied in to save downloads
#   --core-build DIR      keep the compiled core here, by the tree of apps/, and
#                         use it again
#   --out DIR             where the logs go (default: a temp dir, printed)
#   --subnet A.B.C        fixed addresses in A.B.C.0/24 instead of names, for a
#                         machine whose containers can't resolve each other's names.
#                         Two runs at once need two subnets.
#   --to-the-cap          silent cases: watch until the no-reply watchdog's 30
#                         minutes are over, not only 2 minutes after the last line,
#                         or 8 minutes when somebody has none
#   --answer-start N      silent cases: the gateway gives a call up itself after N
#                         seconds and says so in its model list, as the real one
#                         does. Without it the stub is an old gateway that never does
#
# THE CASES
#   1. An outage at the default limits. Three people write to ONE Codex agent at
#      once, with the gateway refusing connections, then answering 500. Each reads
#      one line, nobody reads "paused", and after the outage the agent answers.
#      About 8 min. THE CONTROL, a main from before this task (fetch first, and
#      check the commit it prints), must end in RESULT: FAIL with "paused" lines:
#        scripts/agent-guard-outage-e2e.sh --case 1 --ref 89b7c9fff
#   2. The limit for failed calls, scaled down to 40 calls and a 30 s wait,
#      reached in the middle of two Codex turns.
#   3. The same limit at its default, on both routes, with a plain HTTP client:
#      1000 failed calls, then 180 s. 4 to 9 min.
#   4. 61 successful calls in a minute still pause the agent, on both routes.
#   5. Real Claude Code against an agent that waits.
#   6. All 50 connections to the gateway are busy, at the default limits. Eight
#      people write to ONE Codex agent. Each reads one line, nobody reads
#      "paused", transcription and the balance still work, and one free connection
#      is enough for the next message. About 10 min.
#   7. 50 charged calls of one agent end at the same moment, four rounds on each
#      route: the guard's spend has every charge. About 1 min.
#      THE CONTROL for 6 and 7, a main from before task 01a29e90, must end in
#      RESULT: FAIL, with "paused" lines in 6 and sums that are too small in 7:
#        scripts/agent-guard-outage-e2e.sh --case 6 --case 7 --ref ccd7c69f0
#
# A CALL THAT GETS NO ANSWER, at core's real limits (task 01a29e21). Name each one.
#   silent   The gateway takes every request and never answers. Three people write to
#      ONE Codex agent at once, the first again 10 s later. Under each message one
#      line, the last within 330 s; after the agent's wait it answers again. 12 min.
#      THE CONTROL, the commit before that task, must end in RESULT: FAIL: no line
#      within 330 s, and all but the first person have none after 31 min. 40 min:
#        scripts/agent-guard-outage-e2e.sh --case silent --to-the-cap --ref 0ecb3c799
#   silent-claude   The same with Claude Code.
#   silent-kept-alive   The same with Codex, when comments keep coming, and when only
#      "the call was accepted" comes. 25 min.
#   unreachable   The same with Codex, when no connection is ever made. 12 min.
#   slow     Both engines. A first event after 230 s, and an answer that pauses for
#      280 s in the middle: answered from that one request, no line. 15 min.
#   long-pause   A measurement. An answer pauses for 400 s: when do the engines end the
#      stream, what do they send then, and what becomes of the first call? The same
#      with keep-alives during the pause. 17 min.
#   one-hangs   One call hangs while the agent answers somebody else: it doesn't
#      begin to wait. 7 min.
#
# RUN IT AGAIN when CODEX_VERSION, CLAUDE_CODE_VERSION or BURROW_CLI_REF in
# services/agent-host/versions.env changes: the limit's size and what people read
# rest on how those retry and what they post. Cases 6 and 7 also when Req or Finch
# in apps/platform/mix.lock changes: core knows a full pool by Finch's text. And
# silent, silent-claude and slow, as when a line comes rests on how long the engines
# wait and on how they try again.
#
# READING THE OUTPUT. The first lines name the commit under test and the
# versions. `ok` and `FAIL` are the checks, `time` a measurement with the
# machine's load. Under a space, `agent:` is what the agent posted (burrow-cli's
# line for a failed turn, or an answer) and `core:` core's own line. The run ends
# in RESULT: PASS or RESULT: FAIL, and the exit status says the same.
#
# WHAT IS REAL: core's dev server from a COMMITTED tree, its relay, guard, chat
# and routing; the agent host's own image under systemd, with the pinned
# burrow-cli, Codex and Claude Code. WHAT IS NOT: Burrow Cloud's gateway, and in
# cases 3 to 7 the plain client that makes the many calls. In case 4 Resume is
# the call the admin page makes, not a click.
#
# Everything runs in containers on a network of its own with a throwaway
# Postgres; the providers' names lead to 127.0.0.1 in the agents' container, where
# a small stand-in tells Claude Code that channels are switched on.
# All of it is removed at the end, except the logs. Needs podman, and the
# network for the image's tools and the agents' channel plugin.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
REF="HEAD" MIX_CACHE="" CORE_BUILD="" OUT="" SUBNET="" TO_THE_CAP="" ANSWER_START=""
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
CASES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --case) CASES+=("$2"); shift 2 ;;
    --ref) REF="$2"; shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --core-build) CORE_BUILD="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --subnet) SUBNET="$2"; shift 2 ;;
    --to-the-cap) TO_THE_CAP=1; shift ;;
    --answer-start) ANSWER_START="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
[ ${#CASES[@]} -gt 0 ] || CASES=(1 2 3 4 5 6 7)
for c in "${CASES[@]}"; do case "$c" in [1-7]|silent|silent-claude|silent-kept-alive|slow|long-pause|one-hangs|unreachable) ;; *) echo "unknown case: $c (see --help)" >&2; exit 2 ;; esac; done
command -v podman >/dev/null || { echo "podman is required" >&2; exit 2; }
SHA="$(git -C "$ROOT" rev-parse --verify "$REF^{commit}")"
CORE_KEY="$(git -C "$ROOT" rev-parse "$SHA:apps")"
AH_TREE="$(git -C "$ROOT" rev-parse HEAD:services/agent-host)"

ID="guard-outage-e2e-$$"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT" "$WORK/core" "$WORK/ah" "$WORK/rig" "$WORK/mix" "$WORK/hex" "$WORK/cache"
say() { echo "$(date -u +%H:%M:%S) $*"; }
load() { echo "$(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null), cpu avg60 $(sed -n 's/^some.*avg60=\([0-9.]*\).*/\1/p' /proc/pressure/cpu 2>/dev/null)"; }

# Files a container wrote belong to its root: under rootless podman, a uid of the user's own range.
as_container_root() { if [ "$(id -u)" = 0 ]; then "$@"; else podman unshare "$@"; fi; }

cleanup() {
  rc=$?
  set +e
  podman logs "$ID-core" >"$OUT/core.log" 2>&1
  podman exec "$ID-ah" journalctl --no-pager -o short-iso -u 'burrow-agent*' >"$OUT/agent-host.log" 2>/dev/null
  podman rm -f -t 5 "$ID-ah" "$ID-core" "$ID-pg" >/dev/null 2>&1
  podman network rm -f "$ID" >/dev/null 2>&1
  podman rmi "localhost/$ID-ah" >/dev/null 2>&1
  as_container_root rm -rf "$WORK"
  say "removed the containers, the network, the image tag and the work dir; logs: $OUT"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

say "core under test: $SHA ($REF)"
say "the rig itself:  $(git -C "$ROOT" rev-parse HEAD)$([ -z "$(git -C "$ROOT" status --porcelain -- scripts)" ] || echo ' plus uncommitted changes'), agent host tree $AH_TREE"
say "cases: ${CASES[*]}; load $(load)"
git -C "$ROOT" archive HEAD services/agent-host | tar -x -C "$WORK/ah"
cp "$ROOT"/scripts/agent_guard_outage_e2e/{core_rig.exs,anthropic_flags.ts} "$WORK/rig/"

say "building the agent host's image"
podman build --build-arg "AGENT_HOST_TREE=$AH_TREE" -t "localhost/$ID-ah" "$WORK/ah/services/agent-host" >"$OUT/build.log" 2>&1 ||
  { tail -20 "$OUT/build.log"; say "RESULT: FAIL (the image did not build)"; exit 1; }
say "$(podman run --rm --name "$ID-versions" --entrypoint sh "localhost/$ID-ah" -c \
  '. /opt/burrow/agent-host/versions.env; echo "$(codex --version), Claude Code $(claude --version), burrow-cli $(burrow --version) ($BURROW_CLI_REF)"')"

core_args=(-v "$WORK/core:/app:z" -v "$WORK/rig:/rig:z" -v "$WORK/mix:/root/.mix:z" -v "$WORK/hex:/root/.hex:z" -v "$WORK/cache:/root/.cache:z"
  -w /app/apps/platform -e MIX_HOME=/root/.mix -e HEX_HOME=/root/.hex -e MIX_ENV=dev -e LANG=C.UTF-8)
if [ -n "$CORE_BUILD" ] && [ -f "$CORE_BUILD/$CORE_KEY.tar" ]; then
  say "core: compiled before, from $CORE_BUILD"
  as_container_root tar -x -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.tar"
else
  say "compiling core"
  git -C "$ROOT" archive "$SHA" | tar -x -C "$WORK/core"
  if [ -n "$MIX_CACHE" ]; then cp -a "$MIX_CACHE/mix/." "$WORK/mix/"; cp -a "$MIX_CACHE/hex/." "$WORK/hex/"; fi
  for d in rustler_precompiled elixir_make; do [ -z "$MIX_CACHE" ] || [ ! -d "$MIX_CACHE/$d" ] || cp -a "$MIX_CACHE/$d" "$WORK/cache/"; done
  podman run --rm --name "$ID-build" "${core_args[@]}" "$ELIXIR_IMAGE" bash -c '
    set -e
    mix local.hex --force --if-missing; mix local.rebar --force --if-missing; mix deps.get; mix compile' >"$OUT/compile.log" 2>&1 ||
    { tail -20 "$OUT/compile.log"; say "RESULT: FAIL (core did not compile)"; exit 1; }
  if [ -n "$CORE_BUILD" ]; then
    mkdir -p "$CORE_BUILD"
    as_container_root tar -c -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.$$" core mix hex cache
    mv "$CORE_BUILD/$CORE_KEY.$$" "$CORE_BUILD/$CORE_KEY.tar"
  fi
fi

TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
# How the containers find each other: by name, or by fixed addresses.
NET=() NAMES=() PG_AT=(--network-alias pg) CORE_AT=(--network-alias core-platform)
if [ -n "$SUBNET" ]; then
  NET=(--disable-dns --subnet "$SUBNET.0/24") PG_AT=(--ip "$SUBNET.11") CORE_AT=(--ip "$SUBNET.10")
  NAMES=(--add-host "pg:$SUBNET.11" --add-host "core-platform:$SUBNET.10")
fi
podman network create "${NET[@]}" "$ID" >/dev/null
podman run -d --name "$ID-pg" --network "$ID" "${PG_AT[@]}" --tmpfs /var/lib/postgresql/data -e POSTGRES_PASSWORD=postgres "$PG_IMAGE" \
  -c fsync=off -c synchronous_commit=off -c full_page_writes=off >/dev/null
# k8s-file: journald, the default, drops lines when core's log comes fast.
podman run -d --log-driver k8s-file --name "$ID-core" --network "$ID" "${CORE_AT[@]}" "${NAMES[@]}" "${core_args[@]}" \
  -e PGHOST=pg -e PGUSER=postgres -e PGPASSWORD=postgres -e PLATFORM_DEV_DATABASE=core -e PORT=4000 -e PHX_BIND_IP=0.0.0.0 \
  -e AGENT_HOST_TOKEN="$TOKEN" -e AGENT_HOST_CORE_URL=http://core-platform:4000 -e "E2E_CASES=${CASES[*]}" \
  -e "E2E_TO_THE_CAP=$TO_THE_CAP" -e "E2E_ANSWER_START_S=$ANSWER_START" \
  "$ELIXIR_IMAGE" bash -c '
    until mix ecto.create >/dev/null 2>&1; do sleep 1; done
    mix ecto.migrate && exec mix run --no-start /rig/core_rig.exs' >/dev/null

providers=()
for h in api.anthropic.com platform.claude.com console.anthropic.com claude.ai claude.com api.openai.com auth.openai.com chatgpt.com; do providers+=(--add-host "$h:127.0.0.1"); done
podman run -d --name "$ID-ah" --network "$ID" --systemd=always "${NAMES[@]}" "${providers[@]}" \
  -e AGENT_HOST_TOKEN="$TOKEN" -e BURROW_CORE_URL=http://core-platform:4000 "localhost/$ID-ah" >/dev/null
podman cp "$WORK/rig/anthropic_flags.ts" "$ID-ah:/opt/burrow/anthropic_flags.ts"
podman exec -d "$ID-ah" bun run /opt/burrow/anthropic_flags.ts

set +e
podman logs -f "$ID-core" 2>&1 | sed -u -n 's/^E2E \{0,1\}//p' | while IFS= read -r line; do say "$line"; done
rc="$(podman wait "$ID-core")"
set -e
if [ "$rc" = 0 ] && podman logs "$ID-core" 2>&1 | grep -q '^E2E ALL PASSED'; then
  say "RESULT: PASS (core $SHA, cases ${CASES[*]}) [load $(load)]"
else
  podman logs "$ID-core" 2>&1 | grep -q '^E2E .*checks FAILED' || podman logs --tail 40 "$ID-core" 2>&1
  say "RESULT: FAIL (core $SHA, cases ${CASES[*]}) [load $(load)]"
  exit 1
fi
