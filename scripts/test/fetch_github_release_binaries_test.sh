#!/bin/sh
# Self-test for scripts/fetch-github-release-binaries.sh.
#
# Runs the real script against a stub of the release host on 127.0.0.1
# (fetch_github_release_stub_server.py) that can answer 618, serve wrong
# bytes, and logs every request. Needs only sh, curl, sha256sum and python3.
#
# What it proves:
#   - a failed download is retried by the script itself, a bounded number of
#     times, and an exhausted retry says how often it tried and what the host
#     answered;
#   - a cached file is reused only after its sha256 was checked, and a warm
#     run sends no request (asserted from the stub's request log, not from
#     missing output);
#   - bytes that do not match the dep's checksum file never stay in the cache;
#   - `cache-key` follows the locked versions and nothing else;
#   - the test hook that points the script at the stub fails closed.
#
# No test here can reach the real release host: HTTPS is sent to a dead
# loopback proxy, so a request that escapes the stub fails instead of
# leaving the machine.
#
# FETCH_SCRIPT_SHELL picks the shell the script runs under (default `sh`),
# e.g. FETCH_SCRIPT_SHELL="busybox sh".

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
scripts_dir=$(dirname "$script_dir")
SCRIPT="$scripts_dir/fetch-github-release-binaries.sh"
STUB="$script_dir/fetch_github_release_stub_server.py"
SCRIPT_SHELL=${FETCH_SCRIPT_SHELL:-sh}

unset RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH ELIXIR_MAKE_CACHE_DIR
unset FETCH_GITHUB_RELEASE_TEST_MODE FETCH_GITHUB_RELEASE_TEST_BASE_URL
unset FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fetch-github-release-test.XXXXXX")
ctl="$tmp/stub"
mkdir -p "$ctl/root"
stub_pid=

cleanup() {
  if [ -n "$stub_pid" ]; then
    kill "$stub_pid" 2>/dev/null || true
    wait "$stub_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

python3 "$STUB" "$ctl" &
stub_pid=$!
tries=0
while [ ! -s "$ctl/port" ]; do
  tries=$((tries + 1))
  if [ "$tries" -gt 100 ] || ! kill -0 "$stub_pid" 2>/dev/null; then
    echo "FAIL: the stub server did not start"
    exit 1
  fi
  sleep 0.1
done
BASE="http://127.0.0.1:$(cat "$ctl/port")"
# Nothing listens here: used as the HTTPS proxy and as a refused connection.
DEAD="http://127.0.0.1:1"

# The triple the script computes for this host.
case $(uname -m) in
  x86_64 | amd64) arch=x86_64 tw_target=linux-x64 ;;
  aarch64 | arm64) arch=aarch64 tw_target=linux-arm64 ;;
  *) echo "FAIL: no fixture for $(uname -m)"; exit 1 ;;
esac
libc=gnu
if ldd --version 2>&1 | grep -qi musl; then libc=musl; fi

# Two ABIs for this host (the script must fetch both) and one foreign file
# (it must fetch neither that nor anything else).
FILE_A="lazy_html-nif-2.16-$arch-linux-$libc-0.1.10.tar.gz"
FILE_B="lazy_html-nif-2.17-$arch-linux-$libc-0.1.10.tar.gz"
RELEASE_PATH="dashbitco/lazy_html/releases/download/v0.1.10"
mkdir -p "$ctl/root/$RELEASE_PATH"
printf 'nif 2.16 bytes\n' > "$ctl/root/$RELEASE_PATH/$FILE_A"
printf 'nif 2.17 bytes\n' > "$ctl/root/$RELEASE_PATH/$FILE_B"
sha_of() { sha256sum < "$1" | cut -d' ' -f1; }
SHA_A=$(sha_of "$ctl/root/$RELEASE_PATH/$FILE_A")
SHA_B=$(sha_of "$ctl/root/$RELEASE_PATH/$FILE_B")

TW_PATH="tailwindlabs/tailwindcss/releases/download/v3.9.9"
mkdir -p "$ctl/root/$TW_PATH"
printf '#!/bin/sh\necho "tailwindcss v3.9.9"\n' > "$ctl/root/$TW_PATH/tailwindcss-$tw_target"

fails=0
passes=0
cur=
cur_fails=0
t=
n=0
out=
status=0
h_mode=1
h_base=$BASE
h_scale=0

lock_line() { # lock_line <dep> <version>
  echo "  \"$1\": {:hex, :$1, \"$2\", \"0000\", [:mix], [], \"hexpm\", \"1111\"},"
}

make_lock() { # make_lock <project_dir> <lazy_html_version>
  mkdir -p "$1"
  {
    echo '%{'
    lock_line jason 1.4.4
    lock_line lazy_html "$2"
    lock_line vix 0.41.0
    lock_line wasmex 0.15.1
    echo '}'
  } > "$1/mix.lock"
}

