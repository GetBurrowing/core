#!/bin/sh
# Fetch the binaries Mix deps download from GitHub release URLs with curl,
# into the exact paths those deps look in first, so their own Erlang
# `:httpc` download never runs.
#
# Why: since 2026-10-23 a GitHub release download answers with a 302 whose
# header block is ~10.7 KB (a ~9.2 KB content-security-policy plus a ~0.9 KB
# signed Location). OTP 28's httpc (inets 9.6) caps the TOTAL response header
# block at its 10240-byte `max_header_size` default and fails with
# {:error, {:header_too_long, {:max, 10240}}}. tailwind, rustler_precompiled
# and elixir_make all call `:httpc.request/4` without that option, and none of
# their current releases (tailwind 0.5.1, rustler_precompiled 0.10.0,
# elixir_make 0.10.0) sets it. curl has no such cap.
#
# Usage (from anywhere; paths may be relative to the current directory):
#
#   fetch-github-release-binaries.sh tailwind <project_dir> [<config.exs>]
#       Puts tailwindcss at <project_dir>/_build/tailwind-<target>, which is
#       Tailwind.bin_path/0 for a project that sets no `config :tailwind,
#       path:`. The version is `config :tailwind, version:` in <config.exs>
#       (default <project_dir>/config/config.exs). `mix tailwind.install
#       --if-missing` then finds that version installed and downloads nothing.
#
#   fetch-github-release-binaries.sh nifs <project_dir>
#       For every dep in <project_dir>/deps that ships a precompiled-NIF
#       checksum file, downloads this host's artefacts into the cache that
#       rustler_precompiled / elixir_make read before downloading, and checks
#       each against the dep's own checksum file. Run after `mix deps.get`
#       and before the deps compile. The cache is per-user, so one run covers
#       every project on the host that locks the same versions. A file
#       already in the cache is reused only if its sha256 matches; one that
#       does not is deleted and downloaded again. Ends with one line:
#         fetch-github-release-binaries: nifs summary: files=N reused=N downloaded=N requests=N
#       where `requests` is every curl invocation made, so `requests=0` means
#       the run touched no network.
#
#   fetch-github-release-binaries.sh cache-key <project_dir>...
#       Prints one line naming what `nifs` would put in the cache for these
#       projects on this host: nif-tarballs-v1-<arch>-<libc>-<dep>-<version>-...
#       for every dep of the table below found in the projects' mix.lock
#       files, sorted and de-duplicated. Reads only mix.lock (no deps/
#       needed), so it can run before `mix deps.get`. The NIF ABI is not a
#       key part: `nifs` fetches every ABI the checksum file lists for the
#       triple, so the file set follows from dep, version and triple.
#
# Downloads: every download goes through fetch() below, which tries up to 5
# times, sleeping 2, 4, 8 and 16 s in between, on ANY failure (a curl error
# or a status that is not 2xx). curl's own --retry is not used: it retries
# only the statuses curl calls transient (408, 429, 500, 502, 503, 504), and
# the release host has answered with others (618 on 2026-12-01), which ended
# the step on the first failure.
#
# Versions are never written here: they come from config.exs (tailwind) and
# <project_dir>/mix.lock (NIF deps); file names and sha256s come from the
# deps' checksum files. A dep that ships a checksum file and is not in the
# table below FAILS this script, so a new precompiled dep cannot fall back
# to httpc unnoticed.
#
# Test hook, for scripts/test/fetch_github_release_binaries_test.sh only. It
# is honoured ONLY with FETCH_GITHUB_RELEASE_TEST_MODE=1 and dies otherwise:
#   FETCH_GITHUB_RELEASE_TEST_BASE_URL       replaces https://github.com; must
#                                            be http://127.0.0.1:<port>
#   FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE  milliseconds slept per nominal
#                                            second of backoff (default 1000)
# Test mode announces itself with a ::warning:: line and changes nothing
# else: every sha256 check still runs.
set -eu

