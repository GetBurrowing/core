#!/usr/bin/env bash
# credits-refusal-lines-e2e.sh: who reads a line when a credits agent's model
# call is refused (task 01a29c15). Manual check, never in CI. No real provider
# and no money: the gateway is a stub and every credential is fake.
#
#   scripts/credits-refusal-lines-e2e.sh [--case N]... [--ref REF]
#       [--elixir-image IMAGE] [--mix-cache DIR] [--out DIR]
#
#   --case N              1 to 5, repeatable; default all five
#   --ref REF             test core at this commit instead of HEAD, with this
#                         checkout's copy of the rig (for the control on main)
#   --elixir-image IMAGE  Elixir 1.20 / OTP 28 with git, CA certificates and a C
#                         compiler (default docker.io/library/elixir:1.20.4-otp-28)
#   --mix-cache DIR       holds mix/ and hex/, copied in to save downloads
#   --out DIR             where core's full log goes (default: a temp dir, printed)
#
# THE FIVE CASES, each run on its own. The first run compiles core once, which
# takes most of the time; naming several cases in one run shares that.
#
#   1. Two DMs back to back, every route, every code:
#        scripts/credits-refusal-lines-e2e.sh --case 1
#      The control on main, where only the first message of each DM gets a line
#      (the run ends in RESULT: FAIL, which is what the control must show):
#        scripts/credits-refusal-lines-e2e.sh --case 1 --ref origin/main
#      Fetch first and check the commit it prints: origin/main in an old clone,
#      or in a clone of a mirror, can be weeks behind.
#   2. Two people; two messages in one request; the agent's own work:
#        scripts/credits-refusal-lines-e2e.sh --case 2
#   3. 20 messages nobody addressed, then a mention; and, in a second start with
#      REPLY_FAILURE_NOTICE_DEDUPE_S=4, that the limit still expires:
#        scripts/credits-refusal-lines-e2e.sh --case 3
#   4. A provider outage, 30 requests per message, five at once, with
#      NATIVE_REPLY_WATCHDOG_S=5 and NATIVE_REPLY_BUSY_MAX_S=15:
#        scripts/credits-refusal-lines-e2e.sh --case 4
#      Ends with notes on two failures that are not refusals. They are what a
#      person reads today, not checks.
#   5. Two failing agents addressing each other; an answered DM (by a post, and
#      by a reaction) whose tag is still in a later refused request:
#        scripts/credits-refusal-lines-e2e.sh --case 5
#
# READING THE OUTPUT. The first line names the commit under test. Each space is
# printed as its messages, with the id, and under each message the lines it got,
# with the message_id each line carries. `ok` and `FAIL` are the checks. The run
# ends in RESULT: PASS or RESULT: FAIL, and the exit status says the same.
#
# WHAT IS REAL: core's server, chat, routing, delivery, relay, notices, guard and
# watchdog, from a COMMITTED tree. The whole path runs: a post, the router, the
# attention broadcast, the relay over HTTP, the line. WHAT IS NOT: Burrow Cloud's
# gateway (a stub on 127.0.0.1 that counts calls and answers what the case says)
# and the engines (a stand-in that renders the channel tag from the broadcast the
# way burrow-cli's bridge does and calls the relay on the Claude, Codex or Gemini
# route; the Gemini one with real pieces is scripts/gemini-credits-e2e.sh).
# The notice window is the default, 300 s, except in the second half of case 3.
#
# Everything runs in containers on a network of its own with a throwaway
# Postgres, and all of it is removed at the end. Needs podman.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
REF="HEAD" MIX_CACHE="" OUT=""
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
CASES=()

while [ $# -gt 0 ]; do
  case "$1" in
    --case) CASES+=("$2"); shift 2 ;;
    --ref) REF="$2"; shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
[ ${#CASES[@]} -gt 0 ] || CASES=(1 2 3 4 5)
PASSES=()
for c in "${CASES[@]}"; do
  case "$c" in
    3) PASSES+=(3 3-short-window) ;;
    1|2|4|5) PASSES+=("$c") ;;
    *) echo "--case is 1 to 5" >&2; exit 2 ;;
  esac