begin() { # begin <test name>: fresh project, cache and stub state
  cur=$1
  cur_fails=0
  n=$((n + 1))
  t="$tmp/t$n"
  proj="$t/proj"
  cache_dir="$t/cache/elixir_make"
  mkdir -p "$t/home" "$proj/deps/lazy_html"
  make_lock "$proj" 0.1.10
  # Only lazy_html ships a checksum file here, so it is the only dep `nifs`
  # handles; vix and wasmex are in the lock for `cache-key`.
  cat > "$proj/deps/lazy_html/checksum.exs" <<EOF
%{
  "lazy_html-nif-2.17-aarch64-apple-darwin-0.1.10.tar.gz" => "sha256:00",
  "$FILE_A" => "sha256:$SHA_A",
  "$FILE_B" => "sha256:$SHA_B",
}
EOF
  : > "$t/github_output"
  : > "$t/github_env"
  : > "$ctl/requests.log"
  echo 0 > "$ctl/fail"
  echo 0 > "$ctl/wrong"
  echo 0 > "$ctl/redirect"
  echo 0 > "$ctl/cut"
  echo 618 > "$ctl/status"
  h_mode=1
  h_base=$BASE
  h_scale=0
}

bad() {
  echo "  not ok ($cur): $*"
  cur_fails=$((cur_fails + 1))
}

finish() {
  if [ "$cur_fails" -eq 0 ]; then
    echo "PASS: $cur"
    passes=$((passes + 1))
  else
    echo "FAIL: $cur"
    echo "  last output of the script (exit $status):"
    printf '%s\n' "$out" | sed 's/^/    /'
    fails=$((fails + 1))
  fi
}

# run <script args...>: sets $out (stdout and stderr) and $status. A hook
# variable whose harness value is "-" is left unset.
run() {
  set +e
  out=$(
    [ "$h_mode" = - ] || export FETCH_GITHUB_RELEASE_TEST_MODE="$h_mode"
    [ "$h_base" = - ] || export FETCH_GITHUB_RELEASE_TEST_BASE_URL="$h_base"
    [ "$h_scale" = - ] || export FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE="$h_scale"
    export HOME="$t/home" XDG_CACHE_HOME="$t/cache"
    export https_proxy="$DEAD" HTTPS_PROXY="$DEAD" no_proxy=127.0.0.1,localhost NO_PROXY=127.0.0.1,localhost
    export GITHUB_OUTPUT="$t/github_output" GITHUB_ENV="$t/github_env"
    # shellcheck disable=SC2086 # SCRIPT_SHELL may be two words ("busybox sh")
    exec $SCRIPT_SHELL "$SCRIPT" "$@" 2>&1
  )
  status=$?
  set -e
}

requests() { wc -l < "$ctl/requests.log" | tr -d ' '; }
files_under() { find "$1" -type f 2>/dev/null | wc -l | tr -d ' '; }

exits() { # exits <0|nonzero>
  if [ "$1" = 0 ]; then
    [ "$status" -eq 0 ] || bad "expected exit 0, got $status"
  else
    [ "$status" -ne 0 ] || bad "expected a non-zero exit, got 0"
  fi
}
has() { printf '%s\n' "$out" | grep -qF -- "$1" || bad "output is missing: $1"; }
lacks() { ! printf '%s\n' "$out" | grep -qF -- "$1" || bad "output must not contain: $1"; }
count() { # count <fixed string> <want>: lines of output containing it
  got=$(printf '%s\n' "$out" | grep -cF -- "$1" || true)
  [ "$got" -eq "$2" ] || bad "expected $2 line(s) containing '$1', got $got"
}
eq() { # eq <what> <got> <want>
  [ "$2" = "$3" ] || bad "$1: expected '$3', got '$2'"
}
cached_ok() { # cached_ok <file> <sha>
  if [ -f "$cache_dir/$1" ]; then
    eq "sha256 of cached $1" "$(sha_of "$cache_dir/$1")" "$2"
  else
    bad "$1 is not in the cache"
  fi
}

# --- retry -----------------------------------------------------------------

begin retry_succeeds_on_last_attempt
echo 4 > "$ctl/fail"
run nifs "$proj"
exits 0
count "failed for $BASE/$RELEASE_PATH/$FILE_A: HTTP status 618 from 127.0.0.1 (curl exit 22)" 4
has "attempt 1/5 failed"
has "attempt 4/5 failed"
lacks "attempt 5/5 failed"
cached_ok "$FILE_A" "$SHA_A"
cached_ok "$FILE_B" "$SHA_B"
eq "requests the stub saw" "$(requests)" 6
has "fetch-github-release-binaries: nifs summary: files=2 reused=0 downloaded=2 requests=6"
finish

begin retry_exhausted_reports_attempts_and_status
echo -1 > "$ctl/fail"
run nifs "$proj"
exits nonzero
has "curl could not fetch $BASE/$RELEASE_PATH/$FILE_A after 5 attempts; last HTTP status 618 from 127.0.0.1 (curl exit 22)"
count "::error::" 1
eq "requests the stub saw" "$(requests)" 5
eq "files left in the cache (tarball or .part)" "$(files_under "$t/cache")" 0
has "nifs summary: files=1 reused=0 downloaded=0 requests=5"
finish

