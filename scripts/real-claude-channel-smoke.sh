#!/usr/bin/env bash
# real-claude-channel-smoke.sh — core task 01a290c5 stage 3.
#
# A credits (metered) Claude Code agent gets a Burrow DM over its channel and
# answers it, with the REAL Claude Code binary and the REAL burrow-cli at the
# versions services/agent-host/versions.env pins, launched the way the agent
# host launches it, against a core dev server whose Burrow Cloud link and
# usage gateway are a local stub. Manual check, Mac mini only; NOT run by CI
# (it is a shell script nothing in .github/ calls).
#
#   scripts/real-claude-channel-smoke.sh [--env current|old_auth_token|no_tool_search]
#                                        [--claude-version X.Y.Z] [--no-restart]
#                                        [--fixture-out PATH] [--keep]
#                                        [--cli-ref REF] [--model ID]
#                                        [--shapes-out PATH] [--max-tokens N]
#
#   --env current         (default) the env NativeLogin.start_env/1 builds today:
#                         ANTHROPIC_API_KEY=<relay key>, no ANTHROPIC_AUTH_TOKEN,
#                         ENABLE_TOOL_SEARCH=true (task 01a2951d).
#   --env no_tool_search  the same env minus ENABLE_TOOL_SEARCH (the env before task
#                         01a2951d): the baseline for tool_count and body size.
#   --env old_auth_token  THE RED CONTROL: the same key under ANTHROPIC_AUTH_TOKEN,
#                         as before this task. The smoke must FAIL with
#                         "Channels are not currently available" or no DM reply.
#   --claude-version      default: CLAUDE_CODE_VERSION from versions.env.
#   --no-restart          skip the restart phase.
#   --fixture-out PATH    also copy the redacted gateway ledger to PATH.
#   --keep                keep the scratch dir, the database and nothing else.
#   --cli-ref REF         install burrow-cli at REF instead of BURROW_CLI_REF from
#                         versions.env (the red control: the old pin de01409).
#   --model ID            the metered agent's model (default claude-sonnet-5-5,
#                         one we sell; env SMOKE_MODEL also works). It reaches
#                         Claude Code only through the agent: NativeAgents.create
#                         stores it in metadata.usage.model and start_env/1 puts it
#                         in ANTHROPIC_MODEL, ANTHROPIC_SMALL_FAST_MODEL and the
#                         ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU,FABLE}_MODEL alias
#                         names, so it decides the request shape Claude Code builds
#                         (adaptive thinking on 5.x).
#   --shapes-out PATH     record /v1/messages body SHAPES (key names only, never
#                         content or keys; stub STUB_SHAPES=1) and copy them to PATH.
#   --max-tokens N        the output cap every /v1/messages must carry. Default: the
#                         value core ships for --model, read from the
#                         @claude_max_output_tokens table (or its default) in
#                         apps/platform/lib/platform/agents/native_login.ex (what
#                         start_env/1 sets as CLAUDE_CODE_MAX_OUTPUT_TOKENS; task
#                         01a29bbf). The smoke stops if it cannot read the table.
#   --seed-key-approval   DIAGNOSTIC, not the product path: pre-approve the key in
#                         ~/.claude.json (customApiKeyResponses.approved = its last
#                         20 chars, UNDOCUMENTED by Anthropic) before launch, as the
#                         proposed burrow-cli fix would. Without it the smoke
#                         measures what the pinned burrow-cli does on its own.
#
# What runs (all on 127.0.0.1, all torn down on exit, pass or fail):
#   1. Claude Code into a scratch npm prefix; burrow-cli at BURROW_CLI_REF
#      into scratch (its own install.sh).
#   2. stub_gateway.ts: Burrow Cloud's install link + the usage gateway, a
#      scripted model, and a JSON ledger line per gateway call.
#   3. core (`mix phx.server`, MIX_ENV=dev) on its OWN database
#      smoke_01a290c5_<pid>, linked to the stub (BURROW_CLOUD_URL), with no agent
#      host connected and the fake host off.
#   4. over rpc (rig.exs): a dev user, a metered agent through
#      NativeAgents.create/3 (the control center's call), the owner's DM, and
#      the agent.start payload (fresh runtime token + NativeLogin.start_env/1)
#      written 0600 into scratch.
#   5. host_shim.ts: the agent host's own renderEnvFile / connection record,
#      then the agent host's runner.ts with the unit's environment
#      (BURROW_UNATTENDED=1, DISABLE_AUTOUPDATER=1, scratch HOME and
#      TMUX_TMPDIR), which runs `burrow claude --session suite-agent
#      --remote-terminal` and `burrow pane-status --answer`. The smoke types
#      into the pane once, after the first DM round trip: a short prompt that
#      makes Claude Code ask for a session title. It never answers a dialog.
#
# ASSERTS (exit 1 on the first failure, with the pane dumped through the agent
# host's redactor): the pane never shows "Channels are not currently
# available" nor "Both ANTHROPIC_AUTH_TOKEN and ANTHROPIC_API_KEY"; an "use
# this API key?" prompt is gone within 30 s with no keystroke from here;
# `burrow pane-status` reads ready; a DM gets the agent's reply in the DM
# within 120 s; the ledger has a line carrying that DM's message id; core
# logged the relay's `authenticated via=x-api-key` for /v1/messages and never
# `via=bearer`; the env file has ANTHROPIC_API_KEY and ANTHROPIC_BASE_URL and
# no ANTHROPIC_AUTH_TOKEN. Tool search (task 01a2951d, --env current): the env
# file and the Claude Code process carry ENABLE_TOOL_SEARCH, and the first
# /v1/messages carries the advanced-tool-use-2025-11-20 beta and no tool-search*
# beta, its tool_types are exactly ["custom"], and at least one tool is sent
# with defer_loading: true and at least one without it. Every env prints that
# request's tool_count, deferred count and body bytes. The model (task
# 01a29a85): the env file names it under all six variables, the agent host's
# launch passes no --model (Claude Code's argv has none), and every
# /v1/messages line in the ledger, both phases, names the agent's model (what
# core's relay sent on, after its rewrite). The output cap (task 01a29bbf):
# every one of those lines, side requests without tools included, carries
# max_tokens equal to the cap (see --max-tokens). Restart phase: a second start mints a new key, the
# old key gets 401 from the relay, the new one 200, and a second DM round
# trip passes. Finally no key value appears in any log, pane capture, ledger
# or fixture, and the literal "brk_" appears neither in this script's output
# nor in the fixture.
#
# MEASURED 2026-12-20 (Claude Code 2.1.295, burrow-cli de01409):
#   default            FAIL: Claude Code shows the relay key as "sk-ant-...<last 20>"
#                      whatever its prefix, and burrow-cli's api-key-confirm answer
#                      (maskedApiKey) only accepts keys that start "sk-ant-", so the
#                      prompt is never answered. Needs a burrow-cli change + pin bump.
#   --seed-key-approval PASS: channel on, DM round trip, restart, 401/200.
#   --env old_auth_token FAIL "Channels are not currently available" (the red control).
#
# MEASURED 2026-12-20 (Claude Code 2.1.295, model claude-sonnet-5-5, task 01a2946f):
#   default on the pin a1cc734 (v0.31.0)          PASS, nothing pre-approved: the
#                      api-key dialog cleared 7s (start) and 4s (restart) after
#                      launch, DM round trips, restart 401/200.
#   --cli-ref de01409  FAIL: the dialog is still in the pane 30s after launch (the
#                      red control for the cli fix).
#
# MEASURED 2026-12-20 (Claude Code 2.1.295, burrow-cli a1cc734, task 01a2951d),
# first /v1/messages:
#   --env no_tool_search  PASS: 206 tools, 0 deferred, 434,227 bytes.
#   --env current         PASS: 14 tools (MCP collapsed to one deferred
#                         placeholder), 69,211 bytes; advanced-tool-use-2025-11-20,
#                         no tool-search* beta, types ["custom"]. The DM turn loads
#                         the reply tool through ToolSearch (19 tools, 93,577 bytes),
#                         then replies; restart 401/200.
#
# MEASURED 2026-12-21 (Claude Code 2.1.354, tmux 3.7b, task 01a29a85):
#   burrow-cli 1f9ed89, claude-sonnet-5-5  FAIL: stuck at "Trust this folder?". On
#                      tmux 3.4 and later Claude Code draws that dialog's link
#                      without its URL, a wording that burrow-cli did not know.
#   burrow-cli f82d1be, claude-sonnet-5-5 and claude-opus-5-5  PASS, nothing
#                      pre-approved: every dialog answered, DM round trips, restart
#                      401/200, no --model in the argv, all 5 /v1/messages on the
#                      agent's model. First request: 14 tools, 1 deferred, about
#                      78.7 KB, types ["custom"].
#   Against the gateway's policy (burrow-cloud 1b22db9) nothing is REFUSED. New
#                      since 2.1.295, and dropped there: fallback-credit-2026-06-01
#                      (seen in some runs only). Gone since 2.1.295:
#                      prompt-caching-scope-2026-01-05 and
#                      mid-conversation-system-2026-04-07. Body fields are the same;
#                      context_management is still the only one dropped.
#
# MEASURED 2026-12-22 (Claude Code 2.1.354, burrow-cli fad709f, task 01a29bbf),
# in a Linux container, with the macOS check, the process-name kills and the
# ps -E call replaced in a scratch copy:
#   claude-sonnet-5-5, claude-opus-5-5 and claude-fable-5-2  PASS: all 8
#                      /v1/messages of each run carry max_tokens 32000, 6 with
#                      tools and 2 without (session titles). The cap was 32,000 then.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
SMOKE="$HERE/real_claude_channel_smoke"
PLATFORM="$REPO/apps/platform"
VERSIONS="$REPO/services/agent-host/versions.env"
NATIVE_LOGIN="$PLATFORM/lib/platform/agents/native_login.ex"

