#!/usr/bin/env bash
# Tests for the --upload path of scripts/release.sh WITHOUT a rig, podman,
# network or Play (task 01a23134). Runs on the dev box (bash from PATH, BSD
# or GNU userland) or on the rig host:
#
#   clients/android/scripts/test_release_upload.sh
#   RELEASE_SH=<copy of release.sh> clients/android/scripts/test_release_upload.sh   (mutants)
#
# Stubs `ssh`, `scp`, `rsync`, `podman` and `hostname` first on PATH. ssh runs
# the remote command locally; scp and rsync copy locally; every call's argv is
# appended to $T/calls.log. The "rig" is a tree under $T/rig whose rig.sh and
# play_upload.py are fakes (laid over the pushed tree by the rsync stub). The
# fake play_upload.py acts per $T/scenario, counts uploads in $T/uploads.count
# and answers --read-track from $T/play_state.
#
# Keys are THROWAWAY, made here with openssl; the Play key JSON holds no key.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_SH="${RELEASE_SH:-${here}/release.sh}"
RIG_SH="${RIG_SH:-${here}/rig/rig.sh}"
# How long one release.sh run may take before the harness gives up on it.
RUN_LIMIT="${RUN_LIMIT:-40}"

T="$(mktemp -d)"
T="$(cd "${T}" && pwd -P)"
hung_pid_file="${T}/hung.pid"
kill_hung() {
  # The stub ssh that models a channel that never returns writes its own pid.
  if [ -s "${hung_pid_file}" ]; then kill "$(cat "${hung_pid_file}")" 2>/dev/null || true; rm -f "${hung_pid_file}"; fi
}
trap 'kill_hung; rm -rf "${T}"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   - $*"; }
bad() { fail=$((fail + 1)); echo "FAIL - $*"; }

PREFIX="01a10d8e"
export RIG_HOST="user@stubrig"
export RIG_ROOT="${T}/rig"
export RIG_PREFIX="${PREFIX}"
export BURROW_VERSIONCODE_FILE="${T}/rig/versioncode"
export BURROW_KEYS_DIR="${T}/keys"
export BURROW_PLAY_KEY="${T}/keys/play.json"
export BURROW_OUT_DIR="${T}/out"
export BURROW_UPLOAD_DEADLINE=3
WORK="${RIG_ROOT}/${PREFIX}"
mkdir -p "${RIG_ROOT}" "${T}/bin" "${T}/fakes"

# ── Throwaway keys (as test_release.sh make_keys) ────────────────────────
make_keys() {
  local dir="$1" pw="$2"
  mkdir -p "${dir}"
  printf '%s\n' "${pw}" > "${dir}/keystore-password.txt"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=throwaway-upload" \
    -keyout "${dir}/key.pem" -out "${dir}/upload.crt" 2>/dev/null
  openssl pkcs12 -export -name upload -inkey "${dir}/key.pem" -in "${dir}/upload.crt" \
    -passout "file:${dir}/keystore-password.txt" -out "${dir}/upload-keystore.p12"
  rm -f "${dir}/key.pem"
  cat > "${dir}/google-services.json" <<'JSON'
{"project_info":{"project_number":"1","project_id":"throwaway-test","storage_bucket":"throwaway-test.appspot.com"},
 "client":[{"client_info":{"mobilesdk_app_id":"1:1:android:0000000000000000","android_client_info":{"package_name":"com.koboai.burrow"}},
  "oauth_client":[],"api_key":[{"current_key":"not-a-real-key"}],
  "services":{"appinvite_service":{"other_platform_oauth_client":[]}}}],
 "configuration_version":"1"}
JSON
}
PW="throwaway-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
make_keys "${T}/keys" "${PW}"
printf '{"client_email":"throwaway@example.invalid","private_key":"not-a-key","token_uri":"https://oauth2.example/token"}\n' > "${T}/keys/play.json"
openssl x509 -in "${T}/keys/upload.crt" -noout -fingerprint -sha256 | sed 's/^.*=//' > "${T}/fingerprint"

# ── Stubs on PATH ────────────────────────────────────────────────────────
cat > "${T}/bin/hostname" <<'EOF'
#!/usr/bin/env bash
echo devbox
EOF

