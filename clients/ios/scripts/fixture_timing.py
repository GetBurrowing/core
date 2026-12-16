#!/usr/bin/env python3
"""Tabulate the timing of the injected-failure fixture tests (task 01a27c51).

Reads the iphone artifact of an iOS-workflow run (`ios-out`: app-tests.log
and webload.log) and prints one row per `testInjected*` test case, in seconds
from the test's start:

  W        the wait starts: the first predicate check after launch() returns
  vDA1     the original view's viewDidAppear
  gap1     vDA1 until that view's first didStartProvisional
  rec      `recovery replacing Capacitor shell` (the recreated bridge)
  gap2     the recreated view's viewDidAppear until its didStartProvisional
  fin      `recovery recovered pages`
  shown    the first `plugin: tabBarState` check (the fixture rendered)
  log_wait shown - W, from the log stamps above
  log_mrg  timeout - log_wait
  shown_s  the test's own measurement, from its `fixture-launch:` line:
           seconds from launch() returning to the fixture shown, on a
           monotonic clock (-1 when it never rendered)
  timeout_s  the window from the same line
  margin   timeout_s - shown_s: how much of the wait was left

`margin` is the authoritative column: it is computed from the numbers the
test printed, so it matches every run's `fixture-launch:` line. `log_wait`
measures a different interval. It starts at the first predicate check, not
when launch() returns, and stops at the first `plugin: tabBarState` check.
In the recreated-bridge test that check comes BEFORE the predicate has also
seen the `recreated: 1` marker and a hittable tab bar, and the predicate
expectation is only re-evaluated about once a second. So there `log_wait`
reads shorter than `shown_s` (9.6 vs 11.2 s in run 49789170168); in the
single-launch tests the two agree to within 0.1 s. `log_wait` is kept
because it is the clock of the pre-fix table and runs older than `shown_s`
only have it. `margin` is `-` when the line has no `shown_s` (older runs)
or reports -1 (never rendered).

A cell is `-` when the event is not in the test's window (for example rec
and gap2 in a test that does not recreate, or shown in a red run).

The timeout of a test is, in order: a `--timeout TEST=SECONDS` flag, the
`timeout_s=` field of the test's `fixture-launch:` line, then `--default`
(20 s). Stdlib only; run with `python3 -I`:

  python3 -I clients/ios/scripts/fixture_timing.py [LABEL=]DIR [[LABEL=]DIR ...]

A directory's run label is its basename unless LABEL= is given.
"""

import argparse
import datetime
import os
import re
import sys

STAMP = "%Y-%m-%d %H:%M:%S.%f"
STARTED = re.compile(r"^Test Case '-\[\S+ (testInjected\w*)\]' started\.")
FINISHED = re.compile(
    r"^Test Case '-\[\S+ (\w+)\]' (passed|failed) \(([\d.]+) seconds\)"
)
START_AT = re.compile(r"Start Test at (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)")
STEP = re.compile(r"^\s+t =\s+([\d.]+)s\s+(.*)$")
WAIT = re.compile(r"^(Waiting [\d.]+s for |Checking existence of )")
TIMEOUT_FIELD = re.compile(r"\btimeout_s=([\d.]+)")
SHOWN_FIELD = re.compile(r"\bshown_s=(-?[\d.]+)")
COLUMNS = (
    "run",
    "test",
    "res",
    "W",
    "vDA1",
    "gap1",
    "rec",
    "gap2",
    "fin",
    "shown",
    "log_wait",
    "log_mrg",
    "shown_s",
    "timeout_s",
    "margin",
)


def stamp(text):
    try:
        return datetime.datetime.strptime(text[:23], STAMP)
    except ValueError:
        return None


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as handle:
        return handle.read().splitlines()


def test_cases(lines):
    """Yields (test, start, end, passed, steps, fixture_line) per testInjected case."""
    i = 0
    while i < len(lines):
        started = STARTED.match(lines[i])
        if not started:
            i += 1
            continue
        test = started.group(1)
        start = None
        steps = []
        fixture_line = None
        j = i + 1
        finished = None
        while j < len(lines):
            line = lines[j]
            finished = FINISHED.match(line)
            if finished and finished.group(1) == test:
                break
            finished = None
            if STARTED.match(line):
                break
            if start is None:
                found = START_AT.search(line)
                if found:
                    start = stamp(found.group(1))
            step = STEP.match(line)
            if step:
                steps.append((float(step.group(1)), step.group(2).strip()))
            if line.startswith("fixture-launch:"):
                fixture_line = line
            j += 1
        if start is not None and finished:
            end = start + datetime.timedelta(seconds=float(finished.group(3)))
            yield test, start, end, finished.group(2) == "passed", steps, fixture_line
        i = j + 1 if finished else j


