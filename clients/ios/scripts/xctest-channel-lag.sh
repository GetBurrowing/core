#!/usr/bin/env bash
# XCUITest application-state channel lag for the TabBarUITests session
# (task 01a27fa2).
#
# XCUIApplication learns the app's PID only from testmanagerd's pushed
# application-state snapshot. When that push stream stalls at the start of
# the UI runner's session, the first `launch()` times out after a fixed 60 s
# with "Application ... does not have a process ID" although the app is up.
# This prints, per job, how long the stream took to deliver:
#
#   runner_state_lag_s   first `_XCT_applicationDidUpdateState:]` for the
#                        runner (com.kobo-ai.burrow.tabbaruitests...) minus
#                        the runner's 'Running tests...' line.
#   first_app_pid_lag_s  first non-pid-0 `Processing state snapshot
#                        com.kobo-ai.burrow@` minus the first xcodebuild
#                        `Launched app with identifier: com.kobo-ai.burrow
#                        (pid`. Can be slightly negative: the snapshot may be
#                        logged before xcodebuild logs the launch.
#   first_pid_wait_timed_out
#                        1 if the session's first `isProcessIDValid` wait
#                        ended in XCUIAutomation's timed-out failure rather
#                        than `fulfill=YES`, else 0.
#
# A value that cannot be computed (marker absent) prints as `na`.
#
# Usage: xctest-channel-lag.sh <exported-diagnostics-dir>
#   (the output of `xcrun xcresulttool export diagnostics`). One line per
#   Session-TabBarUITests-*.log found, i.e. one per job's xcresult.
#
# The 'Running tests...' line carries a full date and a UTC offset; the
# others carry time of day only. Both are UTC on the CI runner, so only the
# time of day is compared (a midnight crossing is unwrapped).
#
# Prints only the numbers: no paths, hosts or log text.

set -u

if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
  echo "usage: $0 <exported-diagnostics-dir>" >&2
  exit 2
fi

# Time of day (HH:MM:SS.fff) of the first line matching an ERE.
first_time() {
  grep -m1 -E "$1" "$2" | grep -oE '[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+' | head -n 1
}

# b - a in seconds, 1 decimal; `na` when either side is empty.
lag() {
  if [ -z "$1" ] || [ -z "$2" ]; then
    echo na
    return
  fi
  awk -v a="$1" -v b="$2" 'BEGIN {
    split(a, x, ":"); split(b, y, ":")
    d = (y[1] * 3600 + y[2] * 60 + y[3]) - (x[1] * 3600 + x[2] * 60 + x[3])
    if (d < -43200) d += 86400
    if (d > 43200) d -= 86400
    if (d > -0.05 && d < 0.05) d = 0
    printf "%.1f\n", d
  }'
}

found=0
while IFS= read -r session; do
  found=1
  running=$(first_time 'Running tests\.\.\.' "$session")
  runner_state=$(first_time '_XCT_applicationDidUpdateState:\] com\.kobo-ai\.burrow\.tabbaruitests' "$session")
  launched=$(first_time 'Launched app with identifier: com\.kobo-ai\.burrow \(pid' "$session")
  app_snapshot=$(grep -E 'Processing state snapshot com\.kobo-ai\.burrow@' "$session" \
    | grep -vE ' pid: 0 ' | head -n 1 \
    | grep -oE '^[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+')
  if grep -m1 -E "timed out failure with Expect value of 'isProcessIDValid'|'isProcessIDValid'.*fulfill=YES" "$session" \
    | grep -q 'timed out'; then
    timed_out=1
  else
    timed_out=0
  fi
  echo "xctest-channel: runner_state_lag_s=$(lag "$running" "$runner_state")" \
    "first_app_pid_lag_s=$(lag "$launched" "$app_snapshot")" \
    "first_pid_wait_timed_out=$timed_out"
done < <(find "$1" -type f -name 'Session-TabBarUITests-*.log' | sort)

if [ "$found" -eq 0 ]; then
  echo "xctest-channel: no Session-TabBarUITests log under the diagnostics dir"
fi