cat > "${T}/bin/podman" <<EOF
#!/usr/bin/env bash
echo "Signer #1:"
echo "SHA256: \$(cat '${T}/fingerprint')"
EOF

# log_call <name> <argv...>: one line per call, newlines folded.
cat > "${T}/bin/log_call" <<EOF
#!/usr/bin/env bash
line="\$*"
printf '%s\n' "\${line//\$'\n'/ }" >> '${T}/calls.log'
EOF

cat > "${T}/bin/ssh" <<EOF
#!/usr/bin/env bash
log_call ssh "\$@"
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o|-p|-i|-l|-F|-J) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
shift # the host
cmd="\$*"
scenario="\$(cat '${T}/scenario' 2>/dev/null || true)"
case "\${cmd}" in
  *play_upload.py*--aab*)
    rc=0
    bash -c "\${cmd}" || rc=\$?
    case "\${scenario}" in
      hang-after-upload) echo \$\$ > '${hung_pid_file}'; exec sleep 100000 ;;
      nonzero-committed) exit 255 ;;
    esac
    exit "\${rc}" ;;
esac
exec bash -c "\${cmd}"
EOF

cat > "${T}/bin/scp" <<'EOF'
#!/usr/bin/env bash
log_call scp "$@"
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -o|-P|-i|-F|-J) shift 2 ;;
    -*) shift ;;
    *) args+=("${1#*@stubrig:}"); shift ;;
  esac
done
cp -p "${args[0]}" "${args[1]}"
EOF

# rsync: copy src/ into dest/, then lay the fake rig.sh and play_upload.py
# over the pushed tree (the "rig" runs fakes, never the real build).
cat > "${T}/bin/rsync" <<EOF
#!/usr/bin/env bash
log_call rsync "\$@"
src="\${@: -2:1}"
dest="\${@: -1}"
dest="\${dest#*@stubrig:}"
mkdir -p "\${dest}"
cp -R "\${src%/}/." "\${dest%/}/"
install -m 755 '${T}/fakes/rig.sh' "\${dest%/}/scripts/rig/rig.sh"
install -m 755 '${T}/fakes/play_upload.py' "\${dest%/}/scripts/play_upload.py"
EOF

# ── Fakes for the rig side ───────────────────────────────────────────────
cat > "${T}/fakes/rig.sh" <<'EOF'
#!/usr/bin/env bash
# Fake rig.sh: `gradle` writes an AAB carrying the versionCode, `bundletool
# dump manifest` answers a manifest that passes release.sh's assertions.
set -euo pipefail
work="${RIG_ROOT}/${RIG_PREFIX}"
aab="${work}/clients/android/android/app/build/outputs/bundle/release/app-release.aab"
case "$1" in
  gradle)
    vc="$(printf '%s' "${RIG_GRADLE_PROPS:-}" | sed -n 's/.*-PburrowVersionCode=\([0-9]*\).*/\1/p')"
    mkdir -p "$(dirname "${aab}")"
    printf 'fake-aab versionCode=%s\n' "${vc}" > "${aab}" ;;
  bundletool)
    vc="$(sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' "${aab}")"
    echo "<manifest package=\"com.koboai.burrow\""
    echo "  android:versionCode=\"${vc}\""
    echo "  android:versionName=\"1.0\">"
    echo "  <uses-sdk android:minSdkVersion=\"26\""
    echo "    android:targetSdkVersion=\"35\"/>"
    echo "</manifest>" ;;
  *) echo "fake rig: $1" >&2; exit 1 ;;
esac
EOF

cat > "${T}/fakes/play_upload.py" <<EOF
#!/usr/bin/env python3
"""Fake play_upload.py: acts per the scenario file. No network."""
import json, os, re, sys

T = "${T}"
argv = sys.argv[1:]
scenario = open(os.path.join(T, "scenario")).read().strip()
key = argv[argv.index("--key") + 1]
if not os.path.isfile(key):
    print("play_upload: no key file", file=sys.stderr)
    sys.exit(1)
state_path = os.path.join(T, "play_state")
track = argv[argv.index("--track") + 1] if "--track" in argv else "(none)"
with open(os.path.join(T, "tracks.log"), "a") as f:
    f.write(("read-track " if "--read-track" in argv else "upload ") + track + "\n")
