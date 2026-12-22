#!/usr/bin/env bash
# deleted-agent-stop-e2e.sh: the unit of a deleted agent stops on a real systemd
# and stays stopped, however its first stop was lost, and an agent this core
# never knew is left alone (task 01a29e24). Manual check, never in CI. No real
# CLI, no provider call, no real key.
#
#   scripts/deleted-agent-stop-e2e.sh [--control REF | --mutant all-ids]
#       [--elixir-image IMAGE] [--mix-cache DIR] [--core-build DIR] [--out DIR]
#
#   --control REF         only check 0, with core at REF, a main from before this
#                         task: the unit must STILL be up 60 s after the delete
#   --mutant all-ids      core with DeletedAgents.deleted_ids/1 answering every id
#                         it is asked about: must end in FAIL at check 7
#   --elixir-image IMAGE  Elixir 1.20 / OTP 28 with git, CA certificates and a C
#                         compiler (default docker.io/library/elixir:1.20.4-otp-28)
#   --mix-cache DIR       holds mix/ and hex/, and maybe rustler_precompiled/ and
#                         elixir_make/, copied in to save downloads
#   --core-build DIR      keep the compiled core here, by the tree of apps/, and
#                         use it again
#   --out DIR             where the logs go (default: a temp dir, printed)
#
# THE CHECKS (about 12 min after the builds)
#   1. Delete while running: the unit is down, its processes are gone, one record.
#   2. Then restart the host service, then the container (a machine reboot): still
#      down 60 s after the host joined.
#   3. Delete while the host service is down and its agents run on: stopped after
#      it joins.
#   4. The same, with core restarted between the delete and the host's return.
#   5. An ENABLED unit (what an adopted agent has), deleted with the host down,
#      then a reboot: the unit comes up at boot and is stopped after the join.
#   6. A live agent keeps its MainPID through all of it; after a reboot core
#      starts it again.
#   7. An active, enabled unit for an id core never knew: the same MainPID, up
#      again after a reboot, and core never sends a command for it.
# Checks 6 and 7 are looked at after every step. The run ends at the first check
# that fails, in RESULT: FAIL and a non-zero exit.
#
# MEASURED, not checked: a user timer the deleted agent made for itself. The host
# turns on lingering for its agents, so that timer outlives the agent's unit.
#
# WHAT IS REAL: core's dev server from a COMMITTED tree, on its own Postgres; its
# delete, record and retry; the agent host's own image, daemon and units under
# systemd. WHAT IS NOT: the `burrow` command, which is the stub from
# services/agent-host/test/isolation, so the engine in the unit is a sleep. Two
# units get their runtime dir at boot from tmpfiles.d, so that they stay up after
# a reboot; without it such a unit starts, fails and is tried again.
#
# Everything runs in containers on a network of its own, named after the task and
# this process, and is removed by exact name at the end, except the logs.
# Needs podman, and the network for the image's tools.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
CONTROL="" MUTANT="" MIX_CACHE="" CORE_BUILD="" OUT=""
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
while [ $# -gt 0 ]; do
  case "$1" in
    --control) CONTROL="$2"; shift 2 ;;
    --mutant) MUTANT="$2"; shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --core-build) CORE_BUILD="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
case "$MUTANT" in ""|all-ids) ;; *) echo "unknown mutant $MUTANT" >&2; exit 2 ;; esac
[ -z "$CONTROL" ] || [ -z "$MUTANT" ] || { echo "--control and --mutant don't go together" >&2; exit 2; }
command -v podman >/dev/null || { echo "podman is required" >&2; exit 2; }
SHA="$(git -C "$ROOT" rev-parse --verify "${CONTROL:-HEAD}^{commit}")"
CORE_KEY="$(git -C "$ROOT" rev-parse "$SHA:apps")${MUTANT:+-$MUTANT}"
AH_TREE="$(git -C "$ROOT" rev-parse HEAD:services/agent-host)"

