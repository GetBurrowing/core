#!/usr/bin/env bash
# agent-start-outage-e2e.sh: do Burrow's hosted agents get their Burrow tools
# when core is away while they start (task 01a29e5b)? Manual check, never in CI.
# Only the model providers are faked, and every key is made up.
#
#   scripts/agent-start-outage-e2e.sh [--case N]... [--ref REF] [--out DIR]
#       [--elixir-image IMAGE] [--mix-cache DIR] [--core-build DIR]
#
#   --case N              see below, repeatable; default: all of them (about 2 hours)
#   --ref REF             core AND agent host from this commit instead of HEAD.
#                         THE CONTROL: `--case 1 --case 3 --ref <main before this
#                         task>` must end in RESULT: FAIL, with no Burrow tools
#                         for Claude Code and pi.
#   --elixir-image IMAGE  Elixir 1.20 / OTP 28 with git, CA certificates and a C
#                         compiler (default docker.io/library/elixir:1.20.4-otp-28)
#   --mix-cache DIR       holds mix/ and hex/, and maybe rustler_precompiled/ and
#                         elixir_make/ (~/.cache), copied in to save downloads
#   --core-build DIR      keep the compiled core here, by the tree of apps/, and use it again
#   --out DIR             where the logs go (default: a temp dir, printed)
#
# FOUR AGENTS: Claude Code, Codex, and pi on both of its wires. Each run first
# shows, with core up, that each engine gets its Burrow tools: their number, and
# a call of one that arrives at core. That is the number every case compares
# with, and the call is made again every time.
#
# THE CASES
#   1. The engine starts before core; core is back after 10 s and after 50 s.
#  1b. The same with 160 s, the host's log included.
#  1c. The same with 20 minutes.
#   2. Core restarts twice during one wait.
#   3. Core and the agents restart at the same moment.
#   4. Core goes away between the check and the engine's first request, for
#      60 s: tools afterwards, and one restart at most.
#  4b. The same for Claude Code, on a first start (`claude mcp list` has listed
#      the tools, the engine has not), with a long turn started right after it,
#      in which a child process sits quietly: the turn is not interrupted.
#   5. Core answers, /mcp alone does not: no engine starts or talks without
#      tools, and a Codex conversation is kept.
#   6. A refused token ends the start and says why. Doctor's restart and an
#      agent host that comes back leave systemd's start limit alone; a person's
#      Restart clears it and heals the agent at once.
#   7. Core restarts alone, twice, with one agent in a turn of four minutes
#      with a quiet child process: nothing is restarted and the turn finishes.
#   8. A stop ends the wait in under 2 s.
#   9. The nightly restart with core away, then up.
#  10. Ten waiting agents do not crowd core.
# At the end: no token in any journal, process argument or state file.
#
# WHAT IS REAL: core's dev server and database, the agent host's own image under
# systemd (services/agent-host/Dockerfile), the pinned burrow-cli, Claude Code,
# Codex and pi, tmux, the sandbox. WHAT IS NOT: the models (stand-ins in the
# agent host's container and, for Codex, behind core's own relay), and the way
# to core: a proxy that can cut it at a chosen moment. "Core restarts" is a real
# restart of its container. The containers' network has no route out.
#
# Needs podman; on a host whose AppArmor keeps user namespaces from everybody
# (Ubuntu 24.04), root too: pi's sandbox needs one, so the agent host's
# container gets an AppArmor profile of this run's own. Nothing else on the host
# changes. Everything it makes is removed at the end, except the logs.
# Its output holds no pane text and no token.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
REF="HEAD" MIX_CACHE="" CORE_BUILD="" OUT=""
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
ALL=(1 1b 1c 2 3 4 4b 5 6 7 8 9 10)
CASES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --case) CASES+=("$2"); shift 2 ;;
    --ref) REF="$2"; shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --core-build) CORE_BUILD="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
[ ${#CASES[@]} -gt 0 ] || CASES=("${ALL[@]}")
for c in "${CASES[@]}"; do
  [[ " ${ALL[*]} " == *" $c "* ]] || { echo "--case is one of: ${ALL[*]}" >&2; exit 2; }
done
command -v podman >/dev/null || { echo "podman is required" >&2; exit 2; }
SHA="$(git -C "$ROOT" rev-parse --verify "$REF^{commit}")"
CORE_KEY="$(git -C "$ROOT" rev-parse "$SHA:apps")"
AH_TREE="$(git -C "$ROOT" rev-parse "$SHA:services/agent-host")"

ID="start-e2e-$$"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT" "$WORK/core" "$WORK/ah" "$WORK/rig" "$WORK/ctl" "$WORK/mix" "$WORK/hex" "$WORK/cache" "$WORK/plugin"
chmod 0777 "$WORK/ctl"
say() { echo "$(date -u +%H:%M:%S) $*"; }
load() { cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || true; }

IMAGE_MIN=20 PLUGIN_MIN=5 COMPILE_MIN=20
limited() { local min="$1"; shift; timeout --kill-after=20 "${min}m" "$@"; }
ended() {
  local rc="$1" min="$2" log="$3" what="$4"
  tail -20 "$log"
  case "$rc" in
    124|137) say "RESULT: FAIL ($what did not finish in $min minutes; most likely a download stalled, see $log and run it again)" ;;
    *) say "RESULT: FAIL ($what failed)" ;;
  esac
  exit 1
}
# Files a container wrote belong to its root: under rootless podman, a uid of the user's own range.
as_container_root() { if [ "$(id -u)" = 0 ]; then "$@"; else podman unshare "$@"; fi; }