if "--read-track" in argv:
    if scenario == "hang-after-upload":
        print("play_upload: edits.tracks.get: HTTP 503: unavailable", file=sys.stderr)
        sys.exit(1)
    print(open(state_path).read().strip())
    sys.exit(0)
with open(os.path.join(T, "uploads.count"), "a") as f:
    f.write("upload\n")
vc = re.search(r"-(\d+)-upload\.aab$", argv[argv.index("--aab") + 1]).group(1)
if scenario in ("nonzero-committed", "committed"):
    with open(state_path, "w") as f:
        json.dump({"track": "internal", "releases": [{"status": "completed", "versionCodes": [vc]}]}, f)
if scenario == "true-failure":
    print("play_upload: edits.commit: HTTP 403: denied", file=sys.stderr)
    sys.exit(1)
print(json.dumps({"versionCode": int(vc), "track": "internal", "committed": scenario != "dry-run"}))
EOF
chmod 755 "${T}/bin/"* "${T}/fakes/"*
export PATH="${T}/bin:${PATH}"

# The "dev box" checkout release.sh runs from: rig.sh push copies it to the rig.
DEV="${T}/dev/clients/android"
mkdir -p "${DEV}/scripts/rig" "${DEV}/android/app"
cp "${RELEASE_SH}" "${DEV}/scripts/release.sh"
cp "${RIG_SH}" "${DEV}/scripts/rig/rig.sh"
chmod 755 "${DEV}/scripts/release.sh" "${DEV}/scripts/rig/rig.sh"
echo "## 1.0" > "${DEV}/WHATSNEW.md"

all_output=""
# run_case <scenario> [VAR=value...]: one release.sh --upload with the counter
# at 41. Sets RC (124 when it did not finish within RUN_LIMIT) and OUT.
run_case() {
  local scenario="$1"; shift
  printf '%s\n' "${scenario}" > "${T}/scenario"
  printf '41\n' > "${BURROW_VERSIONCODE_FILE}"
  printf '{"track": "internal", "releases": [{"status": "completed", "versionCodes": ["41"]}]}\n' > "${T}/play_state"
  : > "${T}/uploads.count"
  : > "${T}/calls.log"
  : > "${T}/tracks.log"
  rm -rf "${WORK:?}/clients/android/android/app/build"
  local pid start
  env "$@" "${RELEASE_BASH:-bash}" "${DEV}/scripts/release.sh" --upload > "${T}/out.txt" 2>&1 &
  pid=$!
  start=${SECONDS}
  RC=""
  while kill -0 "${pid}" 2>/dev/null; do
    if [ $((SECONDS - start)) -ge "${RUN_LIMIT}" ]; then
      RC=124
      kill "${pid}" 2>/dev/null || true
      kill_hung
      break
    fi
    sleep 1
  done
  local rc=0
  wait "${pid}" || rc=$?
  [ -n "${RC}" ] || RC="${rc}"
  kill_hung
  OUT="$(cat "${T}/out.txt")"
  all_output="${all_output}${OUT}"
}
uploads() { grep -c . "${T}/uploads.count" || true; }
tracks() { tr '\n' ',' < "${T}/tracks.log"; }
counter() { tr -d ' \n' < "${BURROW_VERSIONCODE_FILE}"; }
secrets_dirs() { find "${RIG_ROOT}" -maxdepth 1 -name 'release-secrets.*' | sort; }
tail_out() { tail -4 <<<"${OUT}" | tr '\n' '|'; }

# check_calls <calls.log>: prints every ssh/scp/rsync line that lacks one of
# the four own-connection options (rsync: in its -e string); 1 if any.
OPTS=("ControlMaster=no" "ControlPath=none" "ServerAliveInterval=15" "ServerAliveCountMax=4")
check_calls() {
  local line o bad_lines=0
  while IFS= read -r line; do
    case "${line}" in
      "ssh "*|"scp "*) for o in "${OPTS[@]}"; do
          case "${line}" in *"-o ${o} "*) ;; *) echo "  no ${o}: ${line:0:100}"; bad_lines=1; break ;; esac
        done ;;
      "rsync "*) case "${line}" in *" -e ssh "*) ;; *) echo "  no -e ssh: ${line:0:100}"; bad_lines=1; continue ;; esac
        for o in "${OPTS[@]}"; do
          case "${line}" in *"-o ${o} "*) ;; *) echo "  no ${o}: ${line:0:100}"; bad_lines=1; break ;; esac
        done ;;
    esac
  done < "$1"
  return "${bad_lines}"
}