ENV_MODE=current
CLAUDE_VERSION=""
RESTART=1
FIXTURE_OUT=""
KEEP=0
SEED=0
CLI_REF_OVERRIDE=""
MODEL="${SMOKE_MODEL:-claude-sonnet-5-5}"
SHAPES_OUT=""
MAX_TOKENS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --env) ENV_MODE="$2"; shift 2 ;;
    --claude-version) CLAUDE_VERSION="$2"; shift 2 ;;
    --no-restart) RESTART=0; shift ;;
    --fixture-out) FIXTURE_OUT="$2"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    --seed-key-approval) SEED=1; shift ;;
    --cli-ref) CLI_REF_OVERRIDE="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --shapes-out) SHAPES_OUT="$2"; shift 2 ;;
    --max-tokens) MAX_TOKENS="$2"; shift 2 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$ENV_MODE" in current|old_auth_token|no_tool_search) ;; *) echo "--env must be current, old_auth_token or no_tool_search" >&2; exit 2 ;; esac

# The output cap core ships for $MODEL (task 01a29bbf): its line in the
# @claude_max_output_tokens table, else @claude_max_output_tokens_default. No
# other fallback: a guess here would check the ledger against a number nobody
# ships. Anything in the table it cannot read is an error, not an unlisted model.
shipped_max_tokens() {
  awk -v model="$MODEL" '
    function die(why) { print "real-claude-channel-smoke: " why " in " FILENAME "; fix the script or pass --max-tokens N" > "/dev/stderr"; bad = 1; exit 1 }
    function number(v) { sub(/[[:space:]]+$/, "", v); if (v !~ /^[1-9][0-9_]*$/) die("not one plain number: " v); gsub(/_/, "", v); return v }
    /^[[:space:]]*@claude_max_output_tokens[[:space:]]+%[{][[:space:]]*$/ { if (tables++) die("two @claude_max_output_tokens tables"); inside = 1; next }
    /^[[:space:]]*@claude_max_output_tokens_default[[:space:]]/ { if (def != "") die("two @claude_max_output_tokens_default lines"); v = $0; sub(/^[[:space:]]*@claude_max_output_tokens_default[[:space:]]+/, "", v); def = number(v); next }
    inside && /^[[:space:]]*[}][[:space:]]*$/ { inside = 0; next }
    inside {
      if ($0 !~ /^[[:space:]]*"[^"]+"[[:space:]]*=>[[:space:]]*[^[:space:]]/) die("cannot read this line of @claude_max_output_tokens: " $0)
      split($0, part, "\""); v = $0; sub(/^[^=]*=>[[:space:]]*/, "", v); sub(/,[[:space:]]*$/, "", v); v = number(v); rows++
      if (part[2] == model) { if (own != "") die("two lines for " model); own = v }
    }
    END {
      if (bad) exit 1
      if (tables != 1 || inside || rows == 0) die("no @claude_max_output_tokens table")
      if (def == "") die("no @claude_max_output_tokens_default line")
      print (own != "" ? own : def)
    }' "$NATIVE_LOGIN"
}
[ -n "$MAX_TOKENS" ] || MAX_TOKENS="$(shipped_max_tokens)" || exit 2
[[ "$MAX_TOKENS" =~ ^[1-9][0-9]*$ ]] || { echo "real-claude-channel-smoke: --max-tokens must be a whole number, got: $MAX_TOKENS" >&2; exit 2; }