begin retry_covers_a_refused_connection
h_base=$DEAD
run nifs "$proj"
exits nonzero
has "after 5 attempts; last HTTP status 000 from 127.0.0.1 (curl exit 7)"
eq "files left in the cache (tarball or .part)" "$(files_under "$t/cache")" 0
finish

# 503 is a status curl's own --retry does retry: were --retry still on the
# command line, the stub would see more than one request per attempt.
begin retry_does_not_multiply_attempts
echo -1 > "$ctl/fail"
echo 503 > "$ctl/status"
run nifs "$proj"
exits nonzero
has "after 5 attempts; last HTTP status 503 from 127.0.0.1 (curl exit 22)"
eq "requests the stub saw" "$(requests)" 5
finish

# A download that dies half way leaves a partial file behind in curl's
# output; every failed attempt has to remove it.
begin retry_removes_a_partial_download
echo -1 > "$ctl/cut"
run nifs "$proj"
exits nonzero
has "after 5 attempts; last HTTP status 200 from 127.0.0.1 (curl exit 18)"
eq "requests the stub saw" "$(requests)" 5
eq "files left in the cache (tarball or .part)" "$(files_under "$t/cache")" 0
echo 1 > "$ctl/cut"
run nifs "$proj"
exits 0
count "HTTP status 200 from 127.0.0.1 (curl exit 18)" 1
cached_ok "$FILE_A" "$SHA_A"
cached_ok "$FILE_B" "$SHA_B"
eq "files in the cache" "$(files_under "$t/cache")" 2
finish

# The release host answers a download with a redirect to another host, so the
# host worth naming is the one that answered last. Each attempt is one curl
# invocation (what `requests` counts) and two requests at the stub.
begin retry_names_the_host_that_answered_after_a_redirect
echo -1 > "$ctl/redirect"
echo -1 > "$ctl/fail"
run nifs "$proj"
exits nonzero
has "curl could not fetch $BASE/$RELEASE_PATH/$FILE_A after 5 attempts; last HTTP status 618 from localhost (curl exit 22)"
eq "requests the stub saw" "$(requests)" 10
has "nifs summary: files=1 reused=0 downloaded=0 requests=5"
echo 0 > "$ctl/fail"
: > "$ctl/requests.log"
run nifs "$proj"
exits 0
cached_ok "$FILE_A" "$SHA_A"
eq "requests the stub saw" "$(requests)" 4
has "nifs summary: files=2 reused=0 downloaded=2 requests=2"
finish

begin retry_backoff_doubles
echo 4 > "$ctl/fail"
h_scale=1
run nifs "$proj"
exits 0
has "attempt 1/5 failed for $BASE/$RELEASE_PATH/$FILE_A: HTTP status 618 from 127.0.0.1 (curl exit 22); retrying in 0.002s"
has "attempt 2/5 failed for $BASE/$RELEASE_PATH/$FILE_A: HTTP status 618 from 127.0.0.1 (curl exit 22); retrying in 0.004s"
has "attempt 3/5 failed for $BASE/$RELEASE_PATH/$FILE_A: HTTP status 618 from 127.0.0.1 (curl exit 22); retrying in 0.008s"
has "attempt 4/5 failed for $BASE/$RELEASE_PATH/$FILE_A: HTTP status 618 from 127.0.0.1 (curl exit 22); retrying in 0.016s"
finish

# With no scale the first sleep is the real 2 s; one failure keeps it cheap.
begin retry_backoff_defaults_to_real_seconds
echo 1 > "$ctl/fail"
h_scale=-
started=$(date +%s)
run nifs "$proj"
elapsed=$(($(date +%s) - started))
exits 0
has "attempt 1/5 failed for $BASE/$RELEASE_PATH/$FILE_A: HTTP status 618 from 127.0.0.1 (curl exit 22); retrying in 2s"
[ "$elapsed" -ge 2 ] || bad "expected the run to take at least 2 s, took $elapsed"
finish

begin tailwind_download_is_retried
echo 2 > "$ctl/fail"
mkdir -p "$proj/config"
printf 'import Config\n\nconfig :tailwind,\n  version: "3.9.9",\n  default: []\n' > "$proj/config/config.exs"
run tailwind "$proj"
exits 0
count "failed for $BASE/$TW_PATH/tailwindcss-$tw_target: HTTP status 618 from 127.0.0.1 (curl exit 22)" 2
eq "requests the stub saw" "$(requests)" 3
[ -x "$proj/_build/tailwind-$tw_target" ] || bad "no executable at _build/tailwind-$tw_target"
finish

# --- reuse and checksums ---------------------------------------------------