# (a) The upload's channel never returns and the read-back fails: unknown.
run_case hang-after-upload BURROW_RELEASE_SKIP_CLIENT_CLEANUP=1
left="$(secrets_dirs)"
if [ "${RC}" = 7 ] && [ "$(uploads)" = 1 ] && [ "$(counter)" = 41 ] && [ -z "${left}" ] \
  && [ ! -e "${WORK}/clients/android/android/app/google-services.json" ] \
  && grep -q "do NOT retry; read the internal track" <<<"${OUT}"; then
  ok "hang_after_upload_is_unknown: exit 7, one upload, counter unchanged, the rig removed its secrets"
else
  bad "hang_after_upload_is_unknown: rc=${RC} uploads=$(uploads) counter=$(counter) left='${left}' | $(tail_out)"
fi
rm -rf "${RIG_ROOT}"/release-secrets.* "${WORK}/clients/android/android/app/google-services.json"

# (b) The upload ssh exits 255 but Play has the version: uploaded.
run_case nonzero-committed
if [ "${RC}" = 0 ] && [ "$(uploads)" = 1 ] && [ "$(counter)" = 42 ] && grep -q "uploaded and confirmed" <<<"${OUT}"; then
  ok "nonzero_ssh_but_committed_is_uploaded: exit 0, counter 41 -> 42"
else
  bad "nonzero_ssh_but_committed_is_uploaded: rc=${RC} uploads=$(uploads) counter=$(counter) | $(tail_out)"
fi
# (b2) With no BURROW_PLAY_TRACK, the upload and the read-back both stay on internal.
if [ "$(tracks)" = "upload internal,read-track internal," ] && grep -q "on the internal track" <<<"${OUT}"; then
  ok "default_track_stays_internal: upload and read-back both --track internal"
else
  bad "default_track_stays_internal: tracks='$(tracks)' | $(tail_out)"
fi
cp "${T}/calls.log" "${T}/calls.full.log"

# (c) The upload fails and Play lacks the version: not uploaded.
run_case true-failure
if [ "${RC}" = 6 ] && [ "$(uploads)" = 1 ] && [ "$(counter)" = 41 ] && grep -q "not uploaded and confirmed" <<<"${OUT}"; then
  ok "true_failure_is_not_uploaded: exit 6, counter unchanged"
else
  bad "true_failure_is_not_uploaded: rc=${RC} uploads=$(uploads) counter=$(counter) | $(tail_out)"
fi

# (d) The upload ssh exits 0 but Play lacks the version: not uploaded.
run_case exit0-absent
if [ "${RC}" = 6 ] && [ "$(uploads)" = 1 ] && [ "$(counter)" = 41 ] && grep -q "not uploaded and confirmed" <<<"${OUT}"; then
  ok "ssh_exit0_but_absent_is_not_uploaded: exit 6, counter unchanged"
else
  bad "ssh_exit0_but_absent_is_not_uploaded: rc=${RC} uploads=$(uploads) counter=$(counter) | $(tail_out)"
fi

# (e) Every ssh, scp and rsync uses its own connection.
printf '%s\n' "ssh -o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=15 -o ServerAliveCountMax=4 user@stubrig true" \
  "ssh user@stubrig true" > "${T}/calls.control.log"
if check_calls "${T}/calls.control.log" >/dev/null; then
  bad "every_ssh_has_own_connection: POSITIVE CONTROL: the checker passed a bare 'ssh user@stubrig true'"