# NEVER talk to the caller's tmux server: with $TMUX set, tmux ignores
# TMUX_TMPDIR and `kill-server` would end the operator's own sessions. Every
# tmux call below names the agent's scratch socket with -S.
unset TMUX TMUX_PANE

[ "$(uname -s)" = Darwin ] || { echo "real-claude-channel-smoke: Mac mini only" >&2; exit 2; }
[ -z "${CI:-}" ] || { echo "real-claude-channel-smoke: never in CI" >&2; exit 2; }
for t in bun npm tmux elixir mix curl lsof; do
  command -v "$t" >/dev/null || { echo "real-claude-channel-smoke: $t is required" >&2; exit 2; }
done

pin() { sed -n "s/^$1=//p" "$VERSIONS" | tr -d '[:space:]'; }
[ -n "$CLAUDE_VERSION" ] || CLAUDE_VERSION="$(pin CLAUDE_CODE_VERSION)"
CLI_REF="${CLI_REF_OVERRIDE:-$(pin BURROW_CLI_REF)}"
[ -n "$CLI_REF" ] || { echo "real-claude-channel-smoke: no burrow-cli ref" >&2; exit 2; }

SCRATCH="$(cd "$(mktemp -d /private/tmp/real-claude-smoke.XXXXXX)" && pwd -P)"
chmod 700 "$SCRATCH"
OUT="$SCRATCH/smoke.out"
exec > >(tee -a "$OUT") 2>&1

say() { echo "$(date -u +%H:%M:%S) [smoke] $*"; }
RESULT=1
FAIL_REASON=""

# ── Ports, names, per-run placeholders ───────────────────────────────────
free_port() {
  local p="$1"
  while lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; do p=$((p + 1)); done
  echo "$p"
}
STUB_PORT="$(free_port 4791)"
CORE_PORT="$(free_port $((STUB_PORT + 1)))"
DB="smoke_01a290c5_$$"
NODE="smoke01a290c5_$$"
NODE_FULL="$NODE@127.0.0.1"  # long names on loopback: the mini's short hostname does not resolve
COOKIE="smoke$(openssl rand -hex 12)"
LINK_TOKEN="blt_smoke_$(openssl rand -hex 16)"
GATEWAY_TOKEN="bgw_smoke_$(openssl rand -hex 16)"
OWNER_EMAIL="smoke@localhost"
DATABASE_URL="postgres://${PGUSER:-postgres}:${PGPASSWORD:-postgres}@127.0.0.1:${PGPORT:-5432}/$DB"

HOME_DIR="$SCRATCH/home"
WORK="$SCRATCH/work"
TMUX_DIR="$SCRATCH/tmux"
TMUX_SOCK="$TMUX_DIR/tmux-$(id -u)/default"  # where the runner's tmux (TMUX_TMPDIR=$TMUX_DIR) puts its server
stmux() { tmux -S "$TMUX_SOCK" "$@"; }
ENV_FILE="$SCRATCH/agent.env"
LEDGER="$SCRATCH/ledger.jsonl"
FIXTURE="$SCRATCH/ledger.redacted.jsonl"
CORE_LOG="$SCRATCH/core.log"
STUB_LOG="$SCRATCH/stub.log"
RUNNER_LOG="$SCRATCH/runner.log"
PANE="$SCRATCH/pane.txt"
mkdir -p "$HOME_DIR" "$WORK" "$TMUX_DIR"
chmod 700 "$HOME_DIR" "$TMUX_DIR"

STUB_PID=""
CORE_PID=""
RUNNER_PIDFILE="$SCRATCH/runner.pid"

# ── Teardown ─────────────────────────────────────────────────────────────
stop_runner() {
  if [ -f "$RUNNER_PIDFILE" ]; then
    local pid
    pid="$(cat "$RUNNER_PIDFILE")"
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -KILL "$pid" 2>/dev/null || true
    rm -f "$RUNNER_PIDFILE"
  fi
  if [ -S "$TMUX_SOCK" ]; then stmux kill-server 2>/dev/null || true; fi
}