github=https://github.com
backoff_scale=1000
max_attempts=5
requests=0

die() {
  echo "::error::fetch-github-release-binaries: $*" >&2
  exit 1
}

test_hook() {
  if [ "${FETCH_GITHUB_RELEASE_TEST_MODE:-}" != 1 ]; then
    [ -z "${FETCH_GITHUB_RELEASE_TEST_BASE_URL+set}" ] ||
      die "FETCH_GITHUB_RELEASE_TEST_BASE_URL is set but FETCH_GITHUB_RELEASE_TEST_MODE is not 1"
    [ -z "${FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE+set}" ] ||
      die "FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE is set but FETCH_GITHUB_RELEASE_TEST_MODE is not 1"
    return 0
  fi
  if [ -n "${FETCH_GITHUB_RELEASE_TEST_BASE_URL+set}" ]; then
    port=${FETCH_GITHUB_RELEASE_TEST_BASE_URL#http://127.0.0.1:}
    case $port in
      "$FETCH_GITHUB_RELEASE_TEST_BASE_URL" | "" | *[!0-9]*)
        die "FETCH_GITHUB_RELEASE_TEST_BASE_URL must be http://127.0.0.1:<port>, got '$FETCH_GITHUB_RELEASE_TEST_BASE_URL'"
        ;;
    esac
    github=$FETCH_GITHUB_RELEASE_TEST_BASE_URL
  fi
  if [ -n "${FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE+set}" ]; then
    case $FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE in
      "" | *[!0-9]*)
        die "FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE must be a whole number of milliseconds, got '$FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE'"
        ;;
    esac
    backoff_scale=$FETCH_GITHUB_RELEASE_TEST_BACKOFF_SCALE
  fi
  echo "::warning::fetch-github-release-binaries: TEST MODE: downloading from $github, backoff ${backoff_scale} ms per second" >&2
}

# Downloads url to dest, or dies. Up to $max_attempts tries; the loop covers
# the download and nothing else. dest appears only once a download succeeded
# (written as a .part file and renamed); a failed attempt leaves nothing.
fetch() { # url dest
  f_url=$1
  f_dest=$2
  f_tmp="$f_dest.part.$$"
  f_attempt=1
  f_delay=2
  while :; do
    requests=$((requests + 1))
    f_exit=0
    # No --retry: this loop is the retry, and attempts must not multiply.
    f_seen=$(curl -fsSL --connect-timeout 20 --max-time 300 \
      -o "$f_tmp" -w '%{http_code} %{url_effective}' "$f_url" </dev/null) || f_exit=$?
    f_status=${f_seen%% *}
    f_status=${f_status:-000}
    # The host that answered last, which after a redirect is not the one asked.
    f_host=$(printf '%s\n' "${f_seen#* }" | sed -n '1{s|^[a-zA-Z][a-zA-Z0-9+.-]*://||;s|[/?#].*||;s|^.*@||;s|:[0-9]*$||;p;}')
    f_host=${f_host:-unknown host}
    if [ "$f_exit" -eq 0 ]; then
      case $f_status in
        2??)
          mv "$f_tmp" "$f_dest"
          return 0
          ;;
      esac
    fi
    rm -f "$f_tmp"
    f_what="HTTP status $f_status from $f_host (curl exit $f_exit)"
    [ "$f_attempt" -lt "$max_attempts" ] ||
      die "curl could not fetch $f_url after $max_attempts attempts; last $f_what"
    f_ms=$((f_delay * backoff_scale))
    if [ $((f_ms % 1000)) -eq 0 ]; then
      f_sleep=$((f_ms / 1000))
    else
      f_sleep=$(printf '%d.%03d' $((f_ms / 1000)) $((f_ms % 1000)))
    fi
    echo "fetch-github-release-binaries: attempt $f_attempt/$max_attempts failed for $f_url: $f_what; retrying in ${f_sleep}s" >&2
    [ "$f_ms" -eq 0 ] || sleep "$f_sleep"
    f_attempt=$((f_attempt + 1))
    f_delay=$((f_delay * 2))
  done
}