begin warm_run_makes_zero_requests
run nifs "$proj"
exits 0
has "nifs summary: files=2 reused=0 downloaded=2 requests=2"
cold=$(requests)
eq "requests the stub saw on the cold run" "$cold" 2
run nifs "$proj"
exits 0
has "fetch-github-release-binaries: nifs summary: files=2 reused=2 downloaded=0 requests=0"
eq "requests the stub saw after the warm run" "$(requests)" "$cold"
cached_ok "$FILE_A" "$SHA_A"
cached_ok "$FILE_B" "$SHA_B"
finish

begin corrupt_cached_file_is_redownloaded
run nifs "$proj"
exits 0
cold=$(requests)
printf 'truncated by a killed job\n' > "$cache_dir/$FILE_B"
run nifs "$proj"
exits 0
has "::warning::"
has "$cache_dir/$FILE_B"
cached_ok "$FILE_B" "$SHA_B"
eq "requests the stub saw for the repair" "$(($(requests) - cold))" 1
has "nifs summary: files=2 reused=1 downloaded=1 requests=1"
finish

begin wrong_bytes_fail_loudly
echo -1 > "$ctl/wrong"
run nifs "$proj"
exits nonzero
has "::error::"
has "$FILE_A"
has "$proj/deps/lazy_html/checksum.exs"
eq "downloads tried (the first and exactly one more)" "$(requests)" 2
eq "files left in the cache (tarball or .part)" "$(files_under "$t/cache")" 0
finish

begin wrong_bytes_once_then_right_bytes_recover
echo 1 > "$ctl/wrong"
run nifs "$proj"
exits 0
has "::warning::"
cached_ok "$FILE_A" "$SHA_A"
cached_ok "$FILE_B" "$SHA_B"
eq "requests the stub saw" "$(requests)" 3
has "nifs summary: files=2 reused=0 downloaded=2 requests=3"
finish

begin corrupt_cached_file_with_wrong_bytes_upstream_fails
run nifs "$proj"
exits 0
printf 'truncated by a killed job\n' > "$cache_dir/$FILE_A"
echo -1 > "$ctl/wrong"
run nifs "$proj"
exits nonzero
has "$proj/deps/lazy_html/checksum.exs"
[ ! -e "$cache_dir/$FILE_A" ] || bad "the mismatching $FILE_A was left in the cache"
finish

# --- cache-key (no hook variable set: the script's ordinary mode) ----------

begin cache_key_names_every_table_dep
h_mode=- h_base=- h_scale=-
rm -rf "$proj/deps"
run cache-key "$proj"
exits 0
eq "cache key" "$out" "nif-tarballs-v1-$arch-$libc-lazy_html-0.1.10-vix-0.41.0-wasmex-0.15.1"
lacks "::warning::"
finish

begin cache_key_changes_with_version
h_mode=- h_base=- h_scale=-
run cache-key "$proj"
exits 0
before=$out
make_lock "$t/bumped" 0.1.11
run cache-key "$t/bumped"
exits 0
has "lazy_html-0.1.11"
[ "$out" != "$before" ] || bad "the key did not change when lazy_html went 0.1.10 -> 0.1.11: $out"
finish

begin cache_key_same_for_same_versions_across_projects
h_mode=- h_base=- h_scale=-
run cache-key "$proj"
exits 0
one=$out
make_lock "$t/sibling" 0.1.10
run cache-key "$proj" "$t/sibling"
exits 0
eq "key for two projects locking the same versions" "$out" "$one"
run cache-key "$t/sibling" "$proj"
eq "key with the projects in the other order" "$out" "$one"
make_lock "$t/bumped" 0.1.11
run cache-key "$proj" "$t/bumped"
exits 0
eq "key for two projects locking different lazy_html versions" "$out" \
  "nif-tarballs-v1-$arch-$libc-lazy_html-0.1.10-lazy_html-0.1.11-vix-0.41.0-wasmex-0.15.1"
finish

begin cache_key_without_a_lock_dies
h_mode=- h_base=- h_scale=-
run cache-key "$t/nowhere"
exits nonzero
has "no mix.lock at $t/nowhere/mix.lock"
lacks "nif-tarballs-v1"
finish

# A table dep locked from git has no release version to key on: say so
# instead of printing a key that silently leaves it out.
begin cache_key_table_dep_not_from_hex_dies
h_mode=- h_base=- h_scale=-
echo '  "vix": {:git, "https://example.invalid/vix.git", "abc", []},' > "$proj/mix.lock"
run cache-key "$proj"
exits nonzero
has "vix is not a hex dep"
lacks "nif-tarballs-v1"
finish

# --- the test hook fails closed --------------------------------------------

begin hook_without_flag_dies
h_mode=- h_scale=-
run nifs "$proj"
exits nonzero
has "FETCH_GITHUB_RELEASE_TEST_BASE_URL is set but FETCH_GITHUB_RELEASE_TEST_MODE is not 1"
h_mode=0
run nifs "$proj"
exits nonzero
has "FETCH_GITHUB_RELEASE_TEST_BASE_URL is set but FETCH_GITHUB_RELEASE_TEST_MODE is not 1"
h_mode=- h_base=- h_scale=0
run nifs "$proj"
exits nonzero
has "FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE is set but FETCH_GITHUB_RELEASE_TEST_MODE is not 1"
eq "requests the stub saw" "$(requests)" 0
eq "files in the cache" "$(files_under "$t/cache")" 0
finish

