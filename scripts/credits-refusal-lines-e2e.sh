#!/usr/bin/env bash
# credits-refusal-lines-e2e.sh: who reads a line when a credits agent's model
# call is refused (task 01a29c15) or fails (task 01a29c1b), or its answers are cut
# off (tasks 01a29e0c, 01a29e24 and 01a2ad97-697c). Manual check, never in CI. No real provider and
# no money: the gateway is a stub and every credential is fake.
#
#   scripts/credits-refusal-lines-e2e.sh [--case N]... [--ref REF]
#       [--only NAMES] [--elixir-image IMAGE] [--mix-cache DIR] [--out DIR]
#       [--subnet A.B.C] [--calm PERCENT]
#
#   --case N              1 to 16, repeatable; default 1 to 7, 10 and 12
#   --only NAMES          cases 8, 9, 11, 13 and 16: only the agents of these names, such as
#                         Ada,Cleo; to repeat one, never as the result of a case
#   --ref REF             test core at this commit instead of HEAD, with this
#                         checkout's copy of the rig (for the control on main)
#   --elixir-image IMAGE  Elixir 1.20 / OTP 28 with git, CA certificates and a C
#                         compiler (default docker.io/library/elixir:1.20.4-otp-28)
#   --mix-cache DIR       holds mix/ and hex/, copied in to save downloads
#   --out DIR             where core's full log goes (default: a temp dir, printed)
#   --subnet A.B.C        fixed addresses in A.B.C.0/24 instead of names, for a
#                         machine whose containers can't resolve each other's names.
#                         Two runs at once need two subnets.
#   --calm PERCENT        before each case wait, up to 8 minutes, until the
#                         processors' pressure ("some avg60") is below this
#
# THE CASES, each run on its own. The first run compiles core once, which
# takes most of the time; naming several cases in one run shares that.
#
#   1. Two DMs back to back, both routes, every code:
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
#      Ends with notes on two failures that are not refusals. Cases 6 and 7 are
#      the checks for those.
#   5. Two failing agents addressing each other; an answered DM (by a post, and
#      by a reaction) whose tag is still in a later refused request:
#        scripts/credits-refusal-lines-e2e.sh --case 5
#      A case may be named several times: --case 6 --case 6 --case 6
#   6. FAILED calls (task 01a29c1b): the gateway down, a provider's own 400 and
#      500, provider_error at 502, 401, 402 and 429, and a refusal beside them.
#      One explanation per message, when it comes relative to the engine's last
#      try, and no "is busy" after it. With NATIVE_REPLY_WATCHDOG_S=2 and
#      NATIVE_REPLY_BUSY_MAX_S=25. The engines retry as the real ones were
#      measured to, on a scale of 1 to 10, and so do core's limits (the 5 s after a
#      400 are only halved):
#        scripts/credits-refusal-lines-e2e.sh --case 6
#      The control on main from before that task ends in RESULT: FAIL: on the
#      Claude route no line comes after the last try, only the watchdog's at its
#      limit, and "is busy" is said after a refusal's line:
#        scripts/credits-refusal-lines-e2e.sh --case 6 --ref 89b7c9fff
#      What case 6 allows in time depends on the machine: "right after" the last try
#      is 1.5 s plus the time that try took, and the number of tries is however many
#      fit in before core's limit. How many lines there are, and their order, does not.
#      Busy: a check that ran while the line was being saved may still say it, but a
#      second after core's line the last word must be clear, and it stays so.
#   7. Who is told and who is not: a try that succeeds after failures; messages
#      that queue behind a failing turn; the agent's own work. Settings of case 6:
#        scripts/credits-refusal-lines-e2e.sh --case 7
#   8. REAL Claude Code at core's real limits: 502 for every call, with a second
#      person writing meanwhile; a 400; three 502 and then an answer; answers that
#      all break off; a provider's 401. Prints the time of every request and line.
#      About 15 min:
#        scripts/credits-refusal-lines-e2e.sh --case 8
#   9. REAL Codex, and streams that break partway. About 4 min:
#        scripts/credits-refusal-lines-e2e.sh --case 9
#
#  10. Answers that were CUT OFF at the output limit (task 01a29e0c): four in a
#      row, in thinking or in text; three and then a good one; after a reply; half a
#      file write; two people on one turn; a message in the middle; the agent's own
#      work; a refusal by the guard after one; the Codex route. Settings of case 6:
#        scripts/credits-refusal-lines-e2e.sh --case 10
#      The control on the commit before that task ends in RESULT: FAIL: after four
#      cut answers no line comes, only the watchdog's at its limit:
#        scripts/credits-refusal-lines-e2e.sh --case 10 --ref c006e6d94
#  11. REAL Claude Code and cut-off answers, at core's real limits. First a second
#      person who writes in the middle of the turn, twice; then four cut answers,
#      three and a good one, a reply first, a reply and a tool first, five file writes
#      and a good answer, eight (core ends that turn after the sixth, case 13), and a
#      compaction. Prints the longest pause after a cut answer. About 20 min:
#        scripts/credits-refusal-lines-e2e.sh --case 11
#  12. Turns that core ENDS ITSELF (task 01a29e24): after 6 cut answers in a row, or
#      20 for one message. File writes, whole tool calls, a good answer after five,
#      two people, a message in the middle, the agent's own work, the messages after the
#      end, a restart of the limit, where it meets the silence rule of case 10, broken
#      streams and the Codex route, with NATIVE_REPLY_WATCHDOG_S=2 and
#      NATIVE_REPLY_BUSY_MAX_S=40. Then, in a second start with 300: cut and good calls
#      in turn, and a long job that is never ended. About 5 min:
#        scripts/credits-refusal-lines-e2e.sh --case 12
#      The control on the commit before that task ends in RESULT: FAIL: core ends no
#      turn, and only the watchdog posts, at its limit:
#        scripts/credits-refusal-lines-e2e.sh --case 12 --ref dc9a9b2df
#  13. REAL Claude Code and turns that core ends, at core's real limits: file writes
#      and the two messages after them; a second person in the middle; a compaction in
#      the row, with a good and with a cut summary, one that begins the next turn, and
#      one that keeps only the second person's tag; a sub-agent; both rules meeting; the 20 for one message. Prints every request and
#      how each turn ended. About 25 min:
#        scripts/credits-refusal-lines-e2e.sh --case 13
#  14. REAL Claude Code, then real Codex, refused in the middle of a turn (task
#      01a29e21): after "I'll read it" and a tool; the same, but the third try
#      succeeds; after the whole answer; and two people, one with an answer. After
#      each, the next message is answered. --case 14-codex runs only Codex:
#        scripts/credits-refusal-lines-e2e.sh --case 14
#  15. The same two engines and EVERY kind of refusal, one message each: exactly
#      one sentence, and the next message is answered. Core's
#      own 413 and 400 are not in it: they tell nobody until the change after #538:
#        scripts/credits-refusal-lines-e2e.sh --case 15
#  16. REAL Codex and answers that are cut at the output limit (task 01a2ad97-697c): in
#      the thinking, in a text, in a tool call, each with the message after it; a whole
#      tool call and then half of one, counted by what the tools wrote; a whole one in
#      every answer, until core ends the turn; and another reason than the limit. About
#      15 min:
#        scripts/credits-refusal-lines-e2e.sh --case 16
#      The control on the commit before that task ends in RESULT: FAIL: six calls for
#      each, and the whole tool call runs six times:
#        scripts/credits-refusal-lines-e2e.sh --case 16 --ref 3fd48bdf5
#
# RUN 8, 9, 11 AND 13 TO 16 AGAIN when CLAUDE_CODE_VERSION, CODEX_VERSION or BURROW_CLI_REF
# in services/agent-host/versions.env changes, and 12 with the latter two, as Codex
# ends a turn of cut answers itself. When core's line comes rests on how
# Claude Code retries, on it obeying `x-should-retry: false`, and on it asking again
# at once after a cut-off answer.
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
# way burrow-cli's bridge does and calls the relay on the Claude or Codex route).
# In cases 8, 9, 11 and 13 to 16 the engines are real too: the agent host's own image, with the
# pinned burrow-cli, Claude Code and Codex, started by core. There the providers'
# names lead to 127.0.0.1, where a small stand-in tells Claude Code that channels
# are switched on (scripts/agent_guard_outage_e2e/anthropic_flags.ts).
# The notice window is the default, 300 s, except in the second half of case 3.
#
# Everything runs in containers on a network of its own with a throwaway
# Postgres in memory, and all of it is removed at the end. Needs podman, and for the
# real engines the network, for the image's tools and the agents' channel plugin.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
REF="HEAD" MIX_CACHE="" OUT="" REAL="" COMPACT="" ONLY="" AGENTS="" SUBNET="" CALM=""
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
CASES=()