CTL_PID=""
cleanup() {
  rc=$?
  set +e
  [ -z "$CTL_PID" ] || kill "$CTL_PID" 2>/dev/null
  podman logs "$ID-core" >"$OUT/core.log" 2>&1
  podman exec "$ID-ah" journalctl --no-pager -o short-iso -u burrow-agent-host -u 'burrow-agent@*' >"$OUT/agents.log" 2>/dev/null
  podman rm -f -t 5 "$ID-ah" "$ID-core" "$ID-pg" "$ID-plugin" "$ID-build" >/dev/null 2>&1
  podman network rm -f "$ID" >/dev/null 2>&1
  podman rmi "localhost/$ID-ah" >/dev/null 2>&1
  [ ! -e "$WORK/apparmor" ] || apparmor_parser -R "$WORK/apparmor"
  as_container_root rm -rf "$WORK"
  say "removed the containers, the network, the image tag and the work dir; logs: $OUT"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

say "core and agent host: $SHA ($REF), agent host tree $AH_TREE"
say "cases: ${CASES[*]}; load $(load)"
BUILT=""
if [ -n "$CORE_BUILD" ] && [ -f "$CORE_BUILD/$CORE_KEY.tar" ]; then
  tar -x -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.tar"
  BUILT=1
else
  git -C "$ROOT" archive "$SHA" | tar -x -C "$WORK/core"
fi
git -C "$ROOT" archive "$SHA" services/agent-host | tar -x -C "$WORK/ah"
git -C "$ROOT" show "$SHA:deployment/installer/updater/burrow_update.py" >"$WORK/rig/burrow_update.py"
cp "$ROOT"/scripts/agent_start_outage_e2e/* "$WORK/rig/"
if [ -n "$MIX_CACHE" ]; then cp -a "$MIX_CACHE/mix/." "$WORK/mix/"; cp -a "$MIX_CACHE/hex/." "$WORK/hex/"; fi
for d in rustler_precompiled elixir_make; do [ -z "$MIX_CACHE" ] || [ ! -d "$MIX_CACHE/$d" ] || cp -a "$MIX_CACHE/$d" "$WORK/cache/"; done

say "building the agent host's image"
limited "$IMAGE_MIN" podman build --build-arg "AGENT_HOST_TREE=$AH_TREE" -t "localhost/$ID-ah" "$WORK/ah/services/agent-host" >"$OUT/build.log" 2>&1 ||
  ended "$?" "$IMAGE_MIN" "$OUT/build.log" "building the image"
# Case 9 runs the updater, which needs Python; on an install it is the host's.
printf 'FROM localhost/%s-ah\nRUN apt-get update && apt-get install -y --no-install-recommends python3\n' "$ID" |
  limited "$IMAGE_MIN" podman build -t "localhost/$ID-ah" - >>"$OUT/build.log" 2>&1 ||
  ended "$?" "$IMAGE_MIN" "$OUT/build.log" "adding Python to the image"

# burrow-cli clones the channel plugin at an agent's first launch. The run has no
# way out, so fetch the commit this burrow-cli pins now, from its own source.
limited "$PLUGIN_MIN" podman run --rm --name "$ID-plugin" -v "$WORK/plugin:/out:z" --entrypoint sh "localhost/$ID-ah" -c '
  set -e
  ref="$(grep -rhoE "CLAUDE_CODE_CHANNEL_REF = \"[0-9a-f]{40}\"" /usr/local/share/burrow --include=init.ts | grep -oE "[0-9a-f]{40}" | head -1)"
  git clone -q https://github.com/GetBurrowing/burrow-channel-claude-code.git /out/p
  git -C /out/p checkout -q --detach "$ref"
  cd /out/p && bun install --frozen-lockfile --production' >"$OUT/plugin.log" 2>&1 ||
  ended "$?" "$PLUGIN_MIN" "$OUT/plugin.log" "installing the channel plugin"

core_args=(-v "$WORK/core:/app:z" -v "$WORK/rig:/rig:z" -v "$WORK/mix:/root/.mix:z" -v "$WORK/hex:/root/.hex:z" -v "$WORK/cache:/root/.cache:z"
  -w /app/apps/platform -e MIX_HOME=/root/.mix -e HEX_HOME=/root/.hex -e MIX_ENV=dev -e LANG=C.UTF-8)
if [ -n "$BUILT" ]; then
  say "core: compiled before, from $CORE_BUILD"
else
  say "compiling core; load $(load)"
  limited "$COMPILE_MIN" podman run --rm --name "$ID-build" "${core_args[@]}" "$ELIXIR_IMAGE" bash -c '
    set -e
    mix local.hex --force --if-missing; mix local.rebar --force --if-missing; mix deps.get; mix compile' >"$OUT/compile.log" 2>&1 ||
    ended "$?" "$COMPILE_MIN" "$OUT/compile.log" "compiling core"
  if [ -n "$CORE_BUILD" ]; then
    mkdir -p "$CORE_BUILD"
    as_container_root tar -c -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.tar" core mix hex cache
  fi
fi

# A dev core makes up a new one at every start and could not read what it saved before.
VAULT_KEY="$(head -c 32 /dev/urandom | base64)"
TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
podman network create --internal "$ID" >/dev/null
# Fixed addresses and names, so that nothing depends on the host letting the containers reach podman's DNS.
NET="$(podman network inspect "$ID" --format '{{range .Subnets}}{{.Subnet}}{{end}}')"
NET="${NET%.*}"
names=(--add-host "pg:$NET.11" --add-host "core-real:$NET.12" --add-host "models:$NET.13")
podman run -d --name "$ID-pg" --network "$ID" --ip "$NET.11" -e POSTGRES_PASSWORD=postgres "$PG_IMAGE" \
  -c fsync=off -c synchronous_commit=off -c full_page_writes=off >/dev/null
podman run -d --name "$ID-core" --network "$ID" --ip "$NET.12" "${names[@]}" "${core_args[@]}" \
  -e PGHOST=pg -e PGUSER=postgres -e PGPASSWORD=postgres -e PLATFORM_DEV_DATABASE=core -e PORT=4000 -e PHX_BIND_IP=0.0.0.0 \
  -e VAULT_MASTER_KEY="$VAULT_KEY" -e AGENT_HOST_TOKEN="$TOKEN" -e AGENT_HOST_CORE_URL=http://core-platform:4000 \
  "$ELIXIR_IMAGE" bash -c '
    until mix ecto.create >/dev/null 2>&1; do sleep 1; done
    mix ecto.migrate && exec mix run --no-start /rig/core_rig.exs' >/dev/null

sandbox=(--security-opt label=disable --security-opt 'unmask=/proc/*')
if [ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" = 1 ]; then
  [ "$(id -u)" = 0 ] || { say "RESULT: FAIL (this host's AppArmor keeps user namespaces from pi's sandbox; run it as root)"; exit 1; }
  printf 'abi <abi/4.0>,\nprofile %s flags=(unconfined) {\n  userns,\n}\n' "$ID" >"$WORK/apparmor"
  apparmor_parser -r "$WORK/apparmor"
  sandbox+=(--security-opt "apparmor=$ID")
fi

# `core-platform` is the proxy in driver.ts, in this container; `core-real` is core.
# The driver reads other users' /proc to name who is asking (SYS_PTRACE), and
# the sandboxed harness needs /proc unmasked, as in services/agent-host/test/isolation.
podman run -d --name "$ID-ah" --network "$ID" --ip "$NET.13" "${names[@]}" --systemd=always --cap-add SYS_PTRACE \
  "${sandbox[@]}" \
  --add-host core-platform:127.0.0.1 --add-host api.anthropic.com:127.0.0.1 \
  -v "$WORK/plugin/p:/opt/burrow/channel-plugin:ro" -v "$WORK/ctl:/ctl" -v "$WORK/rig:/rig:ro" \
  -e AGENT_HOST_TOKEN="$TOKEN" -e BURROW_CORE_URL=http://core-platform:4000 "localhost/$ID-ah" >/dev/null

# The driver asks for core to be stopped and started by a file; it cannot do it itself.
(
  while :; do
    if [ -e "$WORK/ctl/stop" ]; then podman stop -t 1 "$ID-core" >/dev/null 2>&1; as_container_root rm -f "$WORK/ctl/stop"; fi
    if [ -e "$WORK/ctl/start" ]; then podman start "$ID-core" >/dev/null 2>&1; as_container_root rm -f "$WORK/ctl/start"; fi
    sleep 0.2
  done
) &
CTL_PID=$!

say "driving the cases; load $(load)"
set +e
podman exec -e "CASES=${CASES[*]}" "$ID-ah" bun run /rig/driver.ts 2>"$OUT/driver.err" | tee "$OUT/driver.log"
rc=${PIPESTATUS[0]}
set -e
say "load $(load)"
if [ "$rc" = 0 ] && grep -q 'ALL PASSED' "$OUT/driver.log"; then
  say "RESULT: PASS ($SHA, cases ${CASES[*]})"
else
  grep -q 'ALL PASSED\| FAILED' "$OUT/driver.log" || tail -20 "$OUT/driver.err"
  say "RESULT: FAIL ($SHA, cases ${CASES[*]})"
  exit 1
fi
