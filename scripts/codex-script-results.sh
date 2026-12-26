#!/usr/bin/env bash
# codex-script-results.sh: does a Codex agent read Burrow's results rightly in a
# script (task 01a2adc5)? Manual check with the REAL model; it costs money, and is
# never in CI. The dry run costs nothing.
#
#   scripts/codex-script-results.sh --dry-run [--small]
#   scripts/codex-script-results.sh --key-file FILE [--small] [--max-usd N]
#       [--only A-B] [--network MODE] [--elixir-image IMAGE] [--mix-cache DIR] [--core-build DIR] [--out DIR]
#
#   --dry-run       a stand-in plays the model; no key, no provider. Run it first.
#   --small         3 tries with the sentence, for a new CODEX_VERSION
#   --only A-B      tries A to B of the plan, to go on after a stop
#   --key-file FILE the OpenAI key alone in a file. Use one of a project of its own
#                   with a budget, and delete it afterwards.
#   --max-usd N     stop before the call that could go over N dollars (default 5;
#                   with --small 0.50)
#   --network MODE  the containers' network, for `podman pod create`, where the
#                   default can't reach the internet
#   --elixir-image, --mix-cache, --core-build, --out: as in
#                   scripts/agent-guard-outage-e2e.sh
#
# WHY. Codex lets its model call tools from JavaScript, and Burrow's results are
# JSON text there. A script that looked in the wrong place found nothing, without
# an error, and its agent answered the same message twice. Core now tells Codex in
# one sentence how to read them (`Platform.Federation.ScriptResults`). Whether a
# model keeps to it only a model can show.
#
# WHAT IT DOES. 20 tries with the sentence and the same 20 without it on GPT-6 Luna,
# the cheapest model on credits, and 4 and 4 on GPT-6.2 Sol. A try is a new agent, a
# new conversation and new made-up data: read messages, tasks or a file, or a space
# the agent isn't in. In 5 of the 20, and 1 of the 4, Codex shortens its conversation
# just before the question. Two mistakes count: "nothing there" although there is
# something, and a refused call taken for an empty result.
#
# READING THE OUTPUT. One line for a try, one TOTAL for each model and side, the cost,
# and RESULT. In the --out directory, tries/ has every try with its question, answer
# and all scripts with what they printed; wrong/ has the wrong and the unclear ones
# again. A try the patterns can't judge is `unclear`: read it. With wrong tries on the
# side with the sentence, take their scripts to the architect.
#
# COST. About $2.70 and an hour, most of it for Sol; --small about $0.05. That is what
# the dry run's calls would cost without caching; a real model makes more calls and has
# most of its input from the cache. The limit is a hard one: before each call the most
# it can cost is added up, at the prices in core_rig.exs, and no answer may be longer
# than 16,000 tokens.
#
# Sol needs Burrow's list of models in the agent host's image (task 01a2ac68):
# without it Codex gives Sol no scripts, and its tries say "no script".
#
# WHAT IS REAL: core's dev server from the COMMITTED tree, its relay, chat and tools;
# the agent host's image with the pinned Codex and burrow-cli; with a key, the model.
# WHAT IS NOT: Burrow Cloud's gateway. Everything runs in containers with a throwaway
# Postgres and is removed at the end, except the --out directory. The agents never get
# the key: the stand-in for the gateway in core's container adds it. Needs podman.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
MODE=full DRY=0 KEY_FILE="" MAX_USD="" MIX_CACHE="" CORE_BUILD="" OUT="" ONLY="" NETWORK=()
ELIXIR_IMAGE="docker.io/library/elixir:1.20.4-otp-28"
PG_IMAGE="docker.io/pgvector/pgvector:pg16"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --small) MODE=small; shift ;;
    --only) ONLY="$2"; shift 2 ;;
    --key-file) KEY_FILE="$2"; shift 2 ;;
    --max-usd) MAX_USD="$2"; shift 2 ;;
    --network) NETWORK=(--network "$2"); shift 2 ;;
    --elixir-image) ELIXIR_IMAGE="$2"; shift 2 ;;
    --mix-cache) MIX_CACHE="$2"; shift 2 ;;
    --core-build) CORE_BUILD="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
if [ "$DRY" = 1 ]; then
  [ -z "$KEY_FILE" ] || { echo "--dry-run takes no key" >&2; exit 2; }
else
  [ -s "$KEY_FILE" ] || { echo "give --dry-run, or --key-file with a file that has the key" >&2; exit 2; }
  KEY_FILE="$(cd "$(dirname "$KEY_FILE")" && pwd -P)/$(basename "$KEY_FILE")"