while [ $# -gt 0 ]; do
  case "$1" in
    --case) CASES+=("$2"); shift 2 ;;
    --ref) REF="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --subnet) SUBNET="$2"; shift 2 ;;
    --calm) CALM="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
[ ${#CASES[@]} -gt 0 ] || CASES=(1 2 3 4 5 6 7 10 12)
PASSES=()
for c in "${CASES[@]}"; do
  case "$c" in
    3) PASSES+=(3 3-short-window) ;;
    12) PASSES+=(12 12-long) ;;
    1|2|4|5|6|7|10) PASSES+=("$c") ;;
    8|9|16) PASSES+=("$c"); REAL=1 ;;
    11|13) PASSES+=("$c"); REAL=1 COMPACT=1 ;;
    14) PASSES+=(14 14-codex); REAL=1 ;;
    15) PASSES+=(15 15-codex); REAL=1 ;;
    14-codex) PASSES+=("$c"); REAL=1 ;;
    15-codex) PASSES+=("$c"); REAL=1 ;;
    *) echo "--case is 1 to 16" >&2; exit 2 ;;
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
  # Also when the run is interrupted: it may still wait for core to say something.
  [ -z "$AGENTS" ] || kill "$AGENTS" 2>/dev/null
  [ -z "$REAL" ] || podman exec "$ID-ah" journalctl --no-pager -o short-iso -u 'burrow-agent*' >"$OUT/agent-host.log" 2>/dev/null
  podman rm -f -t 5 "$ID-ah" "$ID-core" "$ID-pg" >/dev/null 2>&1
  podman network rm -f "$ID" >/dev/null 2>&1
  [ -z "$REAL" ] || podman rmi "localhost/$ID-ah" >/dev/null 2>&1
  # Files the containers wrote belong to their root.
  podman unshare rm -rf "$WORK" 2>/dev/null || rm -rf "$WORK"
  say "removed the containers, the network and the work dir; core's log: $OUT/core.log"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

