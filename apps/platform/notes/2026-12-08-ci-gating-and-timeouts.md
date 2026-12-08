# CI gating and job timeouts (task 01a25417)

Written 2026-12-08. Covers three changes to `.github/workflows/ci.yml` and
the tests that pin them, the control runs that prove them, and a
recommendation for branch protection. Nothing here changed branch
protection.

## 1. Job timeouts: the measurement

Every job in `ci.yml` now carries a job-level `timeout-minutes`. Before this
task none did, so GitHub's default of 360 minutes applied.

Source: 60 green CI runs of this workflow, 2026-12-05T23:02Z to
2026-12-08T12:14Z (36 `pull_request`, 24 `push`). Job duration is
`completed_at - started_at` over success-concluded jobs, read from
`GET /repos/GetBurrowing/core/actions/runs/<id>/jobs?filter=all`. `n` counts
job executions; a re-run lists carried-over jobs again, which can
double-count but never changes a maximum.

Rule: at least 2x the slowest green, floor 10 minutes (5 for
`first-run-green`, which takes seconds), every value well under the hang
below.

| job id | check name | n | slowest green (min) | run id | median | limit | limit / slowest |
|---|---|---|---|---|---|---|---|
| test-checks | Test (checks) | 64 | 10.1 | 47958755475 | 8.6 | 25 | 2.48x |
| test-shard | Test (shard N) | 384 | 13.3 | 47979135153 | 8.3 | 30 | 2.26x |
| test | Test | 64 | 0.2 | 47933855369 | - | 10 | 50x |
| first-run-green | first-run-green | 61 | 0.1 | 47991067585 | - | 5 | 50x |
| test-with-play | Test (with Play) | 63 | 9.6 | 47905570576 | 7.0 | 25 | 2.60x |
| test-with-social | Test (with Social) | 64 | 17.6 | 47807030598 | 14.2 | 35 | 1.99x |
| test-with-goals | Test (with Goals) | 63 | 7.8 | 47908133547 | 6.5 | 20 | 2.56x |
| build-and-push | Build and push image (amd64 / arm64) | 49 | 9.2 / 7.1 | 47994928077 | 7.0 / 5.7 | 25 | 2.72x |
| publish-manifest | Publish multi-arch manifest | 24 | 0.5 | 47970906258 | - | 10 | 20x |
| build-and-push-play | Build and push image (play) | 24 | 9.4 | 47927006548 | 7.5 | 25 | 2.66x |
| build-and-push-agent-host | Build and push agent-host image | 26 | 3.7 | 47982397906 | - | 15 | 4.05x |
| agent-host-checks | Agent host (typecheck + unit tests) | 38 | 0.7 | 47908133547 | - | 10 | 14x |
| meeting-voice-agent | Meeting voice agent (pytest) | 64 | 1.5 | 47908084788 | - | 10 | 6.7x |
| installer | Installer (validate + render) | 64 | 2.2 | 47908084788 | - | 10 | 4.5x |
| fetch-script-tests | Fetch script (shellcheck + harness) | 64 | 0.3 | 47958755475 | - | 10 | 33x |

`test-with-social` at 35 is 1.99x its slowest green (2x would be 35.2): a
hair under the 2x rule, kept as measured and planned. It is above 1.5x
the slowest green (26.4), and the slowest green is at or above the p95, so
it also clears the p95 x 1.5 floor set at architecture review. If Social's suite grows, it is the first
limit to re-measure.

The hang this bounds: run 48039868544 attempt 1, `Test (with Play)` started
10:27:24Z and was cancelled by hand at 11:50:39Z (83.3 minutes) in "Compile
the release host and generate its asset inputs"; attempt 2 went green in
5.4 minutes. With a limit of 25 it would have stopped at about 10:52Z.

Why job-level and not step-level: the hang was in one step, but any step can
hang (`deps.get`, a docker push); one job-level bound covers all of them,
and step-level limits would need a per-step measurement this task does not
have.

Pinned by `Platform.CiJobTimeoutsTest`: every job has an integer
`timeout-minutes` in 1..60. It does not pin each number, so a raise from a
fresh measurement needs no test edit. A toolchain-key bump compiles cold and
is the most likely reason a limit trips: raise it with a fresh measurement,
never remove it.

## 2. How to read a timed-out job

A job stopped by its limit carries GitHub's annotation "The job has
exceeded the maximum execution time of 1m0s" (the duration is the job's
limit), followed by "The operation was canceled." In the RED A control below
the job's conclusion, as observed from `gh run view <id> --json jobs`, is
`cancelled`, not `failure`: the overrunning step is cancelled and the later
steps are skipped. The whole run's conclusion was also `cancelled`, even
though another job in it failed on its own work, so read the job list, not
the run's rolled-up conclusion.

Read it as an infrastructure failure: cleared by a fresh run (a new commit,
or a close and reopen), not a red head. A head is red only when a job fails
on its own work inside its limit. If the same job times out on fresh runs
repeatedly, it is not a hang: re-measure and raise the limit.

## 3. The variant jobs and `first-run-green`

The ticket asked to extend `first-run-green` to `Test (with Play)`,
`Test (with Social)` and `Test (with Goals)`, on the premise that a serial
retry in those jobs could turn a first-pass failure green unseen. That
premise was a falsifier hit: none of the three jobs has a serial retry. Each
runs its module's `mix test` once and fails the job on any failure, so a
first-pass failure there is already that job's own red check, and there is
no retry outcome for `first-run-green` to read. The RED A control below
shows it: the Goals failure turned `Test (with Goals)` red with one ExUnit
pass, while `Test` and `first-run-green` stayed green.