is_musl() {
  ldd --version 2>&1 | grep -qi musl
}

cmd_tailwind() {
  project=$1
  config=${2:-$project/config/config.exs}
  [ -f "$config" ] || die "no config file at $config"

  version=$(awk '
    /^config :tailwind,/ { in_block = 1; next }
    /^config / { in_block = 0 }
    in_block && /version:/ {
      if (match($0, /"[^"]+"/)) { print substr($0, RSTART + 1, RLENGTH - 2); exit }
    }' "$config")
  [ -n "$version" ] || die "no 'config :tailwind, version:' in $config"

  # Tailwind.target/0 for the Linux targets these images and runners use.
  case $(uname -m) in
    x86_64 | amd64) target=linux-x64 ;;
    aarch64 | arm64) target=linux-arm64 ;;
    *) die "no tailwind target for $(uname -m)" ;;
  esac
  case $version in 4.*) is_musl && target="$target-musl" ;; esac

  # NO_COLOR as Tailwind.bin_version/0 sets it: under CI the banner is
  # coloured, with an escape code between "tailwindcss" and the version.
  dest="$project/_build/tailwind-$target"
  if [ -x "$dest" ] && NO_COLOR=1 "$dest" --help 2>&1 | grep -q "tailwindcss v$version"; then
    echo "tailwind v$version already at $dest"
    return
  fi
  mkdir -p "$project/_build"
  fetch "$github/tailwindlabs/tailwindcss/releases/download/v$version/tailwindcss-$target" "$dest"
  chmod +x "$dest"
  NO_COLOR=1 "$dest" --help 2>&1 | grep -q "tailwindcss v$version" ||
    die "$dest does not report tailwindcss v$version"
  echo "tailwind v$version -> $dest"
}

# Sets arch and libc, the two parts of every NIF target triple used here.
host_triple() {
  case $(uname -m) in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) die "no NIF target for $(uname -m)" ;;
  esac
  libc=gnu
  if is_musl; then libc=musl; fi
}

# The table: every dep whose precompiled NIF this script knows how to fetch.
# A dep must be in BOTH nif_deps (which `cache-key` walks) and nif_dep().
nif_deps="lazy_html vix wasmex"

# dep | GitHub repo | which cache | that library's target triple
nif_dep() { # dep; needs arch, libc, rustler_cache, make_cache
  case $1 in
    wasmex) repo=tessi/wasmex dir=$rustler_cache triple=$arch-unknown-linux-$libc ;;
    vix) repo=akash-akya/vix dir=$make_cache triple=$arch-linux-$libc ;;
    lazy_html) repo=dashbitco/lazy_html dir=$make_cache triple=$arch-linux-$libc ;;
    *) return 1 ;;
  esac
}

lock_version() { # dep lock
  sed -n "s/.*\"$1\": {:hex, :$1, \"\([^\"]*\)\".*/\1/p" "$2"
}

sha256_ok() { # sha file
  echo "$1  $2" | sha256sum -c - >/dev/null 2>&1
}

nifs_summary() {
  echo "fetch-github-release-binaries: nifs summary: files=$nifs_files reused=$nifs_reused downloaded=$nifs_downloaded requests=$requests"
}