say "core under test: $SHA ($REF)"
say "the rig itself:  $(git -C "$ROOT" rev-parse HEAD)$([ -z "$(git -C "$ROOT" status --porcelain -- scripts)" ] || echo ' plus uncommitted changes')"
say "cases: ${CASES[*]}${ONLY:+, only $ONLY}; compiling core first"
git -C "$ROOT" archive "$SHA" | tar -x -C "$WORK/core"
cp "$ROOT"/scripts/credits_refusal_lines_e2e/{rig,real_engines}.exs "$WORK/rig/"
if [ -n "$MIX_CACHE" ]; then cp -a "$MIX_CACHE/mix/." "$WORK/mix/"; cp -a "$MIX_CACHE/hex/." "$WORK/hex/"; fi

# One made-up key for the whole run: every case starts core again, and it can't read
# what the case before stored with another.
VAULT_KEY="$(head -c 32 /dev/urandom | base64 | tr -d '\n')"
TOKEN="" CORE_ENV=()
if [ -n "$REAL" ]; then
  . "$ROOT/services/agent-host/versions.env"
  say "building the agent host's image"
  mkdir -p "$WORK/ah"
  git -C "$ROOT" archive HEAD services/agent-host | tar -x -C "$WORK/ah"
  podman build --build-arg "AGENT_HOST_TREE=$(git -C "$ROOT" rev-parse HEAD:services/agent-host)" \
    -t "localhost/$ID-ah" "$WORK/ah/services/agent-host" >"$OUT/build.log" 2>&1 ||
    { tail -20 "$OUT/build.log"; say "RESULT: FAIL (the image did not build)"; exit 1; }
  have="$(podman run --rm --name "$ID-versions" --entrypoint sh "localhost/$ID-ah" -c 'claude --version; codex --version')"
  say "real engines: $(echo "$have" | paste -sd ' '); pinned: Claude Code $CLAUDE_CODE_VERSION, Codex $CODEX_VERSION, burrow-cli $BURROW_CLI_REF"
  case "$have" in "$CLAUDE_CODE_VERSION "*"codex-cli $CODEX_VERSION"*) ;; *) say "RESULT: FAIL (not the pinned versions)"; exit 1 ;; esac
  TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  CORE_ENV=(-e PHX_BIND_IP=0.0.0.0 -e "AGENT_HOST_TOKEN=$TOKEN" -e AGENT_HOST_CORE_URL=http://core-platform:4000)
fi

# How the containers find each other: by name, or by fixed addresses.
NET=() NAMES=() PG_AT=(--network-alias pg) CORE_AT=(--network-alias core-platform)
if [ -n "$SUBNET" ]; then
  NET=(--disable-dns --subnet "$SUBNET.0/24") PG_AT=(--ip "$SUBNET.11") CORE_AT=(--ip "$SUBNET.10")
  NAMES=(--add-host "pg:$SUBNET.11" --add-host "core-platform:$SUBNET.10")
fi

# The agents' container, once core says so.
start_agents() {
  until grep -q '^E2E the agents. container can start' "$OUT/core.log" 2>/dev/null; do sleep 1; done
  hosts=()
  for h in api.anthropic.com platform.claude.com console.anthropic.com claude.ai claude.com api.openai.com auth.openai.com chatgpt.com; do hosts+=(--add-host "$h:127.0.0.1"); done
  podman run -d --name "$ID-ah" --network "$ID" --systemd=always "${NAMES[@]}" "${hosts[@]}" \
    -e "AGENT_HOST_TOKEN=$TOKEN" -e BURROW_CORE_URL=http://core-platform:4000 "localhost/$ID-ah" >/dev/null
  podman cp "$ROOT/scripts/agent_guard_outage_e2e/anthropic_flags.ts" "$ID-ah:/opt/burrow/anthropic_flags.ts"
  podman exec -d "$ID-ah" bun run /opt/burrow/anthropic_flags.ts >/dev/null
  [ -n "$COMPACT" ] || return 0
  # For agents started once a case asks for it: Claude Code compacts at a tenth of
  # its context.
  # With a file of managed settings it wants channels allowed there as well.
  until grep -q '^E2E .* needs an early compaction' "$OUT/core.log" 2>/dev/null; do sleep 1; done
  podman exec "$ID-ah" sh -c 'mkdir -p /etc/claude-code &&
    echo "{\"channelsEnabled\":true,\"env\":{\"CLAUDE_AUTOCOMPACT_PCT_OVERRIDE\":\"10\"}}" >/etc/claude-code/managed-settings.json'
}

podman network create "${NET[@]}" "$ID" >/dev/null
# In memory: it is thrown away, and a rig must not wear down the machine's disk.
podman run -d --name "$ID-pg" --network "$ID" "${PG_AT[@]}" -e POSTGRES_PASSWORD=postgres \
  --tmpfs /var/lib/postgresql/data "$PG_IMAGE" \
  -c fsync=off -c synchronous_commit=off -c full_page_writes=off >/dev/null

if [ -n "$REAL" ]; then start_agents & AGENTS=$!; fi
set +e
podman run --name "$ID-core" --network "$ID" "${CORE_AT[@]}" "${NAMES[@]}" "${CORE_ENV[@]}" \
  -v "$WORK/core:/app:z" -v "$WORK/rig:/rig:z" -v "$WORK/mix:/root/.mix:z" -v "$WORK/hex:/root/.hex:z" \
  -w /app/apps/platform -e MIX_HOME=/root/.mix -e HEX_HOME=/root/.hex -e MIX_ENV=dev -e LANG=C.UTF-8 \
  -e PGHOST=pg -e PGUSER=postgres -e PGPASSWORD=postgres -e PLATFORM_DEV_DATABASE=core -e PORT=4000 \
  -e "E2E_ONLY=$ONLY" -e "CALM=$CALM" \
  -e "VAULT_MASTER_KEY=$VAULT_KEY" "$ELIXIR_IMAGE" bash -c '
    set -euo pipefail
    mix local.hex --force --if-missing >/dev/null; mix local.rebar --force --if-missing >/dev/null
    mix deps.get >/dev/null; nice -n 10 mix compile
    until mix ecto.create >/dev/null 2>&1; do sleep 1; done
    mix ecto.migrate
    failed=""
    pressure() { sed -n "s/^some.*avg60=\([0-9]*\).*/\1/p" /proc/pressure/cpu 2>/dev/null || true; }
    for pass in "$@"; do
      p="$(pressure)"
      for _ in $(seq 160); do
        [ -n "$CALM" ] && [ "${p:-0}" -ge "$CALM" ] || break
        sleep 3; p="$(pressure)"
      done
      echo "E2E "; echo "E2E processors before case $pass: some avg60=${p:-unknown}"
      settings=()
      case "$pass" in
        3-short-window) settings=(REPLY_FAILURE_NOTICE_DEDUPE_S=4) ;;
        4) settings=(NATIVE_REPLY_WATCHDOG_S=5 NATIVE_REPLY_BUSY_MAX_S=15) ;;
        6|7|10) settings=(NATIVE_REPLY_WATCHDOG_S=2 NATIVE_REPLY_BUSY_MAX_S=25) ;;
        12) settings=(NATIVE_REPLY_WATCHDOG_S=2 NATIVE_REPLY_BUSY_MAX_S=40) ;;
        12-long) settings=(NATIVE_REPLY_WATCHDOG_S=2 NATIVE_REPLY_BUSY_MAX_S=300) ;;
      esac
      env E2E_PASS="$pass" "${settings[@]}" mix run --no-start /rig/rig.exs || failed="$failed $pass"
      echo "E2E processors after case $pass: some avg60=$(pressure)"
    done
    [ -z "$failed" ] || { echo "E2E failed:$failed"; exit 1; }
    echo "E2E every pass ok"' rig "${PASSES[@]}" 2>&1 | tee "$OUT/core.log" | sed -u -n 's/^E2E \{0,1\}//p'
rc=${PIPESTATUS[0]}
# Stands in every provider's text the stub sends (Rig.Cloud).
if grep -q 'PROVIDER-TEXT-7f3a' "$OUT/core.log"; then say "FAIL a provider's own text is in core's log"; rc=1; fi
set -e

if [ "$rc" = 0 ] && grep -q '^E2E every pass ok' "$OUT/core.log"; then
  say "RESULT: PASS (core $SHA, cases ${CASES[*]}${ONLY:+, only $ONLY})"
else
  grep -q '^E2E Case .* done:' "$OUT/core.log" || tail -40 "$OUT/core.log"
  say "RESULT: FAIL (core $SHA, cases ${CASES[*]}${ONLY:+, only $ONLY})"
  exit 1
fi