So `first-run-green` was not extended. A sentinel wired to a retry that does
not exist gates nothing. Instead `Platform.CiFirstRunGreenTest` pins the
invariant that makes this safe: each variant job's `Run module tests` step
invokes `mix test` exactly once, with no `--failed` and no `||` after it.
Adding a retry fails that test, whose message says to also write a
`retry_fired` output and read it in `first-run-green`.

## 4. Branch protection recommendation

Required contexts on `main`, read at planning and again at the end of this
task (read-only): `Test`, `first-run-green`, `Test (with Play)`,
`Test (with Social)`, strict = false. Re-read at 2026-12-08T14:09Z after
all control runs: unchanged.

Recommendation: add `Test (with Goals)` to the required contexts. It is safe
to require because it always reports on a pull request to `main`: the job
has no job-level `if:`, no `needs` that can skip it, and the workflow's `on:`
triggers have no `paths` or `paths-ignore`. `Platform.CiFirstRunGreenTest`
now pins the first and last of those, because a skipped required check
never reports and would hold every PR pending. No other contexts need
adding: `Test (checks)` and `Test (shard N)` are rolled up into `Test`, and
the build and publish jobs run on pushes only.

This is a repository admin action; nothing in this task changes protection.

## 5. Follow-up (out of scope here)

`test-checks` step "Boot-telemetry-handler cross-file regression (same
BEAM)" runs `mix test $pair || (... && mix test $pair)`: a serial retry that
writes no `retry_fired`, so a retry-green there is invisible to
`first-run-green`. Either drop the retry or wire it into `first-run-green`
the way `Test` is.

## 6. Control runs

Each was a draft PR from a scratch branch against `main`, never marked
ready, auto-merge never armed, closed after its run concluded and its
branch deleted. Pushed one at a time.

| control | PR | head | run id | run conclusion |
|---|---|---|---|---|
| CLEAN | #377 | `bee56505` (task branch head before this notes file) | 48067820008 | success |
| RED A | #378 | `4f5db773` | 48070615238 | cancelled |
| RED B | #379 | `a0f584e0` | 48074514179 | failure |

CLEAN, the task branch head unchanged. Every `pull_request` job concluded
success; the build and publish jobs skipped (they run on pushes only).
Duration against limit, in minutes: Test (with Social) 14.2/35, Test
(shard 2) 11.8/30, Test (shard 4) 9.9/30, Test (shard 6) 8.4/30, Test
(shards 1, 3) 7.3/30, Test (shard 5) 6.8/30, Test (checks) 6.8/25, Test
(with Goals) 7.3/20, Test (with Play) 7.3/25, Installer 1.8/10, Meeting
voice agent 1.4/10, Agent host 0.5/10, Fetch script 0.2/10, Test 0.1/10,
first-run-green 0.1/5. ExUnit does not name passing modules, so the clean
log does not list `Platform.CiJobTimeoutsTest` or the new
`Platform.CiFirstRunGreenTest` block by name; both files are in this head,
and RED B shows them running and failing by name.

RED A, live behaviour. On top of the clean head: a test file in
`apps/goals` with one `assert false` test, and `fetch-script-tests` set to
`timeout-minutes: 1` with a first step `sleep 150`.
- `Fetch script (shellcheck + harness)`: `cancelled`, started 13:29:01Z,
  completed 13:30:16Z (75 s, well short of the 150 s sleep). Annotations:
  "The job has exceeded the maximum execution time of 1m0s" and "The
  operation was canceled." The sleeping step was cancelled and the later
  steps skipped.
- `Test (with Goals)`: `failure` on attempt 1. The `Run module tests` step
  ran `mix test` once: one "Finished in", one "Result: 625/626 passed",
  failing test "scratch control: deliberate first-pass failure", no
  `--failed` pass.
- `Test`: success. `first-run-green`: success. Every other job: success
  (Test (with Social) 17.1/35). Build and publish jobs: skipped.
- Run conclusion: `cancelled`. The cancelled job decides the rolled-up
  conclusion even though another job failed on its own work.

RED B, drift alarms. On top of the clean head: the Goals `Run module
tests` line became `mix test 2>&1 | tee "$log" || mix test --failed 2>&1 |
tee -a "$log"`, and `timeout-minutes` was deleted from `installer`.
- `Test (shard 1)`: failure on `Platform.CiFirstRunGreenTest` "the variant
  jobs have no serial retry test-with-goals runs its module tests exactly
  once": the step invokes `mix test` 2 times. The shard's serial retry did
  not fix it.
- `Test (shard 2)`: failure on `Platform.CiJobTimeoutsTest` "every job in
  ci.yml has an integer timeout-minutes between 1 and 60": job `installer`
  has no `timeout-minutes`. The shard's serial retry did not fix it.
- `Test`: failure. `first-run-green`: skipped (observed; it needs `Test`
  and has no `always()`). `Test (with Goals)`: success, since its suite is
  clean and the added retry never fired. Every other job: success. Build
  and publish jobs: skipped.
- Run conclusion: failure.

Both drift alarms detonated on their mutation, and the live timeout and
the variant job's red check behaved as section 2 and section 3 describe.
