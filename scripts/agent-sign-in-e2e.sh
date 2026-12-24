#!/usr/bin/env bash
# agent-sign-in-e2e.sh: does Burrow notice, by itself, that a Claude agent's
# subscription login has expired (task 01a29d2c)? Manual check, never in CI.
# Only Anthropic is faked, and every login is made up.
#
#   scripts/agent-sign-in-e2e.sh [--case N]... [--agent-host-ref REF]
#       [--elixir-image IMAGE] [--mix-cache DIR] [--core-build DIR] [--out DIR]
#
#   --case N              1 to 7, repeatable; default all seven (about 60 min)
#   --agent-host-ref REF  build the agent host from this commit instead of HEAD
#                         (THE CONTROL: --case 1 --agent-host-ref <main before
#                         this task> must end in RESULT: FAIL, because the agent
#                         keeps reading running). Core is always HEAD.
#   --elixir-image IMAGE  Elixir 1.20 / OTP 28 with git, CA certificates and a C
#                         compiler (default docker.io/library/elixir:1.20.4-otp-28)
#   --mix-cache DIR       holds mix/ and hex/, and maybe rustler_precompiled/ and
#                         elixir_make/ (~/.cache), copied in to save downloads
#   --core-build DIR      keep the compiled core here, by the tree of apps/, and use it again
#   --out DIR             where the logs go (default: a temp dir, printed)
#
# THE CASES
#   1. The login expires in a session; then only the daemon restarts; then the
#      agent restarts. Nobody calls check_auth and core's watchdog is off.
#   2. What two people who message the agent are told, with core's normal watchdog;
#      also at a second failure within five minutes, and right after a restart
#      of the daemon, while the agent still reads running.
#   3. A new login: without a restart, and with one that redraws the old error.
#   4. A working agent that quotes the words, and the words unsent in its input box.
#   5. A long turn, the API down, a check that hangs, and a credits agent whose
#      turn fails with a 401.
#   6. Token refreshes that take 14 s, with the checks running into them.
#   7. How often an idle, working agent is asked in 10 minutes.
# In the whole run no request may come from `claude auth status`; one unblocked
# call first shows that the stub would see and name it.
#
# WHAT IS REAL: core's dev server and database, the agent host's own image under
# systemd (services/agent-host/Dockerfile), the pinned burrow-cli and Claude
# Code, tmux, the channel. WHAT IS NOT: Anthropic (a TLS stub on 127.0.0.1 in
# the agent host's container, with a throwaway CA in that container's bundle)
# and Burrow Cloud (a stub inside core). The containers' network has no route
# out; the driver stops if a request to a real address gets an answer.
# ONE DIFFERENCE from an install: the agent host's container also gets
# CAP_SYS_PTRACE, so the stub can tell which process sent a request.
#
# Needs podman. Everything it makes is removed at the end, except the logs.
# Its output holds no pane text, token or sign-in link.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
AH_REF="HEAD" MIX_CACHE="" CORE_BUILD="" OUT=""
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
CASES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --case) CASES+=("$2"); shift 2 ;;
    --agent-host-ref) AH_REF="$2"; shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --core-build) CORE_BUILD="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
[ ${#CASES[@]} -gt 0 ] || CASES=(1 2 3 4 5 6 7)
for c in "${CASES[@]}"; do case "$c" in [1-7]) ;; *) echo "--case is 1 to 7" >&2; exit 2 ;; esac; done
command -v podman >/dev/null || { echo "podman is required" >&2; exit 2; }
SHA="$(git -C "$ROOT" rev-parse --verify "HEAD^{commit}")"
AH_SHA="$(git -C "$ROOT" rev-parse --verify "$AH_REF^{commit}")"
CORE_KEY="$(git -C "$ROOT" rev-parse "$SHA:apps")"
AH_TREE="$(git -C "$ROOT" rev-parse "$AH_SHA:services/agent-host")"

ID="sign-in-e2e-$$"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT" "$WORK/core" "$WORK/ah" "$WORK/rig" "$WORK/mix" "$WORK/hex" "$WORK/cache" "$WORK/plugin"
say() { echo "$(date -u +%H:%M:%S) $*"; }
load() { cut -d' ' -f1-3 /proc/loadavg 2>/dev/null || true; }

# A stalled download prints nothing and never ends, so each step that downloads
# gets a limit. `ended` says which it was: the limit (124, or 137) or an error.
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

