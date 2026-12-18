#!/usr/bin/env bash
# Burrow Android release: build the AAB on the rig host, sign it with the UPLOAD key,
# check the signature, and upload it to a Play testing track (task 01a10d8e
# stage 5; README "Release" and "Human inputs").
#
#   release.sh --local    a debug-signed release AAB. No secrets, no Firebase.
#                         Asserts the applicationId, versionName, SDK floors and
#                         that the release manifest has no debug receiver and no
#                         cleartext.
#   release.sh --signed   the upload-key-signed AAB (with google-services.json),
#                         its certificate checked against upload.crt. No upload.
#   release.sh --upload   --signed, then Play: play_upload.py to the
#                         BURROW_PLAY_TRACK track. Exits 3 naming every
#                         MISSING INPUT by path.
#
# BURROW_PLAY_TRACK: internal (default) or alpha (Play's closed testing).
# Anything else, production included, exits 2: production is reached only by
# promoting a tested versionCode (play_upload.py --promote), never from here.
#
# Runs from a dev box (it ssh-es to RIG_HOST) or on the rig host itself (then
# it runs locally). REQUIRED, with no default: RIG_HOST (ssh target of the
# rig, user@host), RIG_ROOT (the rig's work root on that host) and
# BURROW_VERSIONCODE_FILE (the versionCode counter on that host).
# Inputs are read from BURROW_KEYS_DIR (default ~/private_keys/burrow-android):
#   upload-keystore.p12  keystore-password.txt  upload.crt
#   google-services.json (--signed/--upload)
#   BURROW_PLAY_KEY, default <keys>/burrow-e7850-6e4ab44521d9.json (--upload)
#
# Secrets: copied into a per-run `mktemp -d` dir on the rig (mode 700); the build
# reads them by PATH (rig.sh RIG_SECRETS). The LAST rig command that uses them
# (the upload, or the --signed build) runs under its own rig-side `bash -c`
# whose EXIT/INT/TERM/HUP trap removes them when that process ends, whatever
# the connection does; this script's own EXIT trap removes them again over a
# fresh connection. Nothing here prints a secret: no cat, no echo of a value,
# no secret in argv. This script never creates a key.
#
# Every ssh/scp opens its OWN connection (SSH_OPTS: no ControlMaster, plus
# ServerAlive*). The upload runs in the background under a watchdog,
# BURROW_UPLOAD_DEADLINE seconds (default 1800); on the deadline its ssh is
# killed by exact pid. The upload is never re-run. Then a Play read-back
# (play_upload.py --read-track, over a new connection, with its own key dir and
# rig-side trap) decides the outcome; the ssh exit status never does.
#
# Exit codes: 0 ok (for --upload: uploaded AND confirmed by the read-back; the
# versionCode counter advances only here); 2 usage; 3 missing inputs;
# 4 signature mismatch; 5 a manifest/AAB assertion failed; 6 not uploaded,
# confirmed by the read-back (counter unchanged; retry after fixing the cause);
# 7 upload result unknown (counter unchanged; do NOT retry; read the track in
# the Play Console); other: the failing step's.
# The commands sent to the rig are built here on purpose (SC2029).
# shellcheck disable=SC2029
set -euo pipefail

MODE="${1:-}"
usage() { sed -n '2,50p' "$0" | sed 's/^# \{0,1\}//'; }
case "${MODE}" in --local|--signed|--upload) ;; *) usage; exit 2 ;; esac
TRACK="${BURROW_PLAY_TRACK:-internal}"
case "${TRACK}" in
  internal|alpha) ;;
  *) echo "release: BURROW_PLAY_TRACK must be internal or alpha, not '${TRACK}' (production only through play_upload.py --promote)" >&2; exit 2 ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFIX="${RIG_PREFIX:-01a10d8e}"
for v in RIG_HOST RIG_ROOT BURROW_VERSIONCODE_FILE; do
  [ -n "${!v:-}" ] || { echo "release: ${v} is required (no default); see the header" >&2; exit 2; }