teardown() {
  local rc=$?
  set +e
  stop_runner
  # burrow-cli's own detached children (watch --host-only) run with the scratch HOME.
  pkill -f "$SCRATCH/burrow" 2>/dev/null
  [ -n "$STUB_PID" ] && kill "$STUB_PID" 2>/dev/null
  if [ -n "$CORE_PID" ]; then
    kill "$CORE_PID" 2>/dev/null
    for _ in $(seq 1 20); do kill -0 "$CORE_PID" 2>/dev/null || break; sleep 0.5; done
    kill -KILL "$CORE_PID" 2>/dev/null
  fi
  pkill -f "name $NODE_FULL" 2>/dev/null
  if [ "$KEEP" = 1 ]; then
    say "kept $SCRATCH and database $DB"
  else
    (cd "$PLATFORM" && MIX_ENV=dev DATABASE_URL="$DATABASE_URL" mix ecto.drop --force >/dev/null 2>&1)
    say "dropped database $DB"
  fi
  if [ "$RESULT" = 0 ]; then say "RESULT: PASS (env=$ENV_MODE claude=$CLAUDE_VERSION burrow-cli=$CLI_REF model=$MODEL)"
  else say "RESULT: FAIL (env=$ENV_MODE claude=$CLAUDE_VERSION burrow-cli=$CLI_REF model=$MODEL): ${FAIL_REASON:-exit $rc}"; fi
  if [ "$KEEP" != 1 ]; then
    exec 1>&- 2>&-
    sleep 0.2
    rm -rf "$SCRATCH"
  fi
  [ "$RESULT" = 0 ] && exit 0 || exit 1
}
trap teardown EXIT
trap 'FAIL_REASON="interrupted"; exit 1' INT TERM

dump_pane() {
  [ -s "$PANE" ] || return 0
  say "pane (through the agent host's redactor):"
  bun "$SMOKE/host_shim.ts" redact "$PANE" | sed 's/^/  | /'
}
fail() {
  FAIL_REASON="$*"
  say "FAIL: $*"
  dump_pane
  RESULT=1
  exit 1
}

wait_for() { # wait_for <seconds> <description> <cmd...>
  local secs="$1" what="$2"; shift 2
  local deadline=$(( $(date +%s) + secs ))
  until "$@"; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "timed out after ${secs}s waiting for $what"
    sleep 1
  done
}

rpc() { # rpc <args...> -> the RIG line's JSON
  local encoded=() a
  for a in "$@"; do encoded+=("$(printf '%s' "$a" | base64 | tr -d '\n')"); done
  elixir --name "ctl$RANDOM$$@127.0.0.1" --cookie "$COOKIE" --hidden --rpc-eval "$NODE_FULL" \
    "args = Enum.map(~w(${encoded[*]}), &Base.decode64!/1); Code.eval_string(File.read!(\"$SMOKE/rig.exs\"), [args: args], file: \"$SMOKE/rig.exs\")" \
    2>>"$SCRATCH/rpc.err" | sed -n 's/^RIG //p' | tail -1
}
jget() { bun -e 'const o=JSON.parse(process.argv[1]||"{}"); const v=o[process.argv[2]]; console.log(Array.isArray(v)?v.join(" "):(v ?? ""))' "$1" "$2"; }

say "scratch $SCRATCH; claude $CLAUDE_VERSION; burrow-cli $CLI_REF$([ -n "$CLI_REF_OVERRIDE" ] && echo " (--cli-ref, not the pin)"); model $MODEL; env=$ENV_MODE; max_tokens $MAX_TOKENS"

# ── 1. Claude Code and burrow-cli at the pins ────────────────────────────
say "installing @anthropic-ai/claude-code@$CLAUDE_VERSION into scratch"
npm i -g --prefix "$SCRATCH/claude" --no-fund --no-audit --loglevel=error \
  "@anthropic-ai/claude-code@$CLAUDE_VERSION" >"$SCRATCH/npm.log" 2>&1 || fail "npm install failed (see npm.log)"
got="$("$SCRATCH/claude/bin/claude" --version 2>/dev/null | awk '{print $1}')"
[ "$got" = "$CLAUDE_VERSION" ] || fail "scratch claude reports $got, wanted $CLAUDE_VERSION"

say "installing burrow-cli at $CLI_REF into scratch"
curl -fsSL "https://raw.githubusercontent.com/GetBurrowing/burrow-cli/$CLI_REF/install.sh" -o "$SCRATCH/burrow-install.sh"
mkdir -p "$SCRATCH/burrow/bin" "$SCRATCH/burrow/share"
BURROW_CLI_REF="$CLI_REF" XDG_BIN_HOME="$SCRATCH/burrow/bin" XDG_DATA_HOME="$SCRATCH/burrow/share" \
  sh "$SCRATCH/burrow-install.sh" </dev/null >"$SCRATCH/burrow-install.log" 2>&1 || fail "burrow-cli install failed"
say "burrow-cli $("$SCRATCH/burrow/bin/burrow" --version)"

AGENT_PATH="$SCRATCH/claude/bin:$SCRATCH/burrow/bin:$HOME_DIR/.local/bin:$(dirname "$(command -v bun)"):$(dirname "$(command -v tmux)"):$(dirname "$(command -v node)"):/usr/bin:/bin:/usr/sbin:/sbin"
agent_burrow() { env -i HOME="$HOME_DIR" PATH="$AGENT_PATH" TMUX_TMPDIR="$TMUX_DIR" LANG=en_US.UTF-8 "$SCRATCH/burrow/bin/burrow" "$@"; }

