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

echo "fetch_github_release_binaries_test.sh: $passes passed, $fails failed."
if [ "$fails" -ne 0 ]; then
  exit 1
fi
echo "fetch_github_release_binaries_test.sh: all checks passed."