done
RIG_SSH="${RIG_HOST}"
WORK="${RIG_ROOT}/${PREFIX}"
COUNTER="${BURROW_VERSIONCODE_FILE}"
KEYS="${BURROW_KEYS_DIR:-${HOME}/private_keys/burrow-android}"
PLAY_KEY="${BURROW_PLAY_KEY:-${KEYS}/burrow-e7850-6e4ab44521d9.json}"
PACKAGE="com.koboai.burrow"
VERSION_NAME="1.0"
# Play's floor for new apps and updates (Aug 2025: target API 35).
PLAY_MIN_TARGET_SDK=35
OUT_DIR="${BURROW_OUT_DIR:-${HOME}/Dev/build/burrow-android}"
UPLOAD_DEADLINE="${BURROW_UPLOAD_DEADLINE:-1800}"
READBACK_DEADLINE="${BURROW_READBACK_DEADLINE:-300}"
case "${UPLOAD_DEADLINE}${READBACK_DEADLINE}" in ''|*[!0-9]*) echo "release: deadlines must be whole seconds" >&2; exit 2 ;; esac
# Every ssh/scp to the rig opens its own connection: never a shared master.
SSH_OPTS=(-o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

log() { echo "release: $*" >&2; }
die() { local code="$1"; shift; log "$*"; exit "${code}"; }

# The short host name of RIG_HOST: running there means running locally.
rig_name="${RIG_HOST#*@}"
rig_name="${rig_name%%.*}"
if [ "$(hostname -s)" = "${rig_name}" ]; then
  ON_RIG=1
  on_rig() { bash -c "$1"; }
  to_rig() { cp -p "$1" "$2"; }
  from_rig() { cp -p "$1" "$2"; }
  RIG="${WORK}/clients/android/scripts/rig/rig.sh"
  # On the rig host the script runs from the rig's own copy; run it there.
  [ "$(cd "${here}/.." && pwd)" = "${WORK}/clients/android" ] || die 2 "on the rig host, run ${RIG%/rig/rig.sh}/release.sh"
else
  ON_RIG=0
  on_rig() { ssh "${SSH_OPTS[@]}" "${RIG_SSH}" "$1"; }
  to_rig() { scp -q -p "${SSH_OPTS[@]}" "$1" "${RIG_SSH}:$2"; }
  from_rig() { scp -q -p "${SSH_OPTS[@]}" "${RIG_SSH}:$1" "$2"; }
  RIG="${WORK}/clients/android/scripts/rig/rig.sh"
fi

# ── Inputs ───────────────────────────────────────────────────────────────
need=()
if [ "${MODE}" != "--local" ]; then
  need+=("${KEYS}/upload-keystore.p12" "${KEYS}/keystore-password.txt" "${KEYS}/upload.crt" "${KEYS}/google-services.json")
fi
if [ "${MODE}" = "--upload" ]; then
  need+=("${PLAY_KEY}")
fi
missing=()
for f in "${need[@]}"; do [ -s "${f}" ] || missing+=("${f}"); done
if [ "${#missing[@]}" -gt 0 ]; then
  log "MISSING INPUT(S); nothing was built:"
  for f in "${missing[@]}"; do echo "  missing: ${f}" >&2; done
  exit 3
fi

# The expected signing certificate (public; printable).
EXPECTED=""
if [ "${MODE}" != "--local" ]; then
  EXPECTED="$(openssl x509 -in "${KEYS}/upload.crt" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':' | tr 'a-f' 'A-F')"
  [ -n "${EXPECTED}" ] || die 3 "could not read the fingerprint of ${KEYS}/upload.crt"
fi

# Shell-quote one word for a command line the rig's shell parses. Each ' in
# the word becomes '\''. Written with case/%%/# rather than ${1//\'/...}:
# macOS /bin/bash 3.2 expands quotes in that replacement differently and
# emitted a command the rig could not parse (the upload never ran).
q() {
  local s="$1" out="" sq="'"
  while :; do
    case "${s}" in
      *"${sq}"*) out="${out}${s%%"${sq}"*}${sq}\\${sq}${sq}"; s="${s#*"${sq}"}" ;;
      *) break ;;
    esac
  done
  printf "'%s'" "${out}${s}"
}

# rig_trapped <command> <path...>: the rig-side form of <command>, run under its
# own `bash -c` whose EXIT/INT/TERM/HUP trap removes <path...>, so the rig
# deletes them when that process ends whatever happens to this client's
# connection. The trailing `exit` keeps bash from exec-ing the last command.
rig_trapped() {
  local cmd="$1" paths="" p
  shift
  for p in "$@"; do paths="${paths} $(q "${p}")"; done
  printf 'bash -c %s' "$(q "trap $(q "rm -rf${paths}") EXIT INT TERM HUP; ${cmd}; exit \$?")"
}