# ── 2. The stub Burrow Cloud ─────────────────────────────────────────────
say "stub gateway on 127.0.0.1:$STUB_PORT"
STUB_PORT="$STUB_PORT" STUB_LEDGER="$LEDGER" STUB_LINK_TOKEN="$LINK_TOKEN" STUB_GATEWAY_TOKEN="$GATEWAY_TOKEN" \
  STUB_MODEL="$MODEL" STUB_SHAPES="$([ -n "$SHAPES_OUT" ] && echo 1 || echo 0)" bun "$SMOKE/stub_gateway.ts" >"$STUB_LOG" 2>&1 &
STUB_PID=$!
: >"$LEDGER"
stub_up() { curl -fs -o /dev/null -H "authorization: Bearer $LINK_TOKEN" "http://127.0.0.1:$STUB_PORT/api/installs/v1/link"; }
wait_for 20 "the stub gateway" stub_up

# ── 3. core on its own database, linked to the stub ──────────────────────
say "core dev server on 127.0.0.1:$CORE_PORT, database $DB"
(
  cd "$PLATFORM"
  unset BURROW_FAKE_AGENT_HOST AGENT_HOST_TOKEN
  export MIX_ENV=dev DATABASE_URL PORT="$CORE_PORT" PHX_BIND_IP=127.0.0.1 \
    AGENT_HOST_CORE_URL="http://127.0.0.1:$CORE_PORT" \
    BURROW_CLOUD_URL="http://127.0.0.1:$STUB_PORT" BURROW_CLOUD_LINK_TOKEN="$LINK_TOKEN"
  mix ecto.create >/dev/null && mix ecto.migrate >/dev/null
) >"$SCRATCH/migrate.log" 2>&1 || fail "could not create/migrate $DB (see migrate.log)"
(
  cd "$PLATFORM"
  unset BURROW_FAKE_AGENT_HOST AGENT_HOST_TOKEN
  export MIX_ENV=dev DATABASE_URL PORT="$CORE_PORT" PHX_BIND_IP=127.0.0.1 \
    AGENT_HOST_CORE_URL="http://127.0.0.1:$CORE_PORT" \
    BURROW_CLOUD_URL="http://127.0.0.1:$STUB_PORT" BURROW_CLOUD_LINK_TOKEN="$LINK_TOKEN"
  exec elixir --name "$NODE_FULL" --cookie "$COOKIE" -S mix phx.server
) >"$CORE_LOG" 2>&1 &
CORE_PID=$!
core_up() { curl -fs -o /dev/null "http://127.0.0.1:$CORE_PORT/health"; }
wait_for 900 "core to answer /health" core_up

curl -fs -o /dev/null "http://127.0.0.1:$CORE_PORT/dev/login?as=smoke" || fail "dev login failed"
metered() { [ "$(jget "$(rpc 'metered?')" metered)" = true ]; }
wait_for 60 "core to apply the stub's link (metered available)" metered

setup="$(rpc setup "$OWNER_EMAIL" "$MODEL")"
AGENT_ID="$(jget "$setup" agent_id)"
SPACE_ID="$(jget "$setup" space_id)"
[ -n "$AGENT_ID" ] && [ -n "$SPACE_ID" ] || fail "could not create the metered agent and its DM (rpc.err)"
say "metered agent $AGENT_ID, DM $SPACE_ID"

# ── 4/5. start the agent as the agent host does ──────────────────────────
start_agent() { # start_agent <label>
  local names v
  rpc start "$AGENT_ID" "$SCRATCH/start.json" "$ENV_MODE" >/dev/null
  [ -s "$SCRATCH/start.json" ] || fail "no agent.start payload"
  bun "$SMOKE/host_shim.ts" prepare "$SCRATCH/start.json" "$HOME_DIR" "$WORK" "$ENV_FILE" "$SEED" >/dev/null
  [ ! -e "$SCRATCH/start.json" ] || fail "the start payload was not removed"
  names="$(bun "$SMOKE/host_shim.ts" names "$ENV_FILE" | tr '\n' ' ')"
  say "$1: env file names: $names"
  case "$ENV_MODE" in
    current|no_tool_search)
      grep -q " ANTHROPIC_API_KEY " <<<" $names" || fail "$1: env has no ANTHROPIC_API_KEY"
      grep -q " ANTHROPIC_BASE_URL " <<<" $names" || fail "$1: env has no ANTHROPIC_BASE_URL"
      ! grep -q " ANTHROPIC_AUTH_TOKEN " <<<" $names" || fail "$1: env carries ANTHROPIC_AUTH_TOKEN"
      if [ "$ENV_MODE" = current ]; then
        grep -q " ENABLE_TOOL_SEARCH " <<<" $names" || fail "$1: env has no ENABLE_TOOL_SEARCH"
      else
        ! grep -q " ENABLE_TOOL_SEARCH " <<<" $names" || fail "$1: no_tool_search env carries ENABLE_TOOL_SEARCH"
      fi
      for v in ANTHROPIC_MODEL ANTHROPIC_SMALL_FAST_MODEL ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU,FABLE}_MODEL; do
        grep -q " $v " <<<" $names" || fail "$1: env has no $v"
      done
      ;;
    old_auth_token)
      grep -q " ANTHROPIC_AUTH_TOKEN " <<<" $names" || fail "$1: red control env has no ANTHROPIC_AUTH_TOKEN"
      ;;
  esac
  : >"$SCRATCH/prompt.seen"
  rm -f "$SCRATCH/prompt.seen"
  bun "$SMOKE/host_shim.ts" launch "$ENV_FILE" "$HOME_DIR" "$WORK" "$TMUX_DIR" "$AGENT_PATH" "$RUNNER_LOG" "$RUNNER_PIDFILE" >/dev/null
  LAUNCHED_AT="$(date +%s)"
  say "$1: runner started (agent host runner.ts, burrow claude --session suite-agent --remote-terminal)"
  key_prompt_cleared "$1"
}