fi
[ -n "$MAX_USD" ] || { if [ "$MODE" = small ]; then MAX_USD=0.50; else MAX_USD=5; fi; }
[[ "$MAX_USD" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "--max-usd is a number of dollars" >&2; exit 2; }
[[ "$MAX_USD" == *.* ]] || MAX_USD="$MAX_USD.0"
[[ "$ONLY" =~ ^([0-9]+-[0-9]+)?$ ]] || { echo "--only is like 1-20" >&2; exit 2; }
command -v podman >/dev/null || { echo "podman is required" >&2; exit 2; }
SHA="$(git -C "$ROOT" rev-parse HEAD)"
CORE_KEY="$(git -C "$ROOT" rev-parse HEAD:apps)"
AH_TREE="$(git -C "$ROOT" rev-parse HEAD:services/agent-host)"

ID="codex-script-results-$$"
WORK="$(mktemp -d)"
OUT="${OUT:-$(mktemp -d)}"
mkdir -p "$OUT/tries" "$OUT/wrong" "$WORK/core" "$WORK/ah" "$WORK/rig" "$WORK/mix" "$WORK/hex" "$WORK/cache"
OUT="$(cd "$OUT" && pwd -P)"
say() { echo "$(date -u +%H:%M:%S) $*"; }

# Files a container wrote belong to its root: under rootless podman, a uid of the user's own range.
as_container_root() { if [ "$(id -u)" = 0 ]; then "$@"; else podman unshare "$@"; fi; }

cleanup() {
  rc=$?
  set +e
  podman logs "$ID-core" >"$OUT/core.log" 2>&1
  podman exec "$ID-ah" journalctl --no-pager -o short-iso -u 'burrow-agent*' >"$OUT/agent-host.log" 2>/dev/null
  podman pod rm -f -t 5 "$ID" >/dev/null 2>&1
  podman rmi "localhost/$ID-ah" >/dev/null 2>&1
  as_container_root rm -rf "$WORK"
  say "removed the containers, the image tag and the work dir; results and logs: $OUT"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

say "core under test: $SHA, agent host tree $AH_TREE; $MODE$([ "$DRY" = 0 ] || echo ', dry run')${ONLY:+, tries $ONLY}, limit \$$MAX_USD"
git -C "$ROOT" archive HEAD services/agent-host | tar -x -C "$WORK/ah"
cp "$ROOT/scripts/codex_script_results/core_rig.exs" "$WORK/rig/"

say "building the agent host's image"
podman build --build-arg "AGENT_HOST_TREE=$AH_TREE" -t "localhost/$ID-ah" "$WORK/ah/services/agent-host" >"$OUT/build.log" 2>&1 ||
  { tail -20 "$OUT/build.log"; say "RESULT: FAIL (the image did not build)"; exit 1; }
say "$(podman run --rm --name "$ID-versions" --entrypoint sh "localhost/$ID-ah" -c \
  '. /opt/burrow/agent-host/versions.env; echo "$(codex --version), burrow-cli $(burrow --version) ($BURROW_CLI_REF)"')"

core_args=(-v "$WORK/core:/app:z" -v "$WORK/rig:/rig:z" -v "$WORK/mix:/root/.mix:z" -v "$WORK/hex:/root/.hex:z" -v "$WORK/cache:/root/.cache:z"
  -v "$OUT:/out:z" -w /app/apps/platform -e MIX_HOME=/root/.mix -e HEX_HOME=/root/.hex -e MIX_ENV=dev -e LANG=C.UTF-8)
if [ -n "$CORE_BUILD" ] && [ -f "$CORE_BUILD/$CORE_KEY.tar" ]; then
  say "core: compiled before, from $CORE_BUILD"
  as_container_root tar -x -C "$WORK" -f "$CORE_BUILD/$CORE_KEY.tar"
else
  say "compiling core"
  git -C "$ROOT" archive HEAD | tar -x -C "$WORK/core"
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
podman pod create --name "$ID" ${NETWORK[@]+"${NETWORK[@]}"} --add-host core-platform:127.0.0.1 >/dev/null
podman run -d --name "$ID-pg" --pod "$ID" -e POSTGRES_PASSWORD=postgres "$PG_IMAGE" \
  -c fsync=off -c synchronous_commit=off -c full_page_writes=off >/dev/null
key_args=()
[ "$DRY" = 1 ] || key_args=(-v "$KEY_FILE:/run/openai-key:ro,z")
# k8s-file: journald, the default, drops lines when core's log comes fast.
podman run -d --log-driver k8s-file --name "$ID-core" --pod "$ID" "${core_args[@]}" ${key_args[@]+"${key_args[@]}"} \
  -e PGHOST=127.0.0.1 -e PGUSER=postgres -e PGPASSWORD=postgres -e PLATFORM_DEV_DATABASE=core -e PORT=4000 -e PHX_BIND_IP=127.0.0.1 \
  -e AGENT_HOST_TOKEN="$TOKEN" -e AGENT_HOST_CORE_URL=http://core-platform:4000 -e "RIG_MODE=$MODE" -e "RIG_DRY=$DRY" -e "RIG_ONLY=$ONLY" -e "RIG_MAX_USD=$MAX_USD" \
  "$ELIXIR_IMAGE" bash -c '
    until mix ecto.create >/dev/null 2>&1; do sleep 1; done
    mix ecto.migrate && exec mix run --no-start /rig/core_rig.exs' >/dev/null

# The agents reach no provider themselves: only this container has these hosts.
{
  echo "127.0.0.1 localhost core-platform"
  for h in api.anthropic.com claude.ai api.openai.com auth.openai.com chatgpt.com ab.chatgpt.com; do echo "127.0.0.1 $h"; done
} >"$WORK/hosts"
podman run -d --name "$ID-ah" --pod "$ID" --systemd=always -v "$WORK/hosts:/etc/hosts:z" \
  -e AGENT_HOST_TOKEN="$TOKEN" -e BURROW_CORE_URL=http://core-platform:4000 "localhost/$ID-ah" >/dev/null

set +e
podman logs -f "$ID-core" 2>&1 | sed -u -n 's/^RIG \{0,1\}//p' | while IFS= read -r line; do say "$line"; done
rc="$(podman wait "$ID-core")"
set -e
[ "$rc" = 0 ] || podman logs "$ID-core" 2>&1 | grep -q '^RIG RESULT' || { podman logs --tail 40 "$ID-core" 2>&1; say "RESULT: FAIL (core ended early)"; }
exit "$rc"