else
  n_ssh="$(grep -c '^ssh ' "${T}/calls.full.log" || true)"
  n_scp="$(grep -c '^scp ' "${T}/calls.full.log" || true)"
  n_rsync="$(grep -c '^rsync ' "${T}/calls.full.log" || true)"
  if found="$(check_calls "${T}/calls.full.log")" && [ "${n_ssh}" -ge 1 ] && [ "${n_scp}" -ge 1 ] && [ "${n_rsync}" -ge 1 ]; then
    ok "every_ssh_has_own_connection: ${n_ssh} ssh, ${n_scp} scp, ${n_rsync} rsync, all with the four options; the checker flags a bare ssh"
  else
    bad "every_ssh_has_own_connection: ssh=${n_ssh} scp=${n_scp} rsync=${n_rsync}"
    printf '%s\n' "${found}" | head -5
  fi
fi

# (g) --dry-run: no read-back, no counter.
run_case dry-run BURROW_PLAY_ARGS=--dry-run
if [ "${RC}" = 0 ] && [ "$(uploads)" = 1 ] && [ "$(counter)" = 41 ] && ! grep -q -- "--read-track" "${T}/calls.log"; then
  ok "dry_run_reads_nothing_back_and_keeps_the_counter: exit 0, counter unchanged"
else
  bad "dry_run_reads_nothing_back_and_keeps_the_counter: rc=${RC} counter=$(counter) | $(tail_out)"
fi

# (h) BURROW_PLAY_TRACK=alpha (closed testing) reaches the upload AND the read-back.
run_case committed BURROW_PLAY_TRACK=alpha
if [ "${RC}" = 0 ] && [ "$(uploads)" = 1 ] && [ "$(counter)" = 42 ] && [ "$(tracks)" = "upload alpha,read-track alpha," ] \
  && grep -q "on the alpha track" <<<"${OUT}" && grep -q "track alpha" <<<"${OUT}"; then
  ok "alpha_track_reaches_upload_and_readback: exit 0, both --track alpha, counter 41 -> 42"
else
  bad "alpha_track_reaches_upload_and_readback: rc=${RC} uploads=$(uploads) tracks='$(tracks)' counter=$(counter) | $(tail_out)"
fi

# (i) Production (or any other track) is refused before anything runs: exit 2.
for t in production beta; do
  run_case committed "BURROW_PLAY_TRACK=${t}"
  if [ "${RC}" = 2 ] && [ "$(uploads)" = 0 ] && [ ! -s "${T}/calls.log" ] && [ "$(counter)" = 41 ] \
    && grep -q "BURROW_PLAY_TRACK must be internal or alpha" <<<"${OUT}"; then
    ok "track_${t}_is_refused_with_exit_2: no ssh, no upload, counter unchanged"
  else
    bad "track_${t}_is_refused_with_exit_2: rc=${RC} uploads=$(uploads) calls=$(grep -c . "${T}/calls.log" || true) | $(tail_out)"
  fi
done

# (j) The rig commands release.sh quotes parse whichever bash runs it: macOS
# /bin/bash 3.2 expands quotes in ${var//pat/rep} differently from bash 5, and
# an upload once never ran because of it.
for b in $(printf '%s\n' /bin/bash "$(command -v bash)" | awk '!seen[$0]++'); do
  [ -x "${b}" ] || continue
  RELEASE_BASH="${b}" run_case committed BURROW_PLAY_TRACK=alpha
  if [ "${RC}" = 0 ] && [ "$(uploads)" = 1 ] && [ "$(counter)" = 42 ] && [ "$(tracks)" = "upload alpha,read-track alpha," ] \
    && ! grep -q "unexpected EOF" <<<"${OUT}"; then
    ok "rig_commands_parse_under_${b}: upload and read-back ran, counter 41 -> 42"
  else
    bad "rig_commands_parse_under_${b}: rc=${RC} uploads=$(uploads) tracks='$(tracks)' counter=$(counter) | $(tail_out)"
  fi
done

# (f) No secret-looking string in any output (the needles of test_release.sh).
leaks=0
for needle in "-----BEGIN" '"private_key"' "storePassword=" "${PW}"; do
  if grep -qF -- "${needle}" <<<"${all_output}"; then leaks=$((leaks + 1)); echo "  leaked: ${needle:0:12}..."; fi
done
if [ "${leaks}" = 0 ]; then ok "no secret-looking string in any output"; else bad "${leaks} secret(s) in output"; fi

echo "${pass} passed, ${fail} failed"
[ "${fail}" = 0 ]