done
command -v podman >/dev/null || { echo "podman is required" >&2; exit 2; }
SHA="$(git -C "$ROOT" rev-parse --verify "$REF^{commit}")"

ID="credits-lines-e2e-$$"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT" "$WORK/core" "$WORK/rig" "$WORK/mix" "$WORK/hex"
say() { echo "$(date -u +%H:%M:%S) $*"; }

cleanup() {
  rc=$?
  set +e
  podman rm -f "$ID-core" "$ID-pg" >/dev/null 2>&1
  podman network rm -f "$ID" >/dev/null 2>&1
  # Files the containers wrote belong to their root.
  podman unshare rm -rf "$WORK" 2>/dev/null || rm -rf "$WORK"
  say "removed the containers, the network and the work dir; core's log: $OUT/core.log"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

say "core under test: $SHA ($REF)"
say "the rig itself:  $(git -C "$ROOT" rev-parse HEAD)$([ -z "$(git -C "$ROOT" status --porcelain -- scripts)" ] || echo ' plus uncommitted changes')"
say "cases: ${CASES[*]}; compiling core first"
git -C "$ROOT" archive "$SHA" | tar -x -C "$WORK/core"
cp "$ROOT/scripts/credits_refusal_lines_e2e/rig.exs" "$WORK/rig/"
if [ -n "$MIX_CACHE" ]; then cp -a "$MIX_CACHE/mix/." "$WORK/mix/"; cp -a "$MIX_CACHE/hex/." "$WORK/hex/"; fi

podman network create "$ID" >/dev/null
podman run -d --name "$ID-pg" --network "$ID" --network-alias pg -e POSTGRES_PASSWORD=postgres "$PG_IMAGE" >/dev/null

set +e
podman run --name "$ID-core" --network "$ID" \
  -v "$WORK/core:/app:z" -v "$WORK/rig:/rig:z" -v "$WORK/mix:/root/.mix:z" -v "$WORK/hex:/root/.hex:z" \
  -w /app/apps/platform -e MIX_HOME=/root/.mix -e HEX_HOME=/root/.hex -e MIX_ENV=dev -e LANG=C.UTF-8 \
  -e PGHOST=pg -e PGUSER=postgres -e PGPASSWORD=postgres -e PLATFORM_DEV_DATABASE=core -e PORT=4000 \
  "$ELIXIR_IMAGE" bash -c '
    set -euo pipefail
    mix local.hex --force --if-missing >/dev/null; mix local.rebar --force --if-missing >/dev/null
    mix deps.get >/dev/null; mix compile
    until mix ecto.create >/dev/null 2>&1; do sleep 1; done
    mix ecto.migrate
    failed=""
    for pass in "$@"; do
      settings=()
      case "$pass" in
        3-short-window) settings=(REPLY_FAILURE_NOTICE_DEDUPE_S=4) ;;
        4) settings=(NATIVE_REPLY_WATCHDOG_S=5 NATIVE_REPLY_BUSY_MAX_S=15) ;;
      esac
      env E2E_PASS="$pass" "${settings[@]}" mix run --no-start /rig/rig.exs || failed="$failed $pass"
    done
    [ -z "$failed" ] || { echo "E2E failed:$failed"; exit 1; }
    echo "E2E every pass ok"' rig "${PASSES[@]}" 2>&1 | tee "$OUT/core.log" | sed -u -n 's/^E2E \{0,1\}//p'
rc=${PIPESTATUS[0]}
set -e

if [ "$rc" = 0 ] && grep -q '^E2E every pass ok' "$OUT/core.log"; then
  say "RESULT: PASS (core $SHA, cases ${CASES[*]})"
else
  grep -q '^E2E Case .* done:' "$OUT/core.log" || tail -40 "$OUT/core.log"
  say "RESULT: FAIL (core $SHA, cases ${CASES[*]})"
  exit 1
fi