# run_bounded <deadline-s> <out-file|-> <rig command>: run the command over a
# fresh connection in the background and wait at most <deadline-s>. On the
# deadline the client is killed by its exact pid ($!), never by a pattern.
# Sets BOUNDED_OUTCOME (RETURNED|KILLED) and BOUNDED_RC.
run_bounded() {
  local deadline="$1" out="$2" cmd="$3" pid start grace
  if [ "${out}" = "-" ]; then
    if [ "${ON_RIG}" = 1 ]; then bash -c "${cmd}" & else ssh "${SSH_OPTS[@]}" "${RIG_SSH}" "${cmd}" & fi
  else
    if [ "${ON_RIG}" = 1 ]; then bash -c "${cmd}" > "${out}" & else ssh "${SSH_OPTS[@]}" "${RIG_SSH}" "${cmd}" > "${out}" & fi
  fi
  pid=$!
  start=${SECONDS}
  BOUNDED_OUTCOME=RETURNED
  while kill -0 "${pid}" 2>/dev/null; do
    if [ $((SECONDS - start)) -ge "${deadline}" ]; then
      BOUNDED_OUTCOME=KILLED
      kill "${pid}" 2>/dev/null || true
      grace=0
      while kill -0 "${pid}" 2>/dev/null && [ "${grace}" -lt 10 ]; do sleep 1; grace=$((grace + 1)); done
      kill -0 "${pid}" 2>/dev/null && kill -KILL "${pid}" 2>/dev/null
      break
    fi
    sleep 1
  done
  BOUNDED_RC=0
  wait "${pid}" || BOUNDED_RC=$?
}

# ── Secrets dir on the rig, removed whatever happens ────────────────────
SECRETS=""
READBACK_DIR=""
READBACK_OUT=""
GS_RIG="${WORK}/clients/android/android/app/google-services.json"
cleanup() {
  local rc=$?
  [ -z "${READBACK_OUT}" ] || rm -f "${READBACK_OUT}"
  # Second line behind the rig-side traps: idempotent, over a fresh connection.
  # BURROW_RELEASE_SKIP_CLIENT_CLEANUP=1 is a test hook that proves the rig-side trap alone.
  if [ -n "${SECRETS}${READBACK_DIR}" ] && [ "${BURROW_RELEASE_SKIP_CLIENT_CLEANUP:-}" != 1 ]; then
    local paths="'${GS_RIG}'"
    [ -z "${SECRETS}" ] || paths="${paths} '${SECRETS}'"
    [ -z "${READBACK_DIR}" ] || paths="${paths} '${READBACK_DIR}'"
    on_rig "rm -rf ${paths}" || true
  fi
  exit "${rc}"
}
trap cleanup EXIT INT TERM HUP

# ── Source on the rig ────────────────────────────────────────────────────
if [ "${ON_RIG}" = 0 ]; then
  "${here}/rig/rig.sh" push >/dev/null
fi

if [ "${MODE}" != "--local" ]; then
  SECRETS="$(on_rig "umask 077; mkdir -p '${RIG_ROOT}' && mktemp -d -p '${RIG_ROOT}' release-secrets.XXXXXXXX")"
  on_rig "chmod 700 '${SECRETS}'"
  to_rig "${KEYS}/upload-keystore.p12" "${SECRETS}/upload-keystore.p12"
  to_rig "${KEYS}/keystore-password.txt" "${SECRETS}/keystore-password.txt"
  to_rig "${KEYS}/google-services.json" "${SECRETS}/google-services.json"
  if [ "${MODE}" = "--upload" ]; then to_rig "${PLAY_KEY}" "${SECRETS}/play-service-account.json"; fi
  on_rig "chmod 600 '${SECRETS}'/*"
  # Firebase config for the shipped build; removed by the trap.
  on_rig "install -m 600 '${SECRETS}/google-services.json' '${GS_RIG}'"
fi
[ "${BURROW_RELEASE_FORCE_FAIL:-}" = "after-secrets" ] && die 1 "forced failure after the secrets were copied (test hook)"

# ── versionCode ──────────────────────────────────────────────────────────
current="$(on_rig "cat '${COUNTER}' 2>/dev/null || echo 0")"
case "${current}" in ''|*[!0-9]*) die 5 "versionCode counter ${COUNTER} is not a number" ;; esac
VERSION_CODE=$((current + 1))
log "mode ${MODE}, versionCode ${VERSION_CODE}, track ${TRACK}"