KEY_PROMPT="Do you want to use this API key"
key_prompt_cleared() { # key_prompt_cleared <label>: the api-key dialog must be gone from the pane 30s after launch
  local seen=0 now
  while :; do
    now="$(date +%s)"
    check_pane
    if grep -q "$KEY_PROMPT" "$PANE" 2>/dev/null; then seen=1
    elif [ "$seen" = 1 ]; then
      say "$1: the \"$KEY_PROMPT?\" dialog was cleared $(( now - LAUNCHED_AT ))s after launch, no keystroke from the smoke"
      return 0
    fi
    if [ $(( now - LAUNCHED_AT )) -ge 30 ]; then
      if grep -q "$KEY_PROMPT" "$PANE" 2>/dev/null; then
        fail "$1: the \"$KEY_PROMPT?\" dialog is still in the pane 30s after launch"
      fi
      say "$1: no \"$KEY_PROMPT?\" dialog in the pane 30s after launch"
      return 0
    fi
    sleep 1
  done
}

PROMPT_SEEN_AT=""
LAUNCHED_AT=""
check_pane() { # capture once; fail on the forbidden screens and a stuck key prompt
  stmux capture-pane -p -J -t "=suite-agent:" -S -300 >"$PANE" 2>/dev/null || return 0
  if grep -q "Channels are not currently available" "$PANE"; then fail "the pane showed \"Channels are not currently available\""; fi
  if grep -q "Both ANTHROPIC_AUTH_TOKEN and ANTHROPIC_API_KEY" "$PANE"; then fail "the pane showed the both-keys warning"; fi
  if grep -q "Do you want to use this API key" "$PANE"; then
    if [ -z "$PROMPT_SEEN_AT" ]; then
      PROMPT_SEEN_AT="$(date +%s)"
      say "the \"use this API key?\" prompt is up; burrow-cli must answer it. Claude shows the key as: $(grep -o 'ANTHROPIC_API_KEY: [^ ]*' "$PANE" | head -1 | sed -E 's/brk_/<relay-prefix>/; s/sk-ant-/<mask-prefix>-/; s/[A-Za-z0-9_-]{6,}$/<tail>/')"
    fi
    [ $(( $(date +%s) - PROMPT_SEEN_AT )) -le 30 ] || fail "the \"Do you want to use this API key?\" dialog was not answered within 30s"
    [ -z "$LAUNCHED_AT" ] || [ $(( $(date +%s) - LAUNCHED_AT )) -le 30 ] || fail "the \"Do you want to use this API key?\" dialog is still in the pane more than 30s after launch"
  elif [ -n "$PROMPT_SEEN_AT" ]; then
    say "the API key prompt was answered after $(( $(date +%s) - PROMPT_SEEN_AT ))s with no keystroke from the smoke"
    PROMPT_SEEN_AT=""
  fi
  return 0
}
pane_ready() {
  check_pane
  local st
  st="$(agent_burrow pane-status --session suite-agent 2>/dev/null | tail -1)"
  [ "$(jget "$st" state)" = ready ]
}

round_trip() { # round_trip <label>
  local nonce posted mid found res=""
  nonce="SMOKE-$(openssl rand -hex 6)"
  posted="$(rpc post "$SPACE_ID" "$OWNER_EMAIL" "Smoke check $nonce: please answer this DM over the channel.")"
  mid="$(jget "$posted" message_id)"
  [ -n "$mid" ] || fail "$1: could not post the DM"
  say "$1: posted DM $mid ($nonce); waiting up to 120s for the agent's reply"
  local deadline=$(( $(date +%s) + 120 ))
  while :; do
    check_pane
    res="$(rpc reply "$SPACE_ID" "$AGENT_ID" "smoke pong $nonce")"
    found="$(jget "$res" found)"
    [ "$found" = true ] && break
    if [ "$(date +%s)" -ge "$deadline" ]; then
      say "$1: reply tool results the stub saw: $(grep -o '"tool_result":{[^}]*}' "$LEDGER" | sed 's/brk_/<relay-prefix>/g' | tail -2)"
      fail "$1: no DM reply from the agent within 120s (last lookup: $res)"
    fi
    sleep 2
  done
  say "$1: the agent replied in the DM ($(rpc reply "$SPACE_ID" "$AGENT_ID" "smoke pong $nonce"))"
  grep -q "\"channel_message_ids\":\[[^]]*\"$mid\"" "$LEDGER" || fail "$1: the stub ledger has no line for DM $mid"
  grep -q '"reply_tool":"[^"]*_reply"' <<<"$(grep "\"channel_message_ids\":\[[^]]*\"$mid\"" "$LEDGER")" || fail "$1: no ledger line for $mid is the reply tool call"
  if grep -q '"reply_tool":"ToolSearch"' <<<"$(grep "\"channel_message_ids\":\[[^]]*\"$mid\"" "$LEDGER")"; then
    say "$1: the reply tool was deferred; the turn loaded it through ToolSearch first"
  fi
  say "$1: ledger line(s) for the turn: $(grep -c "\"$mid\"" "$LEDGER")"
}

