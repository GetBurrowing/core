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
#                        runner (<app id>.tabbaruitests...) minus
#                        the runner's 'Running tests...' line. In about half
#                        of all sessions, on both devices, testmanagerd never
#                        pushes the runner's own snapshot at all (stage 1
#                        backfill: 13 of 25 passing jobs, and run 50247901526
#                        iphone). Then this falls back to first_app_pid_lag_s,
#                        the next state that was due, and
#                        runner_state_src says which one was used.
#   first_app_pid_lag_s  for the first xcodebuild `Launched app with
#                        identifier: <app id> (pid = N)`, the first
#                        `Processing state snapshot <app id>@ ...
#                        pid: N` minus that launch line. Matching on N keeps
#                        an instance started some other way (a URL open)
#                        out of it. Can be slightly negative: the snapshot
#                        may be logged before xcodebuild logs the launch.
#   max_app_pid_lag_s    the same lag, largest over every xcodebuild launch
#                        of <app id> in the session.
#   first_pid_wait_timed_out
#                        1 if the session's first `isProcessIDValid` wait
#                        ended in XCUIAutomation's timed-out failure rather
#                        than `fulfill=YES`, else 0.
#   runner_state_src     `runner` (the runner's snapshot), `app` (fallback,
#                        no runner snapshot in the session) or `none`.
#
# <app id> is read from the UI runner's own launch line, `Launched app with
# identifier: <app id>.tabbaruitests.xctrunner`, so the script names no app. It is matched literally (grep -F, awk
# index), never as a pattern.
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
# Prints only the numbers: no paths, hosts or log text. Fields are appended,
# never reordered, so a grep on a field name keeps working.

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
  app_id=$(grep -m1 -oE 'Launched app with identifier: [^ ]+\.tabbaruitests\.xctrunner \(pid' "$session" \
    | sed -E 's/^Launched app with identifier: //; s/\.tabbaruitests\.xctrunner \(pid$//')
  runner_state=
  if [ -n "$app_id" ]; then
    runner_state=$(grep -m1 -F "_XCT_applicationDidUpdateState:] ${app_id}.tabbaruitests" "$session" \
      | grep -oE '[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]+' | head -n 1)
  fi
  # Per launch: seconds from xcodebuild's launch line to the first snapshot
  # carrying that PID; "first max" (na when there was no launch).
  app_lags=$(awk -v id="$app_id" '
    BEGIN { launch_key = "Launched app with identifier: " id " (pid = "; snap_key = "Processing state snapshot " id "@" }
    function secs(s, a) { split(s, a, ":"); return a[1] * 3600 + a[2] * 60 + a[3] }
    function pid_after(key, p) { p = substr($0, index($0, key) + length(key)); sub(/[^0-9].*/, "", p); return p }
    id != "" && index($0, launch_key) > 0 {
      p = pid_after("(pid = "); if (!(p in launched)) { launched[p] = secs($1); order[++n] = p }
    }
    id != "" && index($0, snap_key) > 0 {
      p = pid_after(" pid: "); if (p != "0" && !(p in seen)) seen[p] = secs($1)
    }
    END {
      if (n == 0) { print "na na"; exit }
      first = "na"; max = "na"
      for (i = 1; i <= n; i++) {
        p = order[i]
        if (!(p in seen)) continue
        d = seen[p] - launched[p]
        if (d < -43200) d += 86400
        if (d > -0.05 && d < 0.05) d = 0
        if (i == 1) first = sprintf("%.1f", d)
        if (max == "na" || d > maxv) { maxv = d; max = sprintf("%.1f", d) }
      }
      print first, max
    }' "$session")
  first_app_lag=${app_lags% *}
  max_app_lag=${app_lags#* }
  if grep -m1 -E "timed out failure with Expect value of 'isProcessIDValid'|'isProcessIDValid'.*fulfill=YES" "$session" \
    | grep -q 'timed out'; then
    timed_out=1
  else
    timed_out=0
  fi
  if [ -n "$runner_state" ]; then
    runner_lag=$(lag "$running" "$runner_state")
    runner_src=runner
  elif [ "$first_app_lag" != na ]; then
    runner_lag=$first_app_lag
    runner_src=app
  else
    runner_lag=na
    runner_src=none
  fi
  echo "xctest-channel: runner_state_lag_s=$runner_lag" \
    "first_app_pid_lag_s=$first_app_lag" \
    "first_pid_wait_timed_out=$timed_out" \
    "max_app_pid_lag_s=$max_app_lag" \
    "runner_state_src=$runner_src"
done < <(find "$1" -type f -name 'Session-TabBarUITests-*.log' | sort)

if [ "$found" -eq 0 ]; then
  echo "xctest-channel: no Session-TabBarUITests log under the diagnostics dir"
fi