def wait_start(steps):
    """The first predicate check after the app's launch step."""
    launched = False
    for t, text in steps:
        if text.startswith("Launch "):
            launched = True
        elif launched and WAIT.match(text):
            return t
    return None


def shown_at(steps):
    return next((t for t, text in steps if '"plugin: tabBarState' in text), None)


def webload_events(lines, start, end):
    events = []
    for line in lines:
        moment = stamp(line)
        if moment is not None and start <= moment <= end:
            events.append(((moment - start).total_seconds(), line))
    return events


def first(events, needle, after=None):
    return next(
        (t for t, line in events if needle in line and (after is None or t > after)),
        None,
    )


def gap(a, b):
    return b - a if a is not None and b is not None else None


def rows(label, directory, timeouts, default):
    tests = read_lines(os.path.join(directory, "app-tests.log"))
    webload = read_lines(os.path.join(directory, "webload.log"))
    for test, start, end, passed, steps, fixture_line in test_cases(tests):
        events = webload_events(webload, start, end)
        vda1 = first(events, "viewDidAppear")
        prov1 = (
            first(events, "didStartProvisional", after=vda1)
            if vda1 is not None
            else None
        )
        rec = first(events, "replacing Capacitor shell")
        vda2 = first(events, "viewDidAppear", after=rec) if rec is not None else None
        prov2 = (
            first(events, "didStartProvisional", after=vda2)
            if vda2 is not None
            else None
        )
        fin = first(events, "recovered pages")
        w = wait_start(steps)
        shown = shown_at(steps)
        line_timeout = line_shown = None
        if fixture_line:
            field = TIMEOUT_FIELD.search(fixture_line)
            line_timeout = float(field.group(1)) if field else None
            field = SHOWN_FIELD.search(fixture_line)
            line_shown = float(field.group(1)) if field else None
        timeout = timeouts.get(test)
        if timeout is None:
            timeout = line_timeout if line_timeout is not None else default
        log_wait = gap(w, shown)
        log_margin = timeout - log_wait if log_wait is not None else None
        margin = None
        if line_shown is not None and line_shown >= 0:
            margin = (
                line_timeout if line_timeout is not None else timeout
            ) - line_shown
        yield {
            "run": label,
            "test": test,
            "res": "PASS" if passed else "FAIL",
            "W": w,
            "vDA1": vda1,
            "gap1": gap(vda1, prov1),
            "rec": rec,
            "gap2": gap(vda2, prov2),
            "fin": fin,
            "shown": shown,
            "log_wait": log_wait,
            "log_mrg": log_margin,
            "shown_s": line_shown,
            "timeout_s": line_timeout,
            "margin": margin,
        }


def cell(value):
    if value is None:
        return "-"
    if isinstance(value, float):
        return "%.1f" % value
    return str(value)


def parse_timeouts(values):
    timeouts = {}
    for value in values:
        test, sep, seconds = value.partition("=")
        if not sep:
            raise SystemExit("--timeout takes TEST=SECONDS, got %r" % value)
        timeouts[test] = float(seconds)
    return timeouts


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument(
        "dirs",
        nargs="+",
        metavar="[LABEL=]DIR",
        help="artifact directory holding app-tests.log and webload.log",
    )
    parser.add_argument(
        "--timeout",
        action="append",
        default=[],
        metavar="TEST=SECONDS",
        help="the shown timeout of one test, e.g. testInjectedDoubleCommitHangRecreatesBridge=45",
    )
    parser.add_argument(
        "--default",
        type=float,
        default=20.0,
        help="timeout for a test with no flag and no timeout_s= (default 20)",
    )
    args = parser.parse_args(argv)
    timeouts = parse_timeouts(args.timeout)

    table = [COLUMNS]
    status = 0
    for arg in args.dirs:
        label, sep, directory = arg.partition("=")
        if not sep:
            directory, label = arg, os.path.basename(os.path.normpath(arg))
        try:
            found = list(rows(label, directory, timeouts, args.default))
        except OSError as error:
            print("%s: %s" % (label, error), file=sys.stderr)
            status = 1
            continue
        if not found:
            print(
                "%s: no testInjected* test case in app-tests.log" % label,
                file=sys.stderr,
            )
            status = 1
        table.extend(tuple(cell(row[c]) for c in COLUMNS) for row in found)

    widths = [max(len(r[i]) for r in table) for i in range(len(COLUMNS))]
    for r in table:
        print(
            "  ".join(
                v.ljust(w) if i < 3 else v.rjust(w)
                for i, (v, w) in enumerate(zip(r, widths))
            ).rstrip()
        )
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
