#!/usr/bin/env bash
# Fresh-install meetings proof (core task 01a223a2 stage 5), on a throwaway VM.
#
#   meetings.sh --name <id> --workdir <dir> --src <clone> --core-image <ref>
#               --https-port <p> --ssh-port <p> [--keep]
#   meetings.sh --check-render <render dir>
#
# Steps, each printing one result line (PASS / FAIL / WAITING_ON / NOT_RUN):
#   (a) `setup init --from deployment/examples/single-host.install.toml` with
#       only the required inputs (name, domain) and ZERO manifest edits, then
#       render, boot a throwaway VM (vm-up.sh), preload, start.
#   (b) wait for /health `meetings`; print every piece's state word. On a tier
#       where no local speech model fits (every measured tier today) the
#       NORMAL path is device transcription: transcription_primary reads
#       reduced with reason local_speech_tier_too_small, and server STT is
#       WAITING_ON. Other pieces whose fix is a separate task are WAITING_ON.
#   (c) two browser participants: NOT_RUN (see the line for why).
#   (d) the kill matrix, server side: what this target can show without a
#       browser.
#   (e) key-ref removal: copies of the render with LIVEKIT_API_SECRET removed,
#       and with a hosted STT route but no STT_API_KEY, must FAIL
#       `--check-render` naming the piece and the key NAME.
# Then tears the VM down (vm-down.sh) unless --keep, and writes the result
# lines to <workdir>/meetings-proof-results.md.
#
# Exit status: non-zero on any FAIL or NOT_RUN. WAITING_ON (a filed task id),
# OWNER_ACTION (the install's owner does it) and DECISION_PENDING (a product
# decision) are not misses.
# Prints piece names, states, reason codes and key NAMES only: never a value,
# never user-data or secrets.env.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

results=()
misses=0

# Every render copy this script makes OUTSIDE the workdir (vm-down removes
# the workdir and nothing beside it). A copy carries secrets.env, and
# user-data where the target renders one, so each goes on every exit path:
# the normal end, an error exit, and INT/TERM (v3 stage 5).
copies=()
scrub_copies() {
  local c
  for c in "${copies[@]}"; do rm -rf "$c"; done
  copies=()
}
armed=0
on_exit() {
  local rc=$?
  if [[ $armed -eq 1 ]]; then teardown; fi
  scrub_copies
  return $rc
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
line() {
  results+=("$*")
  echo "$*"
  case "$1" in FAIL | NOT_RUN) misses=$((misses + 1)) ;; esac
}

# The secret names a render's core-platform needs for meetings, checked by
# NAME in secrets.env (values never read out).
has_name() { grep -q "^$1=" "$2"; }

check_render() {
  local render=$1 bad=0 secrets compose primary
  secrets=$render/secrets.env
  compose=$render/compose.yaml
  [[ -f "$secrets" && -f "$compose" ]] || die "not a render: $render"
  # LIVEKIT_API_KEY is a public key id in compose; the secret half is in
  # secrets.env.
  if ! grep -q '^ *LIVEKIT_API_KEY: "' "$compose"; then
    echo "FAIL livekit missing_key LIVEKIT_API_KEY"
    bad=1
  fi
  if ! has_name LIVEKIT_API_SECRET "$secrets"; then
    echo "FAIL livekit missing_secret LIVEKIT_API_SECRET"
    bad=1
  fi
  primary=$(sed -n 's/^ *MEETINGS_STT_PRIMARY: "\(.*\)"$/\1/p' "$compose" | head -1)
  if [[ "$primary" == "hosted" ]] && ! has_name STT_API_KEY "$secrets"; then
    echo "FAIL transcription_primary missing_secret STT_API_KEY"
    bad=1
  fi
  [[ $bad -eq 0 ]] && echo "PASS render_keys livekit transcription_primary=${primary:-none}"
  return $bad
}

if [[ "${1:-}" == "--check-render" ]]; then
  check_render "${2:?render dir}"
  exit $?
fi

name="" workdir="" src="" core_image="" https_port="" ssh_port="" keep=0
while [[ $# -gt 0 ]]; do
  case "$1" in
  --name) name=$2; shift 2 ;;
  --workdir) workdir=$2; shift 2 ;;
  --src) src=$2; shift 2 ;;
  --core-image) core_image=$2; shift 2 ;;
  --https-port) https_port=$2; shift 2 ;;
  --ssh-port) ssh_port=$2; shift 2 ;;
  --keep) keep=1; shift ;;
  *) die "unknown argument $1" ;;
  esac