relay_status() { # relay_status <envfile> -> http status of GET /v1/models with that file's key in x-api-key
  local hdr="$SCRATCH/hdr.$$"
  # shellcheck disable=SC2016 # $ is a JS regex anchor inside bun -e, not shell
  ( umask 077
    bun -e '
      const fs=require("fs"); const t=fs.readFileSync(process.argv[1],"utf8");
      const m=/^ANTHROPIC_(?:API_KEY|AUTH_TOKEN)=(.*)$/m.exec(t); if(!m) process.exit(3);
      let v=m[1]; if(v.startsWith("\x27")&&v.endsWith("\x27")) v=v.slice(1,-1).replace(/\\([\x27\\])/g,"$1");
      fs.writeFileSync(process.argv[2], "x-api-key: "+v+"\n", {mode:0o600});' "$1" "$hdr" )
  curl -s -o /dev/null -w '%{http_code}' -H @"$hdr" "http://127.0.0.1:$CORE_PORT/api/agents/llm/v1/models"
  rm -f "$hdr"
}

leak_check() {
  local pat="$SCRATCH/keys.pat"
  ( umask 077
    bun -e '
      const fs=require("fs"); const out=[];
      for (const f of process.argv.slice(2)) { if (!fs.existsSync(f)) continue;
        for (const m of fs.readFileSync(f,"utf8").matchAll(/^(?:ANTHROPIC_(?:API_KEY|AUTH_TOKEN))=\x27?([^\x27\n]+)/mg)) out.push(m[1]); }
      fs.writeFileSync(process.argv[1], out.join("\n")+"\n", {mode:0o600});' "$pat" "$ENV_FILE" "$SCRATCH/agent.env.prev" )
  local f hits=""
  for f in "$OUT" "$CORE_LOG" "$STUB_LOG" "$RUNNER_LOG" "$LEDGER" "$LEDGER.shapes.jsonl" "$FIXTURE" "$PANE" "$SCRATCH/rpc.err" "$HOME_DIR"/.burrow*/*.log; do
    [ -f "$f" ] || continue
    if grep -qFf "$pat" "$f"; then hits="$hits $(basename "$f")"; fi
  done
  rm -f "$pat"
  [ -z "$hits" ] || fail "a relay key value appears in:$hits"
  if grep -q "brk_" "$FIXTURE"; then fail "the fixture contains \"brk_\""; fi
  if grep -q "brk_" "$OUT"; then fail "the smoke's own output contains \"brk_\""; fi
  say "leak check: no key value in any log, pane capture, ledger or fixture"
}

write_fixture() {
  bun -e '
    const fs=require("fs");
    const lines=fs.readFileSync(process.argv[1],"utf8").split("\n").filter(Boolean).map(l=>JSON.parse(l))
      .filter(o=>o.path && o.path.includes("/anthropic/"))
      .map(({ts, channel_message_ids, tool_result, reply_input, ...o})=>({...o, tool_result_is_error: tool_result ? tool_result.is_error : null, carried_channel_message: Array.isArray(channel_message_ids) && channel_message_ids.length>0}));
    fs.writeFileSync(process.argv[2], lines.map(o=>JSON.stringify(o)).join("\n")+"\n");' "$LEDGER" "$FIXTURE"
}

claude_process() { # the launched Claude Code: from the scratch prefix, and its ANTHROPIC_* / ENABLE_TOOL_SEARCH env NAMES (never values)
  local pane_pid pid="" p exe names args
  pane_pid="$(stmux list-panes -t "=suite-agent:" -F '#{pane_pid}' 2>/dev/null | head -1)"
  [ -n "$pane_pid" ] || fail "$1: no suite-agent pane"
  for p in "$pane_pid" $(pgrep -P "$pane_pid" || true); do
    exe="$(lsof -a -p "$p" -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)"
    case "$exe" in "$SCRATCH/claude/"*) pid="$p"; break ;; esac
  done
  [ -n "$pid" ] || fail "$1: the pane's Claude Code is not the scratch $CLAUDE_VERSION binary"
  names="$(ps -E -ww -o command= -p "$pid" | tr ' ' '\n' | sed -n 's/^\(ANTHROPIC_[A-Z_]*\)=.*/\1/p; s/^\(ENABLE_TOOL_SEARCH\)=.*/\1/p' | sort -u | tr '\n' ' ')"
  say "$1: Claude Code pid $pid runs the scratch $CLAUDE_VERSION binary; its ANTHROPIC_* / ENABLE_TOOL_SEARCH names: $names"
  if [ "$ENV_MODE" != old_auth_token ]; then
    grep -q " ANTHROPIC_API_KEY " <<<" $names" || fail "$1: the Claude Code process has no ANTHROPIC_API_KEY"
    ! grep -q " ANTHROPIC_AUTH_TOKEN " <<<" $names" || fail "$1: the Claude Code process has ANTHROPIC_AUTH_TOKEN"
  fi
  if [ "$ENV_MODE" = current ]; then
    grep -q " ENABLE_TOOL_SEARCH " <<<" $names" || fail "$1: the Claude Code process has no ENABLE_TOOL_SEARCH"
  fi
  # burrow-cli hands the agent host's launch arguments to Claude Code verbatim.
  args="$(ps -ww -o args= -p "$pid")"
  grep -q -e "--continue" -e "--dangerously-load-development-channels" <<<"$args" || fail "$1: could not read Claude Code's argv"
  ! grep -q -e "--model" <<<"$args" || fail "$1: the launch passed --model to a credits agent"
  say "$1: Claude Code's argv has no --model"
}

model_check() { # every /v1/messages the gateway got names the agent's model (task 01a29a85)
  local total others
  total="$(grep -c '"path":"[^"]*/v1/messages"' "$LEDGER" || true)"
  [ "$total" -gt 0 ] || fail "no /v1/messages in the ledger"
  others="$(grep '"path":"[^"]*/v1/messages"' "$LEDGER" | grep -vF "\"model\":\"$MODEL\"" | grep -o '"model":"[^"]*"' | sort | uniq -c | tr '\n' ' ' || true)"
  [ -z "$others" ] || fail "/v1/messages lines name another model than $MODEL: $others"
  say "ledger: all $total /v1/messages name $MODEL"
}

side_request() { # a prompt typed in the pane makes Claude Code ask for a session title, a request without tools (task 01a29bbf)
  side_seen() { grep '"path":"[^"]*/v1/messages"' "$LEDGER" | grep -q '"tool_count":0,'; }
  stmux send-keys -t "=suite-agent:" -l "Say hello in one word." && sleep 1 && stmux send-keys -t "=suite-agent:" Enter || fail "could not type a prompt into the pane"
  wait_for 60 "a side request (no tools) in the ledger" side_seen
  say "side request: Claude Code sent $(grep '"path":"[^"]*/v1/messages"' "$LEDGER" | grep -c '"tool_count":0,') /v1/messages without tools"
}

max_tokens_check() { # every /v1/messages the gateway got carries the output cap (task 01a29bbf)
  local out rc=0
  out="$(bun -e '
    const fs = require("fs"); const want = Number(process.argv[2]);
    const all = fs.readFileSync(process.argv[1], "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l))
      .filter((o) => typeof o.path === "string" && o.path.endsWith("/v1/messages"));
    const seen = {};
    for (const o of all) { const k = `max_tokens=${o.max_tokens} ${o.tool_count > 0 ? "with tools" : "without tools"}`; seen[k] = (seen[k] ?? 0) + 1; }
    for (const [k, n] of Object.entries(seen)) console.log(`ledger: ${n} /v1/messages ${k}`);
    process.exit(all.length > 0 && all.every((o) => o.max_tokens === want) ? 0 : 1);' "$LEDGER" "$MAX_TOKENS")" || rc=$?
  while IFS= read -r l; do say "$l"; done <<<"$out"
  [ "$rc" = 0 ] || fail "not every /v1/messages carries max_tokens $MAX_TOKENS (see above)"
  say "ledger: every /v1/messages carries max_tokens $MAX_TOKENS"
}

tool_search_check() { # the first /v1/messages: print its size; with --env current, assert the tool-search shape (task 01a2951d)
  local first out rc=0
  first="$(grep '"path":"[^"]*/v1/messages"' "$LEDGER" | head -1)"
  [ -n "$first" ] || fail "no /v1/messages in the ledger"
  # shellcheck disable=SC2016 # $ is a JS regex anchor inside bun -e, not shell
  out="$(bun -e '
    const o = JSON.parse(process.argv[1]); const mode = process.argv[2];
    const beta = o.anthropic_beta ?? []; const n = o.tool_count ?? 0; const d = o.deferred_tool_count ?? 0;
    console.log(`first /v1/messages: tool_count=${n} deferred=${d} body_bytes=${o.body_bytes} tool_types=${JSON.stringify(o.tool_types)} betas=${beta.join(",")}`);
    if (mode !== "current") process.exit(0);
    const bad = [];
    if (!beta.includes("advanced-tool-use-2025-11-20")) bad.push("no advanced-tool-use-2025-11-20 beta");
    if (beta.some((b) => b.startsWith("tool-search"))) bad.push("a tool-search* beta");
    if (JSON.stringify(o.tool_types) !== JSON.stringify(["custom"])) bad.push(`tool_types ${JSON.stringify(o.tool_types)}, wanted ["custom"]`);
    if (d < 1) bad.push("no tool with defer_loading: true");
    if (n - d < 1) bad.push("no tool without defer_loading");
    if (bad.length) { console.log("TOOL_SEARCH_BAD " + bad.join("; ")); process.exit(1); }' "$first" "$ENV_MODE")" || rc=$?
  while IFS= read -r l; do say "$l"; done <<<"$out"
  [ "$rc" = 0 ] || fail "the first /v1/messages does not have the tool-search shape (see above)"
}

phase() { # phase <label>
  start_agent "$1"
  wait_for 180 "$1: burrow pane-status to read ready" pane_ready
  [ -n "$PROMPT_SEEN_AT" ] && fail "$1: ready while the API key prompt is still up"
  say "$1: pane-status ready"
  claude_process "$1"
  round_trip "$1"
}

phase "start"
tool_search_check
side_request

if [ "$ENV_MODE" = current ]; then
  grep -q "authenticated via=x-api-key agent=$AGENT_ID path=/api/agents/llm/v1/messages" "$CORE_LOG" ||
    fail "core logged no x-api-key authentication for /v1/messages"
  ! grep -q "authenticated via=bearer agent=$AGENT_ID" "$CORE_LOG" || fail "core logged a Bearer authentication"
  say "core: POST /api/agents/llm/v1/messages authenticated via x-api-key ($(grep -c "authenticated via=x-api-key agent=$AGENT_ID path=/api/agents/llm/v1/messages" "$CORE_LOG") calls)"
fi

if [ "$RESTART" = 1 ]; then
  cp -p "$ENV_FILE" "$SCRATCH/agent.env.prev"
  say "restart: stopping the runner"
  stop_runner
  phase "restart"
  old="$(relay_status "$SCRATCH/agent.env.prev")"
  new="$(relay_status "$ENV_FILE")"
  say "restart: relay answers the previous key $old, the new key $new"
  [ "$old" = 401 ] || fail "restart: the previous key got $old from the relay, wanted 401"
  [ "$new" = 200 ] || fail "restart: the new key got $new from the relay, wanted 200"
fi

say "ledger: $(wc -l <"$LEDGER" | tr -d ' ') gateway calls; claude ran $("$SCRATCH/claude/bin/claude" --version | awk '{print $1}')"
model_check
max_tokens_check
write_fixture
leak_check
if [ -n "$FIXTURE_OUT" ]; then cp "$FIXTURE" "$FIXTURE_OUT"; say "fixture copied to $FIXTURE_OUT"; fi
if [ -n "$SHAPES_OUT" ]; then
  [ -s "$LEDGER.shapes.jsonl" ] || fail "--shapes-out: the stub recorded no shapes"
  if grep -q -e "brk_" -e "sk-ant" "$LEDGER.shapes.jsonl"; then fail "the shapes file contains a key prefix"; fi
  cp "$LEDGER.shapes.jsonl" "$SHAPES_OUT"; say "shapes ($(wc -l <"$LEDGER.shapes.jsonl" | tr -d ' ') requests) copied to $SHAPES_OUT"
fi
RESULT=0