begin hook_non_loopback_dies
for bad_base in "http://example.invalid:8080" "https://127.0.0.1:8443" "http://127.0.0.1" \
  "http://127.0.0.1:" "http://127.0.0.1:80/x" "http://127.0.0.1.example.invalid:80" \
  "http://localhost:8080" "http://127.0.0.1:80@example.invalid" ""; do
  h_base=$bad_base
  run nifs "$proj"
  exits nonzero
  has "FETCH_GITHUB_RELEASE_TEST_BASE_URL must be http://127.0.0.1:<port>"
  lacks "attempt 1/5"
done
eq "requests the stub saw" "$(requests)" 0
eq "files in the cache" "$(files_under "$t/cache")" 0
finish

begin hook_bad_backoff_scale_dies
h_scale=fast
run nifs "$proj"
exits nonzero
has "FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE must be a whole number"
eq "requests the stub saw" "$(requests)" 0
finish

begin test_mode_announces_itself
run nifs "$proj"
exits 0
count "::warning::fetch-github-release-binaries: TEST MODE" 1
finish

begin download_retry_writes_no_github_output
echo 2 > "$ctl/fail"
run nifs "$proj"
exits 0
count "HTTP status 618" 2
eq "requests the stub saw" "$(requests)" 4
eq "bytes in GITHUB_OUTPUT" "$(wc -c < "$t/github_output" | tr -d ' ')" 0
eq "bytes in GITHUB_ENV" "$(wc -c < "$t/github_env" | tr -d ' ')" 0
finish

# ---- static guards on the CI wiring -----------------------------------------
#
# These read .github/ and the Dockerfiles as text; they run nothing. Each one
# is first shown to fire on planted text (a guard that cannot fail proves
# nothing), then run on the real tree.

# One line per `nifs` call in a workflow job that has not used the composite
# action earlier in the same job. Comment lines are not call sites.
wiring_violations() { # wiring_violations <workflow file>
  awk '
    /^  [A-Za-z0-9_-]+:[ \t]*$/ { job = $1; sub(/:$/, "", job); wired = 0; next }
    /^[ \t]*#/ { next }
    /uses: \.\/\.github\/actions\/nif-tarball-cache[ \t]*$/ { wired = 1; next }
    /fetch-github-release-binaries\.sh"?[ \t]+nifs/ {
      if (!wired) print "line " FNR ": job " job " calls nifs without using the nif-tarball-cache action first"
    }
  ' "$1"
}

# The jobs that use the composite action, in file order, space separated.
wired_jobs() { # wired_jobs <workflow file>
  awk '
    /^  [A-Za-z0-9_-]+:[ \t]*$/ { job = $1; sub(/:$/, "", job); next }
    /^[ \t]*#/ { next }
    /uses: \.\/\.github\/actions\/nif-tarball-cache[ \t]*$/ { printf "%s ", job }
  ' "$1"
}

# How many direct (not through the action) `nifs` calls a workflow makes.
direct_nifs_calls() { # direct_nifs_calls <workflow file>
  grep -v '^[[:space:]]*#' "$1" | grep -c 'fetch-github-release-binaries\.sh"\{0,1\}[[:space:]]\{1,\}nifs' || true
}

# Every workflow, action and Dockerfile under a tree: the files the test hook
# must never be named in.
hook_scan_files() { # hook_scan_files <root>
  (
    cd "$1"
    if [ -d .github ]; then find .github -type f; fi
    find . \( -name .git -o -name deps -o -name _build -o -name node_modules \) -prune -o \
      -type f \( -name 'Dockerfile*' -o -name '*.Dockerfile' -o -name 'Containerfile*' \) -print
  ) | sed 's|^\./||' | LC_ALL=C sort
}

hook_name_hits() { # hook_name_hits <root>: file:line of every hook name
  hook_scan_files "$1" | while IFS= read -r f; do
    grep -n 'FETCH_GITHUB_RELEASE_TEST_' "$1/$f" | sed "s|^|$f:|" || true
  done
}

code_lines() { grep -v '^[[:space:]]*#' "$1" || true; } # a file without its comment lines