done
[[ -n "$name" && -n "$workdir" && -n "$src" && -n "$core_image" && -n "$https_port" && -n "$ssh_port" ]] ||
  die "--name, --workdir, --src, --core-image, --https-port and --ssh-port are required"
check_name "$name"
check_workdir "$name" "$workdir"
mkdir -p "$workdir"
# Logs and results live BESIDE the workdir: vm-down.sh removes the workdir.
logs="${workdir%/}-logs"
mkdir -p "$logs"
host="burrow-$name.test"
export PYTHONPATH="$src/deployment/installer"
# The proof records the branch sha when git is there; a host without git
# (the CI installer container) still runs the script and says so.
sha=$(git -C "$src" rev-parse HEAD 2>/dev/null) || sha=unknown
echo "meetings proof: id=$name sha=$sha"

tags=()
teardown() {
  if [[ $keep -eq 0 ]]; then
    if "$here/vm-down.sh" --name "$name" --workdir "$workdir" >"$logs/vm-down.log" 2>&1; then
      echo "TEARDOWN vm-down ok"
    elif grep -q "checks that hit: 1$" "$logs/vm-down.log" &&
      grep -q "^$$ .*meetings.sh" "$logs/vm-down.log"; then
      # vm-down's process check sees this script itself (its argv carries
      # the id); that one hit is the caller, not a leftover.
      echo "TEARDOWN vm-down ok (its one process hit is this script, pid $$)"
    else
      echo "TEARDOWN vm-down FAILED (see $logs/vm-down.log)"
    fi
    # `podman untag IMAGE` with no name removes EVERY name of the image;
    # name the one tag this run added.
    for t in "${tags[@]}"; do podman untag "$t" "$t" >/dev/null 2>&1 || true; done
    echo "TEARDOWN untagged ${#tags[@]} host image tags"
  fi
}

write_results() {
  {
    echo "# Meetings fresh-install proof results"
    echo
    echo "Generated by \`deployment/installer/proof/meetings.sh\` (core task 01a223a2"
    echo "stage 5). Branch sha \`$sha\`, run id \`$name\`, $(date -u +%Y-%m-%dT%H:%MZ)."
    echo "Target: single-host, fresh \`setup init\` from \`examples/single-host.install.toml\`."
    echo "Read against the stage 1 inventory (\`docs/operations/meetings-dependencies.md\`)."
    echo
    echo '```'
    printf '%s\n' "${results[@]}"
    echo '```'
  } >"$logs/meetings-proof-results.md"
}

# ── (a) fresh init, render, boot ─────────────────────────────────────────
inst=$workdir/install
rm -rf "$inst" "$workdir/render"
python3 -m burrow_install setup init --from "$src/deployment/examples/single-host.install.toml" \
  --dir "$inst" --name "burrow-$name" --domain "$host" </dev/null >"$logs/init.json" 2>&1 ||
  die "setup init failed (see init.json)"
python3 -m burrow_install render "$inst/install.toml" --out "$workdir/render" >"$logs/render.json" 2>&1 ||
  die "render failed (see render.json)"
line PASS a_init_render "$(grep -c 'container_name' "$workdir/render/compose.yaml") services" \
  "transcription=$(sed -n 's/^ *MEETINGS_TRANSCRIPTION: "\(.*\)"$/\1/p' "$workdir/render/compose.yaml")"
if check_render "$workdir/render" >/dev/null; then line PASS a_render_keys; else line FAIL a_render_keys; fi

# The render names ghcr.io/example/<svc> refs; point them at host images
# (the core build under test, the published files and memory services).
while read -r svc ref; do
  case "$svc" in
  core-platform) srcref=$core_image ;;
  files-service) srcref=ghcr.io/getburrowing/files-service:latest ;;
  memory-service) srcref=ghcr.io/getburrowing/memory-service:latest ;;
  *) continue ;;
  esac
  podman tag "$srcref" "$ref" && tags+=("$ref")
done < <(python3 - "$workdir/render/compose.yaml" <<'PY'
import re, sys
svc = None
for raw in open(sys.argv[1]):
    m = re.match(r"^  ([a-z0-9-]+):\s*$", raw)
    if m:
        svc = m.group(1)
    m = re.match(r'^    image: "(.*)"', raw)
    if m and svc:
        print(svc, m.group(1))
PY
)
armed=1

