#!/usr/bin/env bash
# Checks scripts/xctest-channel-lag.sh against session-log fixtures (task
# 01a27fa2). Each fixture under testdata/xctest-channel-lag/ holds only the
# lines the script reads, cut from a real TabBarUITests session log with
# paths and simulator ids replaced:
#
#   runner-snapshot          run 50229178466 ipad, passing: the runner's own
#                            snapshot came 0.1 s after 'Running tests...'.
#   stalled-runner-snapshot  run 46627671887 ipad, failing: the runner's
#                            snapshot came 46.3 s late and the first PID wait
#                            timed out.
#   no-runner-snapshot       run 50247901526 iphone, passing: testmanagerd
#                            never pushed the runner's snapshot, so
#                            runner_state_lag_s falls back to the app's.
#
# Usage: xctest-channel-lag-test.sh (from any directory). Exit 0 when every
# fixture prints its expected line.

set -u

here=$(cd "$(dirname "$0")" && pwd)
data="$here/testdata/xctest-channel-lag"
failures=0

expect() {
  local got
  got=$("$here/xctest-channel-lag.sh" "$data/$1")
  if [ "$got" = "$2" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    echo "  expected: $2"
    echo "  got:      $got"
    failures=$((failures + 1))
  fi
}

expect runner-snapshot \
  "xctest-channel: runner_state_lag_s=0.1 first_app_pid_lag_s=-0.1 first_pid_wait_timed_out=0 max_app_pid_lag_s=11.1 runner_state_src=runner"
expect stalled-runner-snapshot \
  "xctest-channel: runner_state_lag_s=46.3 first_app_pid_lag_s=117.2 first_pid_wait_timed_out=1 max_app_pid_lag_s=117.2 runner_state_src=runner"
expect no-runner-snapshot \
  "xctest-channel: runner_state_lag_s=-0.2 first_app_pid_lag_s=-0.2 first_pid_wait_timed_out=0 max_app_pid_lag_s=2.1 runner_state_src=app"

empty=$(mktemp -d)
expect_empty=$("$here/xctest-channel-lag.sh" "$empty")
rmdir "$empty"
if [ "$expect_empty" = "xctest-channel: no Session-TabBarUITests log under the diagnostics dir" ]; then
  echo "ok   empty dir"
else
  echo "FAIL empty dir: $expect_empty"
  failures=$((failures + 1))
fi

[ "$failures" -eq 0 ]
