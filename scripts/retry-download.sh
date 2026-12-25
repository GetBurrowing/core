#!/bin/sh
# Run one download, and again if it fails: up to 5 tries, 2, 4, 8 and 16 s
# apart (task 01a2accc). For image builds, where one 503 used to end a release.
#
# Usage: retry-download.sh <what> <command> [arg...]
#
# ONLY for commands that download. Never for a test, a build or a checksum:
# check the sum after this, once, so a wrong file fails at once.
# <what> is a plain description and the only thing printed: a command line may
# carry a token. Test hook: RETRY_DOWNLOAD_BACKOFF, the first pause in seconds.
set -eu

[ "$#" -ge 2 ] || { echo "usage: retry-download.sh <what> <command> [arg...]" >&2; exit 2; }
what=$1
shift
tries=5
try=1
pause=${RETRY_DOWNLOAD_BACKOFF:-2}
while :; do
  code=0
  "$@" </dev/null || code=$?
  [ "$code" -ne 0 ] || exit 0
  if [ "$try" -ge "$tries" ]; then
    echo "::error::retry-download: $what failed $tries times (last exit $code)" >&2
    exit "$code"
  fi
  echo "retry-download: $what failed (try $try of $tries, exit $code); trying again in ${pause}s" >&2
  sleep "$pause"
  try=$((try + 1))
  pause=$((pause * 2))
done