"$here/vm-up.sh" --name "$name" --workdir "$workdir" --render "$workdir/render" \
  --https-port "$https_port" --ssh-port "$ssh_port" >"$logs/vm-up.log" 2>&1 ||
  { line FAIL a_vm_up "see vm-up.log"; write_results; exit 1; }
# preload.sh compares layers by ref, and a digest-pinned ref loses its digest
# through `podman save | docker load`; the guest pulls those (public) refs
# itself, and preload gets a copy of the render without them.
pre=$logs/preload-render
rm -rf "$pre"
copies+=("$pre")
cp -R "$workdir/render" "$pre"
while read -r ref; do
  "$here/vm-exec.sh" --workdir "$workdir" -- sudo docker pull -q "$ref" >>"$logs/preload.log" 2>&1 ||
    { line FAIL a_pull_pinned "$ref"; write_results; exit 1; }
done < <(sed -n 's/^ *image: "\(.*@sha256:.*\)"$/\1/p' "$pre/compose.yaml")
sed -i '/^ *image: ".*@sha256:.*"$/d' "$pre/compose.yaml"
# The embeddings model the render names, fetched once into a host cache from
# the registry's pinned source and checked against its sha256.
model=$(sed -n 's#^ *- "/models/\(.*\.gguf\)"$#\1#p' "$workdir/render/compose.yaml" | head -1)
cache=${MODEL_CACHE:-$HOME/models/proof-cache}
mkdir -p "$cache"
read -r model_url model_sha < <(python3 - "$model" <<'PY'
import sys
from burrow_install import registry
src = next(v for v in registry.EMBEDDINGS_MODELS.values() if v["file"] == sys.argv[1])
print(src["url"], src["sha256"])
PY
)
if [[ ! -s "$cache/$model" ]]; then
  curl -fsSL -o "$cache/$model.part" "$model_url" && mv "$cache/$model.part" "$cache/$model"
fi
echo "$model_sha  $cache/$model" | sha256sum -c --quiet - ||
  { line FAIL a_model "sha256 of $model"; write_results; exit 1; }
"$here/preload.sh" --workdir "$workdir" --render "$pre" --pull-missing-public \
  --file "$cache/$model=models/$model" \
  >"$logs/preload.log" 2>&1 ||
  { line FAIL a_preload "see preload.log"; write_results; exit 1; }
scrub_copies
line PASS a_vm_up_preload

"$here/vm-exec.sh" --workdir "$workdir" -- sudo cat /opt/burrow/tls/root.crt >"$workdir/root.crt"
pin=(--cacert "$workdir/root.crt" --connect-to "$host:443:127.0.0.1:$https_port")

# ── (b) /health meetings ─────────────────────────────────────────────────
health=""
for _ in $(seq 1 60); do
  health=$(curl -sS "${pin[@]}" "https://$host/health" 2>/dev/null || true)
  if jq -e '.meetings.status' >/dev/null 2>&1 <<<"$health"; then break; fi
  sleep 10
done
if ! jq -e '.meetings.status' >/dev/null 2>&1 <<<"$health"; then
  line FAIL b_health "no meetings object within 10 minutes"
  write_results
  exit 1
fi
line INFO b_health_status "$(jq -r '.meetings.status' <<<"$health")"
if jq -e '.meetings | tostring | test("_unset|_unreachable|_missing|stt_|livekit_keys")' >/dev/null <<<"$health"; then
  line FAIL b_public_body "carries a reason code"
else
  line PASS b_public_body "words only"
fi

# The deep check, run INSIDE the guest so the bearer never leaves it. The key
# is read with sed into a variable (never sourcing secrets.env, never echoed).
# shellcheck disable=SC2016
guest_deep='key=$(sudo sed -n "s/^STATIC_API_KEY=//p" /opt/burrow/secrets.env); curl -sk -H "Authorization: Bearer $key" --resolve HOST:443:127.0.0.1 "https://HOST/health?deep=meetings"'
deep=$("$here/vm-exec.sh" --workdir "$workdir" -- "${guest_deep//HOST/$host}" 2>/dev/null || true)
state() { jq -r ".meetings.pieces.$1 | if type == \"object\" then .state else . end" <<<"$deep" 2>/dev/null; }
reason() { jq -r ".meetings.pieces.$1.reason // empty" <<<"$deep" 2>/dev/null; }
[[ -n "$deep" ]] || line FAIL b_deep "no deep body"