# ── Build ────────────────────────────────────────────────────────────────
props="-PburrowVersionCode=${VERSION_CODE}"
[ "${MODE}" = "--local" ] && props="${props} -PburrowLocalDebugSigned=true"
build_log="$(on_rig "mktemp -p '${WORK}' release-build.XXXXXX.log")"
secrets_env=""
# rig.sh on the rig needs RIG_ROOT (required since #1271) and this run's
# prefix; ssh does not carry our environment, so pass both explicitly.
rig_env="RIG_ROOT='${RIG_ROOT}' RIG_PREFIX='${PREFIX}'"
[ -n "${SECRETS}" ] && secrets_env="RIG_SECRETS='${SECRETS}'"
build_cmd="cd '${WORK}/clients/android' && ${rig_env} ${secrets_env} RIG_GRADLE_PROPS='${props}' '${RIG}' gradle bundleRelease > '${build_log}' 2>&1"
# --signed: the build is the last use of the secrets, so it carries the rig-side
# trap. --upload must NOT: the upload still needs them.
if [ "${MODE}" = "--signed" ]; then build_cmd="$(rig_trapped "${build_cmd}" "${SECRETS}" "${GS_RIG}")"; fi
if ! on_rig "${build_cmd}"; then
  on_rig "grep -E 'FAILURE|What went wrong|error:' '${build_log}' | head -20" >&2 || true
  die 1 "bundleRelease failed (log on the rig: ${build_log})"
fi
on_rig "rm -f '${build_log}'"

AAB_REL="clients/android/android/app/build/outputs/bundle/release/app-release.aab"
on_rig "test -s '${WORK}/${AAB_REL}'" || die 5 "no AAB at ${AAB_REL}"

# ── Assertions on the AAB ────────────────────────────────────────────────
manifest="$(on_rig "${rig_env} '${RIG}' bundletool dump manifest --bundle '/work/${AAB_REL}'")"
attr() { awk -v k="$1" 'match($0, k "=\"[^\"]*\"") { v = substr($0, RSTART + length(k) + 2, RLENGTH - length(k) - 3); print v; exit }' <<<"${manifest}"; }
pkg="$(attr 'package')"
[ "${pkg}" = "${PACKAGE}" ] || die 5 "applicationId is '${pkg}', expected ${PACKAGE}"
vn="$(attr 'android:versionName')"
[ "${vn}" = "${VERSION_NAME}" ] || die 5 "versionName is '${vn}', expected ${VERSION_NAME}"
vc="$(attr 'android:versionCode')"
[ "${vc}" = "${VERSION_CODE}" ] || die 5 "versionCode is '${vc}', expected ${VERSION_CODE}"
target="$(attr 'android:targetSdkVersion')"
min="$(attr 'android:minSdkVersion')"
[ "${target:-0}" -ge "${PLAY_MIN_TARGET_SDK}" ] || die 5 "targetSdk ${target} is below Play's floor ${PLAY_MIN_TARGET_SDK}"
[ "${min:-0}" -ge 26 ] || die 5 "minSdk ${min} is below 26"
if printf '%s' "${manifest}" | grep -q 'DebugPushReceiver\|DebugWidgetReceiver\|DebugExplainer\|com.koboai.burrow.debug'; then
  die 5 "the release manifest contains a debug-only component"
fi
if printf '%s' "${manifest}" | grep -q 'usesCleartextTraffic="true"'; then
  die 5 "the release manifest allows cleartext traffic"
fi
log "manifest ok: ${pkg} ${vn} (${vc}), minSdk ${min}, targetSdk ${target}"

# ── Signature (the UPLOAD key, never another) ────────────────────────────
if [ "${MODE}" != "--local" ]; then
  # Captured whole, then parsed: a pipe into `grep -m1` would SIGPIPE keytool under pipefail.
  certs="$(on_rig "podman run --rm -v '${WORK}:/work:z' localhost/burrow-android-rig:latest keytool -printcert -jarfile '/work/${AAB_REL}'" || true)"
  actual="$(awk '/SHA256:/ { sub(/^.*SHA256: */, ""); gsub(/[: ]/, ""); print toupper($0); exit }' <<<"${certs}")"
  [ -n "${actual}" ] || die 4 "the AAB carries no signature"
  if [ "${actual}" != "${EXPECTED}" ]; then
    die 4 "SIGNATURE MISMATCH: the AAB is signed by ${actual:0:8}...${actual: -4}, upload.crt is ${EXPECTED:0:8}...${EXPECTED: -4}. Refusing."
  fi
  log "signed with the upload key (SHA-256 ${EXPECTED:0:8}...${EXPECTED: -4})"