cleanup() {
  rc=$?
  set +e
  podman logs "$ID-core" >"$OUT/core.log" 2>&1
  podman exec "$ID-ah" journalctl -u burrow-agent-host --no-pager -o short-iso >"$OUT/agent-host.log" 2>/dev/null
  podman rm -f -t 5 "$ID-ah" "$ID-core" "$ID-pg" "$ID-plugin" "$ID-build" >/dev/null 2>&1
  podman network rm -f "$ID" >/dev/null 2>&1
  podman rmi "localhost/$ID-ah" >/dev/null 2>&1
  as_container_root rm -rf "$WORK"
  say "removed the containers, the network, the image tag and the work dir; logs: $OUT"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

say "core and script: $SHA$([ -z "$(git -C "$ROOT" status --porcelain -- scripts apps services)" ] || echo ' (the checkout has uncommitted changes; only commits are tested, except the rig itself)')"
say "agent host:      $AH_SHA ($AH_REF), tree $AH_TREE"
say "cases: ${CASES[*]}; load $(load)"
BUILT=""
if [ -n "$CORE_BUILD" ] && [ -f "$CORE_BUILD/$CORE_KEY.tar" ]; then
  tar -x -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.tar"
  BUILT=1
else
  git -C "$ROOT" archive "$SHA" | tar -x -C "$WORK/core"
fi
git -C "$ROOT" archive "$AH_SHA" services/agent-host | tar -x -C "$WORK/ah"
cp "$ROOT"/scripts/agent_sign_in_e2e/{core_rig.exs,driver.ts} "$WORK/rig/"
if [ -n "$MIX_CACHE" ]; then cp -a "$MIX_CACHE/mix/." "$WORK/mix/"; cp -a "$MIX_CACHE/hex/." "$WORK/hex/"; fi
for d in rustler_precompiled elixir_make; do [ -z "$MIX_CACHE" ] || [ ! -d "$MIX_CACHE/$d" ] || cp -a "$MIX_CACHE/$d" "$WORK/cache/"; done

say "building the agent host's image"
limited "$IMAGE_MIN" podman build --build-arg "AGENT_HOST_TREE=$AH_TREE" -t "localhost/$ID-ah" "$WORK/ah/services/agent-host" >"$OUT/build.log" 2>&1 ||
  ended "$?" "$IMAGE_MIN" "$OUT/build.log" "building the image"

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

TOKEN="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
podman network create --internal "$ID" >/dev/null
podman run -d --name "$ID-pg" --network "$ID" --network-alias pg -e POSTGRES_PASSWORD=postgres "$PG_IMAGE" \
  -c fsync=off -c synchronous_commit=off -c full_page_writes=off >/dev/null
podman run -d --name "$ID-core" --network "$ID" --network-alias core-platform "${core_args[@]}" \
  -e PGHOST=pg -e PGUSER=postgres -e PGPASSWORD=postgres -e PLATFORM_DEV_DATABASE=core -e PORT=4000 -e PHX_BIND_IP=0.0.0.0 \
  -e AGENT_HOST_TOKEN="$TOKEN" -e AGENT_HOST_CORE_URL=http://core-platform:4000 \
  "$ELIXIR_IMAGE" bash -c '
    until mix ecto.create >/dev/null 2>&1; do sleep 1; done
    mix ecto.migrate && exec mix run --no-start /rig/core_rig.exs' >/dev/null

hosts=()
for h in api.anthropic.com platform.claude.com console.anthropic.com claude.ai claude.com mcp-proxy.anthropic.com; do hosts+=(--add-host "$h:127.0.0.1"); done
podman run -d --name "$ID-ah" --network "$ID" --systemd=always --cap-add SYS_PTRACE "${hosts[@]}" -v "$WORK/plugin/p:/opt/burrow/channel-plugin:ro,z" \
  -e AGENT_HOST_TOKEN="$TOKEN" -e BURROW_CORE_URL=http://core-platform:4000 "localhost/$ID-ah" >/dev/null
podman cp "$WORK/rig/driver.ts" "$ID-ah:/opt/burrow/driver.ts"
say "driving the cases; load $(load)"
set +e
podman exec -e "CASES=${CASES[*]}" "$ID-ah" bun run /opt/burrow/driver.ts 2>"$OUT/driver.err" | tee "$OUT/driver.log"
rc=${PIPESTATUS[0]}
set -e
say "load $(load)"
if [ "$rc" = 0 ] && grep -q '^ALL PASSED' "$OUT/driver.log"; then
  say "RESULT: PASS (agent host $AH_SHA, cases ${CASES[*]})"
else
  grep -q 'PASSED\|checks FAILED' "$OUT/driver.log" || tail -20 "$OUT/driver.err"
  say "RESULT: FAIL (agent host $AH_SHA, cases ${CASES[*]})"
  exit 1
fi