# One line per way the composite action could restore or save under a key
# that is not the script's `cache-key` output for the project.
action_key_violations() { # action_key_violations <action.yml>
  a_code=$(code_lines "$1")
  a_n() { printf '%s\n' "$a_code" | grep -c -- "$1" || true; }
  a_nf() { printf '%s\n' "$a_code" | grep -cF -- "$1" || true; }
  # shellcheck disable=SC2016 # literal text of the action, not expanded here
  {
    [ "$(a_nf 'key=$(sh "$GITHUB_WORKSPACE/scripts/fetch-github-release-binaries.sh" cache-key "$NIF_PROJECT")')" -eq 1 ] ||
      echo "the key is not computed by the script's cache-key from the project"
    [ "$(a_n '^[[:space:]]*key=')" -eq 1 ] ||
      echo "the shell variable key is assigned more or less than once"
    [ "$(a_nf 'echo "key=$key" >> "$GITHUB_OUTPUT"')" -eq 1 ] ||
      echo "the computed key is not the step output"
    [ "$(a_n '^[[:space:]]*id: key[[:space:]]*$')" -eq 1 ] ||
      echo "no single step has id: key"
    [ "$(a_n '^[[:space:]]*key:')" -eq 2 ] ||
      echo "expected exactly two key: inputs (restore and save)"
    [ "$(a_n '^[[:space:]]*key: \${{ steps\.key\.outputs\.key }}[[:space:]]*$')" -eq 2 ] ||
      echo "a key: input is not exactly the key step's output"
    [ "$(a_n 'restore-keys')" -eq 0 ] ||
      echo "restore-keys is set, so an entry saved for other versions could be restored"
    [ "$(a_n '^[[:space:]]*uses: actions/cache/restore@v5[[:space:]]*$')" -eq 1 ] ||
      echo "expected exactly one actions/cache/restore@v5 step"
    [ "$(a_n '^[[:space:]]*uses: actions/cache/save@v5[[:space:]]*$')" -eq 1 ] ||
      echo "expected exactly one actions/cache/save@v5 step"
    [ "$(a_n '^[[:space:]]*-\{0,1\}[[:space:]]*uses:')" -eq 2 ] ||
      echo "the action uses something besides cache restore and save"
    [ "$(a_n '^[[:space:]]*~/\.cache/elixir_make[[:space:]]*$')" -eq 2 ] &&
      [ "$(a_n '^[[:space:]]*~/\.cache/rustler_precompiled/precompiled_nifs[[:space:]]*$')" -eq 2 ] &&
      [ "$(a_n '^[[:space:]]*~/')" -eq 4 ] && [ "$(a_n '^[[:space:]]*path: |[[:space:]]*$')" -eq 2 ] ||
      echo "restore and save do not both name exactly the two directories the script writes"
    [ "$(a_n "^[[:space:]]*if: steps\.key\.outputs\.cacheable == 'true'[[:space:]]*\$")" -eq 1 ] ||
      echo "restore is not skipped for a key that names no dep (-none)"
    [ "$(a_n "^[[:space:]]*if: steps\.key\.outputs\.cacheable == 'true' && steps\.restore\.outputs\.cache-hit != 'true' && steps\.fetch\.outputs\.savable == 'true'[[:space:]]*\$")" -eq 1 ] ||
      echo "save is not limited to a miss on a key that names deps, with files fetched"
    [ "$(a_nf 'nif-tarballs-*-none) cacheable=false ;;')" -eq 1 ] ||
      echo "a -none key is not marked uncacheable"
    [ "$(a_nf 'sh "$GITHUB_WORKSPACE/scripts/fetch-github-release-binaries.sh" nifs "$NIF_PROJECT"')" -eq 1 ] ||
      echo "the action does not run the script's nifs for the project exactly once"
    [ "$(a_n 'curl\|wget\|releases/download\|https\{0,1\}://')" -eq 0 ] ||
      echo "the action has download logic of its own"
    [ "$(a_n 'continue-on-error')" -eq 0 ] ||
      echo "the action swallows a failure with continue-on-error"
  }
}

repo_root=$(dirname "$scripts_dir")
CI_YML="$repo_root/.github/workflows/ci.yml"
ACTION_YML="$repo_root/.github/actions/nif-tarball-cache/action.yml"
WIRED_JOBS="test-checks test-shard test-with-play test-with-social-checks test-with-social-shard test-with-goals "

begin ci_every_nifs_call_is_behind_the_cache_action
out='' status=0
# Positive control: one job wired, one not, one with only a commented call.
cat > "$t/planted.yml" <<'EOF'
jobs:
  wired:
    steps:
      - uses: ./.github/actions/nif-tarball-cache
      - run: sh "$GITHUB_WORKSPACE/scripts/fetch-github-release-binaries.sh" nifs .
  unwired:
    steps:
      - run: |
          mix deps.get
          sh "$GITHUB_WORKSPACE/scripts/fetch-github-release-binaries.sh" nifs .
  late:
    steps:
      - run: sh scripts/fetch-github-release-binaries.sh nifs .
      - uses: ./.github/actions/nif-tarball-cache
  commented:
    steps:
      # - uses: ./.github/actions/nif-tarball-cache
      # sh scripts/fetch-github-release-binaries.sh nifs .
      - run: "true"
EOF
eq "violations in the planted workflow" "$(wiring_violations "$t/planted.yml" | tr '\n' ';')" \
  "line 10: job unwired calls nifs without using the nif-tarball-cache action first;line 13: job late calls nifs without using the nif-tarball-cache action first;"