ID="01a29e24-2f0a-7000-b4c3-694e5481a69c-stop-e2e-$$"
AH="$ID-ah" CORE="$ID-core" PG="$ID-pg"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT" "$WORK/core" "$WORK/ah" "$WORK/rig" "$WORK/mix" "$WORK/hex" "$WORK/cache"
say() { echo "$(date -u +%H:%M:%S) $*"; }
load() { cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || true; }
as_container_root() { if [ "$(id -u)" = 0 ]; then "$@"; else podman unshare "$@"; fi; }

inventory() {
  say "$1: containers [$(podman ps -a --filter "name=$ID" --format '{{.Names}}' | sort | paste -sd' ' -)]" \
    "networks [$(podman network ls --filter "name=$ID" --format '{{.Name}}' | paste -sd' ' -)]" \
    "databases [$(podman exec "$PG" psql -U postgres -Atc "SELECT datname FROM pg_database WHERE datname = 'core'" 2>/dev/null | paste -sd' ' -)]"
}
cleanup() {
  rc=$?
  set +e
  podman logs "$CORE" >"$OUT/core.log" 2>&1
  podman exec "$AH" journalctl --no-pager -o short-iso-precise -u 'burrow-agent*' >"$OUT/agent-host.log" 2>/dev/null
  cp "$WORK/rig/commands.log" "$OUT/commands.log" 2>/dev/null
  inventory "before teardown"
  podman rm -f -v -t 5 "$AH" "$CORE" "$PG" "$ID-build" >/dev/null 2>&1
  podman network rm -f "$ID" >/dev/null 2>&1
  podman rmi "localhost/$ID-ah" >/dev/null 2>&1
  inventory "after teardown"
  as_container_root rm -rf "$WORK"
  say "logs: $OUT"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

WHAT="core $SHA${MUTANT:+, mutant $MUTANT}${CONTROL:+, the control}"
fail() { say "FAIL $*"; say "RESULT: FAIL ($WHAT) [load $(load)]"; exit 1; }
ok() { say "ok   $*"; }

# ── Build ────────────────────────────────────────────────────────────
say "$WHAT; the rig itself $(git -C "$ROOT" rev-parse HEAD)$([ -z "$(git -C "$ROOT" status --porcelain -- scripts)" ] || echo ' plus uncommitted changes'), agent host tree $AH_TREE; load $(load)"
git -C "$ROOT" archive HEAD services/agent-host | tar -x -C "$WORK/ah"
cp "$ROOT"/scripts/deleted_agent_stop_e2e/{rig.exs,unknown_agent.ts} "$WORK/rig/"
install -m 0755 "$WORK/ah/services/agent-host/test/isolation/suite-stub.sh" "$WORK/rig/burrow"

say "building the agent host's image"
podman build --build-arg "AGENT_HOST_TREE=$AH_TREE" -t "localhost/$ID-ah" "$WORK/ah/services/agent-host" >"$OUT/build.log" 2>&1 ||
  { tail -20 "$OUT/build.log"; fail "the image did not build"; }

core_args=(-v "$WORK/core:/app:z" -v "$WORK/rig:/rig:z" -v "$WORK/mix:/root/.mix:z" -v "$WORK/hex:/root/.hex:z" -v "$WORK/cache:/root/.cache:z"
  -w /app/apps/platform -e MIX_HOME=/root/.mix -e HEX_HOME=/root/.hex -e MIX_ENV=dev -e LANG=C.UTF-8)
if [ -n "$CORE_BUILD" ] && [ -f "$CORE_BUILD/$CORE_KEY.tar" ]; then
  say "core: compiled before, from $CORE_BUILD"
  as_container_root tar -x -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.tar"
else
  say "compiling core"
  git -C "$ROOT" archive "$SHA" | tar -x -C "$WORK/core"
  if [ "$MUTANT" = all-ids ]; then
    f="$WORK/core/apps/platform/lib/platform/agent_host/deleted_agents.ex"
    sed -i 's/ids -> {:ok, lookup(ids)}/ids -> lookup(ids) \&\& {:ok, ids}/' "$f"
    [ "$(grep -c 'lookup(ids) && {:ok, ids}' "$f")" = 1 ] || fail "the mutation did not apply"
  fi
  if [ -n "$MIX_CACHE" ]; then cp -a "$MIX_CACHE/mix/." "$WORK/mix/"; cp -a "$MIX_CACHE/hex/." "$WORK/hex/"; fi
  for d in rustler_precompiled elixir_make; do [ -z "$MIX_CACHE" ] || [ ! -d "$MIX_CACHE/$d" ] || cp -a "$MIX_CACHE/$d" "$WORK/cache/"; done
  podman run --rm --name "$ID-build" "${core_args[@]}" "$ELIXIR_IMAGE" bash -c '
    set -e
    mix local.hex --force --if-missing; mix local.rebar --force --if-missing; mix deps.get; mix compile' >"$OUT/compile.log" 2>&1 ||
    { tail -20 "$OUT/compile.log"; fail "core did not compile"; }
  if [ -n "$CORE_BUILD" ]; then
    mkdir -p "$CORE_BUILD"
    as_container_root tar -c -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.$$" core mix hex cache
    mv "$CORE_BUILD/$CORE_KEY.$$" "$CORE_BUILD/$CORE_KEY.tar"
  fi
fi

# ── Start ────────────────────────────────────────────────────────────
# Secrets travel in 0600 files, never in a command line, and are never printed.
secret() { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
PASSWORD="$(secret)" TOKEN="$(secret)"
(
umask 077
printf 'POSTGRES_PASSWORD=%s\n' "$PASSWORD" >"$WORK/pg.env"
printf 'PGPASSWORD=%s\nAGENT_HOST_TOKEN=%s\n' "$PASSWORD" "$TOKEN" >"$WORK/core.env"
printf 'AGENT_HOST_TOKEN=%s\n' "$TOKEN" >"$WORK/ah.env"
)
unset PASSWORD TOKEN

podman network create "$ID" >/dev/null
podman run -d --name "$PG" --network "$ID" --network-alias pg --env-file "$WORK/pg.env" "$PG_IMAGE" \
  -c fsync=off -c synchronous_commit=off -c full_page_writes=off >/dev/null
podman run -d --log-driver k8s-file --name "$CORE" --hostname core --network "$ID" --network-alias core-platform "${core_args[@]}" \
  --env-file "$WORK/core.env" -e PGHOST=pg -e PGUSER=postgres -e PLATFORM_DEV_DATABASE=core -e PORT=4000 -e PHX_BIND_IP=0.0.0.0 \
  -e AGENT_HOST_CORE_URL=http://core-platform:4000 "$ELIXIR_IMAGE" bash -c '
    until mix ecto.create >/dev/null 2>&1; do sleep 1; done
    mix ecto.migrate && exec elixir --sname core -S mix run --no-start --no-halt /rig/rig.exs boot' >/dev/null
podman run -d --name "$AH" --network "$ID" --systemd=always --env-file "$WORK/ah.env" \
  -e BURROW_CORE_URL=http://core-platform:4000 -v "$WORK/rig/burrow:/usr/local/bin/burrow:ro,z" "localhost/$ID-ah" >/dev/null

# ── What the checks read ─────────────────────────────────────────────
core() { podman exec "$CORE" elixir --sname "rig$RANDOM" /rig/rig.exs "$@" 2>>"$OUT/rig.err"; }
ah() { podman exec "$AH" "$@"; }
unit() { echo "burrow-agent@$1.service"; }
user() { echo "agent-${1: -12}"; }
show() { ah systemctl show -p ActiveState,SubState,MainPID "$(unit "$1")" | paste -sd' ' -; }
is() { [ "$(ah systemctl show -p ActiveState --value "$(unit "$1")" 2>/dev/null)" = "$2" ]; }
pid() { ah systemctl show -p MainPID --value "$(unit "$1")"; }
# The agent's processes, less the ones its own user manager (lingering) runs.
processes() { ah ps -u "$(user "$1")" -o pid=,cgroup:200=,args= 2>/dev/null | grep -v '/user\.slice/' | awk '{ $2 = ""; print }' || true; }
# When a unit was last Started or Stopped in this boot, in ms, from the journal
# (systemd forgets a stopped unit's own timestamps); 0 when it was not.
at() { ah journalctl -b -u "$(unit "$2")" -o short-unix --no-pager | awk -v w="$1" '/ systemd\[1\]: / && $4 == w { t = $1 } END { printf "%d", t * 1000 }'; }
commands() { grep -c " $1 $2\$" "$WORK/rig/commands.log" 2>/dev/null || true; }
last_stop() { grep " agent.stop $1\$" "$WORK/rig/commands.log" | tail -1 | cut -d' ' -f1; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f s", (b - a) / 1000 }'; }
wait_for() { # wait_for SECONDS COMMAND...
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ $SECONDS -lt $end ] || return 1; sleep 1; done
}
running() { is "$1" active && [ "$(core observed "$1")" = running ]; }
joined_after() { local j; j="$(core joined)"; [[ "$j" =~ ^[0-9]+$ ]] && [ "$j" != "$1" ] && JOINED="$j"; }
host_gone() { [ "$(core joined)" = none ]; }
core_started() { podman logs "$CORE" 2>&1 | grep '^RIG core is up' >/dev/null; }
core_up() { core joined >/dev/null; }
at_boot() { # a unit's runtime dir after a reboot, as the host makes it at a start
  ah bash -c 'echo "d /run/burrow-agents 0711 root root" >/etc/tmpfiles.d/rig-root.conf
    echo "d /run/burrow-agents/$1 0700 $2 burrow-agents" >"/etc/tmpfiles.d/rig-$2.conf"' _ "$1" "$(user "$1")"
  ah systemctl enable "$(unit "$1")" 2>/dev/null
}

JOINED=0
reboot() {
  local before="$JOINED"
  podman restart -t 60 "$AH" >/dev/null
  wait_for 120 joined_after "$before" || fail "$1: the host did not join after the reboot"
}
bystanders() { # bystanders WHEN [rebooted]
  if [ "${2:-}" = rebooted ]; then
    wait_for 60 is "$UNKNOWN" active || fail "7: $1: the unknown agent did not come up again: $(show "$UNKNOWN")"
    wait_for 90 running "$LIVE" || fail "6: $1: core did not start the live agent again: $(show "$LIVE")"
    UNKNOWN_PID="$(pid "$UNKNOWN")" LIVE_PID="$(pid "$LIVE")"
  fi
  { is "$UNKNOWN" active && [ "$(pid "$UNKNOWN")" = "$UNKNOWN_PID" ]; } || fail "7: $1: the unknown agent was touched: $(show "$UNKNOWN"), it was $UNKNOWN_PID"
  ! grep -q " $UNKNOWN\$" "$WORK/rig/commands.log" 2>/dev/null || fail "7: $1: core sent a command for the unknown agent: $(grep " $UNKNOWN\$" "$WORK/rig/commands.log" | head -1)"
  ok "7: $1: the unknown agent is untouched: $(show "$UNKNOWN"), no command sent"
  [ -n "${LIVE:-}" ] || return 0
  { is "$LIVE" active && [ "$(pid "$LIVE")" = "$LIVE_PID" ]; } || fail "6: $1: the live agent was touched: $(show "$LIVE"), it was $LIVE_PID"
  ok "6: $1: the live agent is untouched: $(show "$LIVE")"
}
down() { # down CHECK ID WHEN
  is "$2" inactive || fail "$1: $3: the deleted agent is up: $(show "$2")"
  ok "$1: $3: $(show "$2")"
}
stopped_after_join() { # stopped_after_join CHECK ID
  wait_for 45 is "$2" inactive || fail "$1: still up 45 s after the host joined: $(show "$2")"
  [ "$(commands agent.stop "$2")" -ge 1 ] || fail "$1: no stop command was recorded"
  [ "$(at Stopped "$2")" != 0 ] || fail "$1: the journal does not show the stop"
  ok "$1: down after the join: $(show "$2"); join to stop command $(secs "$JOINED" "$(last_stop "$2")"), join to unit down $(secs "$JOINED" "$(at Stopped "$2")")"
}

wait_for 900 core_started || { podman logs --tail 30 "$CORE" 2>&1; fail "core did not start"; }
wait_for 120 joined_after 0 || fail "the agent host did not join"
say "core is up and the host has joined; systemd $(ah systemctl --version | head -1 | cut -d' ' -f2), load $(load)"

# ── 7, from the start: the agent core never knew ─────────────────────
LIVE=""
UNKNOWN="$(cat /proc/sys/kernel/random/uuid)"
podman cp "$WORK/rig/unknown_agent.ts" "$AH:/opt/burrow/unknown_agent.ts"
ah bun run /opt/burrow/unknown_agent.ts "$UNKNOWN" 2>>"$OUT/rig.err" || fail "7: the unknown agent did not start"
at_boot "$UNKNOWN"
wait_for 30 is "$UNKNOWN" active || fail "7: the unknown agent did not come up: $(show "$UNKNOWN")"
UNKNOWN_PID="$(pid "$UNKNOWN")"
wait_for 30 running "$UNKNOWN" || fail "7: the host's report of the unknown agent did not reach core, or it was stopped: $(show "$UNKNOWN")"
sleep 35
bystanders "35 s after the host reported it running"

LIVE="$(core create "Live agent")"
FIRST="$(core create "First agent")"
for a in "$LIVE" "$FIRST"; do wait_for 90 running "$a" || fail "a hosted agent did not start: $(show "$a")"; done
LIVE_PID="$(pid "$LIVE")"
# "No command sent" means something only while the commands are being written.
[ "$(commands agent.start "$LIVE")" = 1 ] && [ "$(commands agent.start "$FIRST")" = 1 ] || fail "core's commands are not being recorded"
say "two hosted agents run; first $(show "$FIRST")"

# ── 0: the control ───────────────────────────────────────────────────
if [ -n "$CONTROL" ]; then
  before="$(pid "$FIRST")"
  say "deleted in $(core delete "$FIRST") ms"
  sleep 60
  { is "$FIRST" active && [ "$(pid "$FIRST")" = "$before" ]; } || fail "0: 60 s after the delete the unit is not up any more: $(show "$FIRST")"
  [ "$(commands agent.stop "$FIRST")" = 0 ] || fail "0: core sent agent.stop"
  ok "0: 60 s after the delete the unit is STILL up: $(show "$FIRST"), agent.stop sent 0 times"
  processes "$FIRST" | sed 's/^/       /'
  bystanders "after the control"
  say "RESULT: PASS ($WHAT: the bug is there)"
  exit 0
fi

# ── 1: deleted while it runs ─────────────────────────────────────────
u="$(user "$FIRST")"
ah runuser -u "$u" -- bash -c 'set -e; export XDG_RUNTIME_DIR=/run/user/$(id -u); d=~/.config/systemd/user; mkdir -p $d
  printf "[Service]\nType=oneshot\nExecStart=/bin/sh -c \"echo x >>%%h/ticks\"\n" >$d/ticks.service
  printf "[Timer]\nOnActiveSec=1\nOnUnitActiveSec=2\nAccuracySec=200ms\n[Install]\nWantedBy=timers.target\n" >$d/ticks.timer
  systemctl --user daemon-reload; systemctl --user enable --now ticks.timer' 2>>"$OUT/rig.err" || fail "the agent's own user timer did not start"
ticks() { ah bash -c 'wc -l </home/"$1"/ticks 2>/dev/null || echo 0' _ "$u"; }
wait_for 20 ah test -s "/home/$u/ticks" || fail "the agent's own user timer does not tick"
[ -n "$(processes "$FIRST")" ] || fail "1: no process of the agent was listed before the delete"
say "before the delete, the agent's processes:"; processes "$FIRST" | sed 's/^/       /'

deleted="$(date +%s%3N)"
ms="$(core delete "$FIRST")"
wait_for 45 is "$FIRST" inactive || fail "1: still up 45 s after the delete: $(show "$FIRST")"
[ "$(at Stopped "$FIRST")" != 0 ] || fail "1: the journal does not show the stop"
[ "$(commands agent.stop "$FIRST")" -ge 1 ] && [ "$(last_stop "$FIRST")" -ge "$deleted" ] || fail "1: no stop command since the delete"
ok "1: down $(secs "$(last_stop "$FIRST")" "$(at Stopped "$FIRST")") after the stop command: $(show "$FIRST"); the delete took $ms ms"
left="$(processes "$FIRST")"
[ -z "$left" ] || fail "1: processes are left: $left"
ok "1: no process of the agent is left outside its user manager"
[ "$(core records "$FIRST")" = 1 ] && [ "$(core records)" = 1 ] || fail "1: records: $(core records "$FIRST") for it, $(core records) in all"
ok "1: one record, one in all"
bystanders "after check 1"
t1="$(ticks)"; sleep 20; t2="$(ticks)"
say "MEASURED the deleted agent's own user timer: $t1 ticks, 20 s later $t2; its user manager's processes:"
ah ps -u "$u" -o pid=,args= | sed 's/^/       /' || true

# ── 2: the host service, then the machine ────────────────────────────
before="$JOINED"
ah systemctl restart burrow-agent-host.service
wait_for 60 joined_after "$before" || fail "2: the host did not join again"
sleep 60
down 2 "$FIRST" "60 s after the host service restarted"
bystanders "after the host service restarted"
reboot 2
bystanders "after the first reboot" rebooted
sleep 60
down 2 "$FIRST" "60 s and more after the reboot's join"
bystanders "60 s later"
t1="$(ticks)"; sleep 20; t2="$(ticks)"
say "MEASURED after the reboot, the deleted agent's own user timer: $t1 ticks, 20 s later $t2"

# ── 3 and 4: deleted while the host service is down ──────────────────
for n in 3 4; do
  A="$(core create "Agent $n")"
  wait_for 90 running "$A" || fail "$n: the agent did not start: $(show "$A")"
  before="$JOINED"
  ah systemctl stop burrow-agent-host.service
  wait_for 30 host_gone || fail "$n: core still has a host"
  ms="$(core delete "$A")"
  if [ $n = 4 ]; then
    podman restart -t 20 "$CORE" >/dev/null
    wait_for 300 core_up || fail "4: core did not come back"
    say "4: core restarted"
  fi
  sleep 5
  is "$A" active || fail "$n: the unit went down with no host connected"
  ok "$n: deleted in $ms ms with the host away, the unit runs on: $(show "$A")"
  ah systemctl start burrow-agent-host.service
  wait_for 60 joined_after "$before" || fail "$n: the host did not join"
  stopped_after_join $n "$A"
  [ "$(core records "$A")" = 1 ] || fail "$n: records: $(core records "$A")"
  bystanders "after check $n"
done

# ── 5: an enabled unit comes up at boot ──────────────────────────────
A="$(core create "Agent 5")"
wait_for 90 running "$A" || fail "5: the agent did not start: $(show "$A")"
at_boot "$A"
ah systemctl stop burrow-agent-host.service
wait_for 30 host_gone || fail "5: core still has a host"
core delete "$A" >/dev/null
is "$A" active || fail "5: the unit went down with no host connected"
reboot 5
stopped_after_join 5 "$A"
up="$(at Started "$A")"
[ "$up" != 0 ] || fail "5: the unit did not come up at boot, so this check shows nothing"
ok "5: it had come up at boot, and ran for $(secs "$up" "$(at Stopped "$A")")"
bystanders "after the second reboot" rebooted
sleep 60
down 5 "$A" "60 s later"
down 5 "$FIRST" "60 s later, the first agent"
bystanders "at the end"
[ "$(core records)" = 4 ] || fail "records in all: $(core records), wanted 4"
say "commands core sent, by kind: $(cut -d' ' -f2 "$WORK/rig/commands.log" | sort | uniq -c | awk '{ print $2, $1 }' | paste -sd, -)"
say "RESULT: PASS ($WHAT) [load $(load)]"