fi

# ── Copy out ─────────────────────────────────────────────────────────────
name="burrow-${VERSION_NAME}-${VERSION_CODE}-${MODE#--}.aab"
on_rig "mkdir -p '${WORK}/out' && cp '${WORK}/${AAB_REL}' '${WORK}/out/${name}'"
if [ "${ON_RIG}" = 0 ]; then
  mkdir -p "${OUT_DIR}"
  from_rig "${WORK}/out/${name}" "${OUT_DIR}/${name}"
  log "AAB: ${OUT_DIR}/${name} (and ${WORK}/out/${name} on the rig)"
else
  log "AAB: ${WORK}/out/${name}"
fi

# ── Upload ───────────────────────────────────────────────────────────────
# readback: read the TRACK over a NEW connection, with the Play key in
# its own mode-700 dir that a rig-side trap removes. 0 when the read succeeded
# (the JSON is in READBACK_OUT), 1 otherwise.
readback() {
  READBACK_OUT="$(mktemp "${TMPDIR:-/tmp}/release-readback.XXXXXXXX")" || return 1
  READBACK_DIR="$(on_rig "umask 077; mktemp -d -p '${RIG_ROOT}' release-secrets.readback.XXXXXXXX")" || return 1
  on_rig "chmod 700 '${READBACK_DIR}'" || return 1
  to_rig "${PLAY_KEY}" "${READBACK_DIR}/play-service-account.json" || return 1
  on_rig "chmod 600 '${READBACK_DIR}/play-service-account.json'" || return 1
  run_bounded "${READBACK_DEADLINE}" "${READBACK_OUT}" "$(rig_trapped "cd '${WORK}/clients/android' && python3 scripts/play_upload.py \
    --key '${READBACK_DIR}/play-service-account.json' --package '${PACKAGE}' --read-track --track '${TRACK}'" "${READBACK_DIR}")"
  [ "${BOUNDED_OUTCOME}" = RETURNED ] && [ "${BOUNDED_RC}" = 0 ] && grep -q '"releases"' "${READBACK_OUT}"
}

if [ "${MODE}" = "--upload" ]; then
  # The upload is the last use of SECRETS: its rig-side trap removes them.
  run_bounded "${UPLOAD_DEADLINE}" - "$(rig_trapped "cd '${WORK}/clients/android' && python3 scripts/play_upload.py \
    --key '${SECRETS}/play-service-account.json' --package '${PACKAGE}' \
    --aab '${WORK}/out/${name}' --track '${TRACK}' --notes WHATSNEW.md ${BURROW_PLAY_ARGS:-}" "${SECRETS}" "${GS_RIG}")"
  upload_outcome="${BOUNDED_OUTCOME}"
  upload_rc="${BOUNDED_RC}"
  if [ "${upload_outcome}" = KILLED ]; then
    log "the upload did not return within ${UPLOAD_DEADLINE}s; its ssh client was stopped (the upload is NOT re-run)"
  else
    log "the upload returned (exit ${upload_rc})"
  fi
  if [ "${BURROW_PLAY_ARGS:-}" = "--dry-run" ]; then
    [ "${upload_outcome}" = RETURNED ] && [ "${upload_rc}" = 0 ] || die 1 "play dry run failed; versionCode counter NOT advanced"
  else
    read_ok=0
    present=0
    if readback; then
      read_ok=1
      if grep -o '"versionCodes": *\[[^]]*\]' "${READBACK_OUT}" | grep -q "\"${VERSION_CODE}\""; then present=1; fi
    fi
    if [ "${present}" = 1 ]; then
      on_rig "mkdir -p '$(dirname "${COUNTER}")' && echo ${VERSION_CODE} > '${COUNTER}.tmp' && mv '${COUNTER}.tmp' '${COUNTER}'"
      log "uploaded and confirmed: versionCode ${VERSION_CODE} is on the ${TRACK} track; counter advanced"
    elif [ "${read_ok}" = 1 ] && [ "${upload_outcome}" = RETURNED ]; then
      die 6 "not uploaded and confirmed: versionCode ${VERSION_CODE} is not on the ${TRACK} track; counter NOT advanced (retry after fixing the cause)"
    else
      die 7 "upload result unknown: do NOT retry; read the ${TRACK} track in the Play Console for versionCode ${VERSION_CODE}; counter NOT advanced"
    fi
  fi
fi
log "done"