eq "wired jobs in the planted workflow" "$(wired_jobs "$t/planted.yml")" "wired late "
eq "direct nifs calls in the planted workflow" "$(direct_nifs_calls "$t/planted.yml")" 3
# The real workflow.
out=$(wiring_violations "$CI_YML")
eq "nifs calls in ci.yml outside a job that used the action" "$out" ""
eq "ci.yml jobs that use the action" "$(wired_jobs "$CI_YML")" "$WIRED_JOBS"
# The two later calls in test-with-play stay direct: they show the parser
# sees real call sites, and they are in a job the action already ran in.
eq "direct nifs calls left in ci.yml" "$(direct_nifs_calls "$CI_YML")" 2
finish

begin ci_action_key_is_the_scripts_cache_key
out='' status=0
if [ -f "$ACTION_YML" ]; then
  out=$(action_key_violations "$ACTION_YML")
  eq "violations in the composite action" "$out" ""
  # Positive controls: the same checker on the action with one line changed.
  # shellcheck disable=SC2016 # a sed pattern for literal action text
  sed 's|key=\$(sh .*cache-key.*)|key=nif-tarballs-v1-constant|' "$ACTION_YML" > "$t/constant.yml"
  case $(action_key_violations "$t/constant.yml") in
    *"not computed by the script's cache-key"*) ;;
    *) bad "a constant key in the action is not reported" ;;
  esac
  sed 's|^\( *\)key: \${{ steps.key.outputs.key }}|\1key: nif-tarballs-v1-literal|' "$ACTION_YML" > "$t/literal.yml"
  case $(action_key_violations "$t/literal.yml") in
    *"not exactly the key step's output"*) ;;
    *) bad "a literal key: input in the action is not reported" ;;
  esac
  sed 's|^\( *\)key: \${{ steps.key.outputs.key }}|&\n\1restore-keys: nif-tarballs-v1-|' "$ACTION_YML" > "$t/prefix.yml"
  case $(action_key_violations "$t/prefix.yml") in
    *"restore-keys is set"*) ;;
    *) bad "restore-keys in the action is not reported" ;;
  esac
else
  bad "no composite action at $ACTION_YML"
fi
finish

begin ci_names_the_test_hook_nowhere
out='' status=0
# Positive control: a planted tree with the hook named in each kind of file.
mkdir -p "$t/tree/.github/workflows" "$t/tree/.github/actions/x" "$t/tree/apps/a" "$t/tree/deps/b"
echo "env: { FETCH_GITHUB_RELEASE_TEST_MODE: 1 }" > "$t/tree/.github/workflows/w.yml"
echo "# FETCH_GITHUB_RELEASE_TEST_BASE_URL" > "$t/tree/.github/actions/x/action.yml"
echo "ENV FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE=0" > "$t/tree/apps/a/Dockerfile"
echo "ENV FETCH_GITHUB_RELEASE_TEST_MODE=1" > "$t/tree/deps/b/Dockerfile"
echo "FETCH_GITHUB_RELEASE_TEST_MODE=1" > "$t/tree/apps/a/notes.txt"
eq "hook names found in the planted tree" "$(hook_name_hits "$t/tree" | cut -d: -f1,2 | tr '\n' ' ')" \
  ".github/actions/x/action.yml:1 .github/workflows/w.yml:1 apps/a/Dockerfile:1 "
# The real tree: the scan must see the files that matter, and find nothing.
scanned=$(hook_scan_files "$repo_root")
for must in .github/workflows/ci.yml .github/actions/nif-tarball-cache/action.yml \
  apps/platform/Dockerfile apps/burrow_release/Dockerfile; do
  printf '%s\n' "$scanned" | grep -qxF "$must" || bad "the scan did not read $must"
done
out=$(hook_name_hits "$repo_root")
eq "FETCH_GITHUB_RELEASE_TEST_ names in workflows, actions and Dockerfiles" "$out" ""
finish

# The composite action's two shell steps, run for real: the text of each
# `run:` block is cut out of action.yml and executed as the runner would
# (`sh -e`), against the stub. The cache restore and save steps are GitHub's
# and cannot run here; what they are given is pinned by the static test above.

action_step() { # action_step <step id>: the body of that step's run block
  awk -v want="      id: $1" '
    $0 == want { found = 1; next }
    found && !body && /^      run: \|[ \t]*$/ { body = 1; next }
    body && /^        / { print substr($0, 9); next }
    body && /^[ \t]*$/ { print ""; next }
    body { exit }
  ' "$ACTION_YML"
}