# A piece whose fix is its own task is WAITING_ON that task's id, never a
# pass. Ids are core tasks filed from task 01a223a2 (plan v3 stage 1); the
# intent model is 01a1e65e. assistant_backup waits on the install's owner.
waiting_for() {
  case "$1" in
  transcription_backup) echo "01a2257c-9b21-7000-b39c-a8b12577b9d2" ;;
  assistant_runtime | spoken_replies) echo "01a2257c-94bc-7000-a1af-d9b71936d973" ;;
  media_reach) echo "01a2257c-9ce4-7000-b6e1-f54387e6f4b6" ;;
  intent_model) echo "01a1e65e-58a1-7000-9e68-5927f5ff6822" ;;
  *) echo "" ;;
  esac
}
for piece in livekit media_reach transcription_primary transcription_backup transcription_device \
  spoken_replies assistant_runtime assistant_backup intent_model; do
  s=$(state "$piece") r=$(reason "$piece")
  if [[ "$piece" == transcription_primary ]]; then
    if [[ "$s" == reduced && "$r" == local_speech_tier_too_small ]]; then
      line PASS b_transcription_primary "reduced $r (device tier, the normal path here)"
      line DECISION_PENDING transcription_primary "$s $r (server transcription tier awaits a product decision)"
    else
      line FAIL b_transcription_primary "$s $r"
    fi
  elif [[ "$s" == ok ]]; then
    line PASS "b_$piece" ok
  elif [[ "$piece" == assistant_backup && "$s" == missing ]]; then
    line OWNER_ACTION assistant_backup "$s $r (connect an AI model)"
  elif [[ -n "$(waiting_for "$piece")" ]]; then
    line WAITING_ON "$(waiting_for "$piece")" "$piece $s $r"
  else
    line FAIL "b_$piece" "$s $r"
  fi
done

# ── (c) participants ─────────────────────────────────────────────────────
line NOT_RUN c_two_participants "needs a scripted sign-in on the fresh install's own identity provider (task 01a224e4-c99f-7000-9aff-b42050870014)"

# ── (d) kill matrix, server side ─────────────────────────────────────────
line WAITING_ON 01a2257c-9b21-7000-b39c-a8b12577b9d2 "d1 stop primary STT: no server STT on this tier; the device tier is asserted from the start (b)"
line WAITING_ON 01a2257c-9b21-7000-b39c-a8b12577b9d2 "d2 stop the backup"
line NOT_RUN d3_deny_recognizer "browser step, needs the scripted sign-in (task 01a224e4-c99f-7000-9aff-b42050870014)"
s=$(state assistant_runtime)
if [[ "$s" != ok && -n "$s" ]]; then
  line PASS d4_voice_runtime_absent "assistant_runtime reported $s $(reason assistant_runtime), never ok"
else
  line FAIL d4_voice_runtime_absent "assistant_runtime $s"
fi
line NOT_RUN d5_deny_speech_synthesis "browser step, needs the scripted sign-in (task 01a224e4-c99f-7000-9aff-b42050870014)"

# ── (e) key-ref removal ──────────────────────────────────────────────────
for case_ in livekit stt; do
  copy=$workdir/render-$case_
  rm -rf "$copy"
  copies+=("$copy")
  cp -R "$workdir/render" "$copy"
  if [[ $case_ == livekit ]]; then
    sed -i '/^LIVEKIT_API_SECRET=/d' "$copy/secrets.env"
    want="livekit missing_secret LIVEKIT_API_SECRET"
  else
    sed -i 's/^\( *MEETINGS_STT_PRIMARY: \)"none"$/\1"hosted"/' "$copy/compose.yaml"
    sed -i '/^STT_API_KEY=/d' "$copy/secrets.env"
    want="transcription_primary missing_secret STT_API_KEY"
  fi
  if out=$("$0" --check-render "$copy" 2>&1); then
    line FAIL "e_$case_" "check passed without the key"
  elif grep -q "$want" <<<"$out"; then
    line PASS "e_$case_" "exits non-zero naming $want"
  else
    line FAIL "e_$case_" "exit non-zero without naming the key"
  fi
  rm -rf "$copy"
done

write_results
echo "misses=$misses"
[[ $misses -eq 0 ]]