cmd_nifs() {
  project=$1
  lock="$project/mix.lock"
  [ -f "$lock" ] || die "no mix.lock at $lock"
  [ -d "$project/deps" ] || die "no deps in $project (run mix deps.get first)"

  cache=${XDG_CACHE_HOME:-$HOME/.cache}
  rustler_cache=${RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH:-$cache/rustler_precompiled/precompiled_nifs}
  make_cache=${ELIXIR_MAKE_CACHE_DIR:-$cache/elixir_make}
  host_triple

  # Printed however the run ends, so a failed run still says what it did.
  nifs_files=0 nifs_reused=0 nifs_downloaded=0
  trap nifs_summary EXIT

  found=0
  for checksum in "$project"/deps/*/checksum*.exs; do
    [ -f "$checksum" ] || continue
    dep=$(basename "$(dirname "$checksum")")
    nif_dep "$dep" ||
      die "deps/$dep ships $(basename "$checksum") but is not in this script's table; add its GitHub repo"
    version=$(lock_version "$dep" "$lock")
    [ -n "$version" ] || die "$dep is not a hex dep in $lock"

    mkdir -p "$dir"
    # Lines look like:  "<file>" => "sha256:<hex>",
    entries=$(grep -o "\"[^\"]*-${triple}[-.][^\"]*\" => \"sha256:[0-9a-f]*\"" "$checksum" |
      sed 's/^"\([^"]*\)" => "sha256:\([0-9a-f]*\)"$/\1 \2/')
    [ -n "$entries" ] || die "$checksum lists no artefact for $triple"

    # A here-document, not `echo | while`: a pipeline would run the loop in a
    # subshell and lose the counters.
    while read -r file sha; do
      nifs_files=$((nifs_files + 1))
      dest="$dir/$file"
      if [ -f "$dest" ]; then
        if sha256_ok "$sha" "$dest"; then
          nifs_reused=$((nifs_reused + 1))
          echo "$dep $version: $file already cached"
          continue
        fi
        echo "::warning::fetch-github-release-binaries: cached $dest does not match the sha256 in $checksum; deleting it and downloading again" >&2
        rm -f "$dest"
      fi
      # A download that does not match is tried exactly once more.
      download=1
      while :; do
        fetch "$github/$repo/releases/download/v$version/$file" "$dest"
        if sha256_ok "$sha" "$dest"; then break; fi
        rm -f "$dest"
        [ "$download" -lt 2 ] ||
          die "$file does not match the sha256 in $checksum after $download downloads"
        echo "::warning::fetch-github-release-binaries: downloaded $file does not match the sha256 in $checksum; downloading it once more" >&2
        download=$((download + 1))
      done
      nifs_downloaded=$((nifs_downloaded + 1))
      echo "$dep $version: $file -> $dir"
    done <<EOF
$entries
EOF
    found=$((found + 1))
  done
  echo "precompiled NIF deps handled in $project: $found"
}

cmd_cache_key() {
  host_triple
  for project in "$@"; do
    [ -f "$project/mix.lock" ] || die "no mix.lock at $project/mix.lock"
  done
  pairs=$(
    for project in "$@"; do
      for dep in $nif_deps; do
        grep -q "^ *\"$dep\": " "$project/mix.lock" || continue
        version=$(lock_version "$dep" "$project/mix.lock")
        # An empty version (not a hex dep) stays visible in the key check below.
        echo "$dep-$version"
      done
    done | LC_ALL=C sort -u
  )
  key=nif-tarballs-v1-$arch-$libc
  for pair in $pairs; do
    case $pair in
      *-) die "${pair%-} is not a hex dep in one of the mix.lock files given" ;;
    esac
    key=$key-$pair
  done
  [ -n "$pairs" ] || key=$key-none
  echo "$key"
}

test_hook

case ${1:-} in
  tailwind) [ $# -ge 2 ] || die "usage: $0 tailwind <project_dir> [<config.exs>]"; shift; cmd_tailwind "$@" ;;
  nifs) [ $# -eq 2 ] || die "usage: $0 nifs <project_dir>"; cmd_nifs "$2" ;;
  cache-key) [ $# -ge 2 ] || die "usage: $0 cache-key <project_dir>..."; shift; cmd_cache_key "$@" ;;
  *) die "usage: $0 tailwind <project_dir> [<config.exs>] | nifs <project_dir> | cache-key <project_dir>..." ;;
esac