# run_step <step id> <project> <cache-hit>: sets $out and $status like run.
run_step() {
  action_step "$1" > "$t/step.sh"
  [ -s "$t/step.sh" ] || bad "no run block for step id $1 in the action"
  set +e
  out=$(
    cd "$t" && exec env \
      FETCH_GITHUB_RELEASE_TEST_MODE=1 FETCH_GITHUB_RELEASE_TEST_BASE_URL="$BASE" \
      FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE=0 \
      HOME="$t/home" XDG_CACHE_HOME="$t/cache" \
      https_proxy="$DEAD" HTTPS_PROXY="$DEAD" no_proxy=127.0.0.1,localhost NO_PROXY=127.0.0.1,localhost \
      GITHUB_OUTPUT="$t/github_output" GITHUB_ENV="$t/github_env" \
      GITHUB_WORKSPACE="$repo_root" NIF_PROJECT="$2" NIF_CACHE_HIT="$3" \
      NIF_CACHE_KEY=nif-tarballs-v1-harness \
      sh -e "$t/step.sh" 2>&1
  )
  status=$?
  set -e
}
step_output() { tr '\n' ';' < "$t/github_output"; }

begin action_key_step_outputs_the_scripts_key
h_mode=- h_base=- h_scale=-
run cache-key "$proj"
want_key=$out
run_step key proj ""
exits 0
eq "step outputs" "$(step_output)" "key=$want_key;cacheable=true;"
has "nif-tarball-cache: key=$want_key cacheable=true"
# A bumped version is a different key.
make_lock "$proj" 0.1.11
: > "$t/github_output"
run_step key proj ""
exits 0
eq "step outputs after a version bump" "$(step_output)" \
  "key=nif-tarballs-v1-$arch-$libc-lazy_html-0.1.11-vix-0.41.0-wasmex-0.15.1;cacheable=true;"
finish

begin action_key_step_marks_a_project_without_nif_deps_uncacheable
{ echo '%{'; lock_line jason 1.4.4; echo '}'; } > "$proj/mix.lock"
run_step key proj ""
exits 0
eq "step outputs" "$(step_output)" "key=nif-tarballs-v1-$arch-$libc-none;cacheable=false;"
finish

begin action_key_step_fails_when_the_key_cannot_be_computed
{
  echo '%{'
  echo '  "lazy_html": {:git, "https://example.invalid/lazy_html.git", "abc", []},'
  echo '}'
} > "$proj/mix.lock"
run_step key proj ""
exits nonzero
has "::error::nif-tarball-cache: could not compute the cache key"
eq "step outputs" "$(step_output)" ""
rm "$proj/mix.lock"
run_step key proj ""
exits nonzero
eq "step outputs without a lock" "$(step_output)" ""
finish

begin action_fetch_step_cold_then_warm
run_step fetch proj ""
exits 0
has "nif-tarball-cache: key=nif-tarballs-v1-harness restore=miss"
has "nifs summary: files=2 reused=0 downloaded=2 requests=2"
eq "step outputs (cold)" "$(step_output)" "savable=true;"
eq "requests the stub saw (cold)" "$(requests)" 2
cached_ok "$FILE_A" "$SHA_A"
cached_ok "$FILE_B" "$SHA_B"
: > "$t/github_output"
run_step fetch proj true
exits 0
has "nif-tarball-cache: key=nif-tarballs-v1-harness restore=hit"
has "nifs summary: files=2 reused=2 downloaded=0 requests=0"
lacks "::warning::nif-tarball-cache"
eq "requests the stub saw (warm)" "$(requests)" 2
finish

begin action_fetch_step_warns_when_a_hit_still_downloads
run_step fetch proj true
exits 0
count "::warning::nif-tarball-cache: cache entry nif-tarballs-v1-harness was restored but 2 file(s) still had to be downloaded" 1
finish

begin action_fetch_step_fails_when_the_download_fails
echo 99 > "$ctl/fail"
run_step fetch proj ""
exits nonzero
has "after 5 attempts"
has "nifs summary: files=1 reused=0 downloaded=0 requests=5"
eq "step outputs" "$(step_output)" ""
finish

begin action_fetch_step_never_marks_an_empty_fetch_savable
rm "$proj/deps/lazy_html/checksum.exs"
run_step fetch proj ""
exits 0
has "nifs summary: files=0 reused=0 downloaded=0 requests=0"
eq "step outputs" "$(step_output)" "savable=false;"
finish

begin ci_fetch_script_tests_gates_nothing
out='' status=0
eq "fetch-script-tests job definitions in ci.yml" "$(grep -c '^  fetch-script-tests:[[:space:]]*$' "$CI_YML" || true)" 1
out=$(code_lines "$CI_YML" | grep -n 'needs:.*fetch-script-tests' || true)
eq "needs: lines that name fetch-script-tests" "$out" ""
# Block-list form: a needs: list item on its own line.
out=$(code_lines "$CI_YML" | grep -n '^[[:space:]]*-[[:space:]]*fetch-script-tests[[:space:]]*$' || true)
eq "list items that name fetch-script-tests" "$out" ""
finish

echo "fetch_github_release_binaries_test.sh: $passes passed, $fails failed."
if [ "$fails" -ne 0 ]; then
  exit 1
fi
echo "fetch_github_release_binaries_test.sh: all checks passed."
