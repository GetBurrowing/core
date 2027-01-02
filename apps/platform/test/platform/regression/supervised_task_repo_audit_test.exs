defmodule Platform.Regression.SupervisedTaskRepoAuditTest do
  @moduledoc """
  Source-scan guard against future re-openings of the 2026-07-03
  DBConnection.OwnershipError cascade (task 019f3440).

  Two orthogonal assertions:

    1. **Task-Supervisor rescue audit.** Every module under
       `apps/platform/lib/**/*.ex` that spawns work under
       `Platform.TaskSupervisor` via `Task.Supervisor.async_nolink/2`
       or `Task.Supervisor.start_child/2` must EITHER
         (a) contain a literal `rescue DBConnection.OwnershipError` clause
             — the fix stage 2 applied to the router / summarizer /
             watcher seams — OR
         (b) appear in `@known_safe` below with a comment explaining
             why the sandbox-owner leak cannot propagate through it in
             test env.

       New callers that satisfy neither condition fail this test with
       an actionable message.

       **Necessary, not sufficient** (task 019f9d80 stage 3). A `rescue
       DBConnection.OwnershipError` only covers the `async: true` shape,
       where the spawned child has no sandbox ownership and `Repo`
       raises. It does nothing for the `async: false` shape, where the
       child *inherits* the shared connection and the owner exits first:
       that arrives as a process **exit** (`shutdown:
       %DBConnection.ConnectionError{message: "owner #PID<...> exited"}`)
       which no `rescue` can catch. Widening the clause to `catch :exit`
       would silence a destroyed write, so the second half of the
       guarantee is a lifecycle rule instead — **no child outlives the
       sandbox checkin** — enforced for every shared-mode test by
       `Platform.SandboxHelpers.await_supervised_writes/1`, called from
       `Platform.DataCase`'s `on_exit`. The `StackDeployer` entry in
       `@known_safe` already stated that rule for itself; nothing was
       checking it globally, and `Platform.Audit.HistorianLatencyTest`
       broke it by 10 011 children.

    2. **Start-flag audit.** Every `maybe_add_*/1` gate in
       `Platform.Application.start/2` that reads an
       `Application.get_env(:platform, :start_*_..., true)` flag must
       resolve to `false` in the test environment. If a future PR adds
       a new `maybe_add_new_thing/1` without also flipping the flag off
       in `config/test.exs`, the singleton boots for real under the
       DataCase sandbox and can raise `DBConnection.OwnershipError`
       from an unallowed process — recreating the CI cascade shape.

  Both audits are cheap (pure `File.read!` + regex, no DB, no PubSub)
  and run in the default `mix test` set — no `@moduletag :cascade_repro`.
  They belong to the regression suite (`test/platform/regression/`) so
  they read as a peer of the deterministic-repro test that pins the
  original escape (see `task_supervisor_ownership_leak_test.exs` in
  the same directory).

  Root-cause writeup: `apps/platform/notes/2026-07-06-datacase-cascade-rootcause.md`.
  """

  use ExUnit.Case, async: true

  @lib_root Path.expand("../../../lib/platform", __DIR__)
  @application_ex Path.expand("../../../lib/platform/application.ex", __DIR__)

  # THE single definition of "this line spawns work under a Task
  # supervisor". Used by BOTH the offender scan and the @known_safe rot
  # guard — they must stay identical or the rot guard silently stops
  # verifying the thing it exists to verify. Do not inline a copy.
  #
  # Two widenings landed 2026-07-25 (task 019f9b13-a89d), because this
  # audit SHOULD have caught `lib/platform/tasks/stacks.ex:2288` and did
  # not:
  #
  #   * `[a-z_]*task_supervisor\(\)` — the old alternation only accepted
  #     the exact accessor name `task_supervisor()`, so
  #     `stack_deployer_task_supervisor()` (stacks.ex) slid straight
  #     past and the whole file was invisible to the scan. Any
  #     `<prefix>_task_supervisor()` accessor now matches.
  #
  #   * `(?:Elixir\.)?` — the fix for that bug writes the OTP call as
  #     `Elixir.Task.Supervisor.async_nolink/2` (the module aliases
  #     `Platform.Tasks.Task`, so a bare `Task.` there means the Ecto
  #     schema). Without this the audit would have gone blind again the
  #     moment the bug was fixed. See
  #     `task_alias_shadowing_audit_test.exs` in this directory for the
  #     guard against that shadowing shape itself.
  @task_supervisor_site_regex ~r/(?:Elixir\.)?Task\.Supervisor\.(?:async_nolink|start_child)\(\s*(?:Platform\.TaskSupervisor|[a-z_]*task_supervisor\(\))/

  # THE single definition of "this source contains a rescue clause that
  # protects DBConnection.OwnershipError". Widened 2026-09-27 (task
  # 01a089e5 stage 2) — the previous inline regex,
  # `~r/rescue\s+DBConnection\.OwnershipError\s*->/`, matched ONLY the
  # literal unbound clause head. Two real, correctly-protected shapes
  # read as "no rescue at all" under that regex:
  #
  #   * a BOUND form, `rescue e in DBConnection.OwnershipError -> ...`
  #     (any valid Elixir identifier as the binding);
  #   * a comment or blank line inserted between the `rescue` keyword
  #     and the `DBConnection.OwnershipError ->` clause head (common
  #     when the author leaves a note on WHY the rescue exists).
  #
  # This is a DETECTION fix only — it does not change what counts as
  # "protected" behaviorally, only what SOURCE SYNTAX the audit can
  # recognize as the existing protection. It is deliberately NOT the
  # same as the moduledoc's "Necessary, not sufficient" caveat above
  # (task 019f9d80 stage 3) about the `async: false` shape, where the
  # child inherits the sandbox owner's connection and the owner exiting
  # mid-write arrives as a process EXIT no `rescue` clause can catch —
  # that gap is closed by `Platform.SandboxHelpers.await_supervised_writes/1`
  # via `DataCase`'s `on_exit`, not by this regex, and remains exactly as
  # documented.
  #
  # A regex (rather than a hand-written parser) is enough to express all
  # three accepted shapes cleanly: `(?:\s|#[^\n]*)*` walks across any mix
  # of whitespace/newlines and full-line comments between `rescue` and
  # the clause head, and `(?:[a-zA-Z_]\w*\s+in\s+)?` optionally consumes
  # a single bound identifier immediately before the exception name.
  # Scoped to exactly these named shapes — this is not a general
  # Elixir `rescue`-clause parser and isn't meant to be.
  @rescue_clause_regex ~r/rescue(?:\s|#[^\n]*)*(?:[a-zA-Z_]\w*\s+in\s+)?DBConnection\.OwnershipError\s*->/

  # Modules that call `Task.Supervisor.(async_nolink|start_child)` under
  # `Platform.TaskSupervisor` but do NOT need a `rescue
  # DBConnection.OwnershipError` clause. Each entry MUST cite the reason
  # the sandbox-owner leak cannot ride this path in test env — either
  # the spawn branch is gated off by a test-env flag, or the spawned
  # body does not touch `Repo`.
  @known_safe [
    # `Platform.Memory.ingest_async/1` (memory.ex:82) spawns an HTTP
    # POST to the external memory service — the spawned body calls
    # `provider().ingest/2` (Noop / Mem0 / etc.), not `Repo.*`. In test
    # env `Platform.Memory.Providers.Noop` is the default, so there is
    # nothing to leak.
    "lib/platform/memory.ex",

    # `Platform.Chat.add_message_attention/4` hands routing to an unlinked
    # `Platform.TaskSupervisor` worker. Every post-commit step, worker
    # included, runs inside `attention_side_effect/4`, whose generic
    # `rescue`/`catch` routes every exception (OwnershipError included)
    # through `log_attention_failure/6`, so the leak cannot propagate.
    # Pinned by the "ownership failure" test in
    # `test/platform/chat/message_attention_test.exs`.
    "lib/platform/chat.ex",

    # `Platform.Federation.Peers.MentionListSync` (task 01a2b37e) spawns one
    # `async_nolink` send per peer. The GenServer that spawns them answers
    # `:ignore` when federation is off, as it is in the test env, so no
    # ambient instance exists. `Peers.MentionListTest` starts its own with
    # `start_supervised!/1` under `async: false` (shared sandbox). The spawned
    # body only reads; a crash of it reaches the server as a `:DOWN` message
    # and becomes the error value `:task_died`.
    "lib/platform/federation/peers/mention_list_sync.ex",

    # `Platform.SpaceGoals.Scheduler` (task 01a2cdeb-95e6) sends each goal
    # check-in from its own `start_child`. `:start_space_goal_scheduler` is
    # false in the test env, so no ambient instance exists;
    # `SpaceGoals.CheckInsTest` starts its own under `async: false` (shared
    # sandbox). Its spawned body also rescues every exception.
    "lib/platform/space_goals/scheduler.ex",

    # `Platform.Chat.Canvas.Server.persist_async/5` (canvas/server.ex:398)
    # is gated on `Application.get_env(:platform, :canvas_persist_sync,
    # false)`. In `config/test.exs` this is set to `true`, so the
    # `Task.Supervisor.start_child` branch NEVER FIRES in test env —
    # persistence runs synchronously under the sandbox owner. Production
    # takes the async branch but production doesn't have the sandbox
    # constraint. The synchronous test-mode branch is the reason this
    # is safe; if `canvas_persist_sync` ever flips to `false` in test,
    # this exemption must be revisited.
    "lib/platform/chat/canvas/server.ex",

    # `Platform.Tasks.StackDeployer.*` has four call sites (lines 177,
    # 215, 244, 584). All four are guarded by
    # `if async?() do ... else <sync-fallback> end` where `async?/0`
    # reads `Keyword.get(config(), :async, true)`. In `config/test.exs`
    # (line 108–110) `:async` is set to `false`, so every branch takes
    # the synchronous body and NO `Task.Supervisor` spawn happens in
    # test env. Production takes the async branch but production
    # doesn't use the sandbox.
    #
    # EXCEPTION (2026-07-25, task 019f9b13-a89d stage 3): that "every
    # branch takes the synchronous body" claim is no longer globally
    # true. The describe block `"dispatch_stack_deploy/1 — async: true
    # branch (regression: Task alias shadowing)"` in
    # test/platform/tasks/stacks_test.exs flips `:async` to `true` via
    # `Application.put_env` in its setup (restored by `on_exit`), so
    # real `Task.Supervisor` children DO spawn for the duration of those
    # three tests. They are safe by construction, not by config: the
    # test file is `async: false` under DataCase shared sandbox mode, and
    # each test monitors the spawned child and awaits its `:DOWN` before
    # returning, so no child outlives the sandbox checkin. Any FUTURE
    # test that flips `:async` to `true` must do the same, or this
    # exemption stops holding.
    #
    # As of task 019f9d80 stage 3 that "must do the same" is no longer
    # left to each author: `Platform.DataCase`'s `on_exit` drains
    # `Platform.TaskSupervisor` for every shared-mode test
    # (`Platform.SandboxHelpers.await_supervised_writes/1`). The
    # per-test `:DOWN` await above is still the clearer expression of
    # intent and stays; the drain is the backstop for the case nobody
    # wrote one.
    "lib/platform/tasks/stack_deployer.ex",

    # `Platform.Meetings.SummarizerSweeper` (lines 290, 358) uses
    # `Task.Supervisor.(start_child|async_nolink)` for periodic sweep
    # bodies. The sweeper itself is gated on
    # `:start_summarizer_sweeper` (false in test env, verified by the
    # start-flag audit below), so no ticks fire in the shared test
    # BEAM. Individual sweeper tests start a per-case instance under
    # DataCase's `supervised_with_repo` allow-list (data_case.ex) and
    # explicitly `Sandbox.allow/3` the spawned children — the
    # sweeper-test suite is the only place the Task.Supervisor branch
    # runs, and it does so under sandbox ownership.
    "lib/platform/meetings/summarizer_sweeper.ex",

    # `Platform.Security.Sweeper` (task 019f3e8e-4406 stage 2, ADR-0043)
    # uses `Task.Supervisor.async_nolink/2` to isolate scanner-body
    # crashes. The sweeper is gated on `:start_security_sweeper` (false
    # in test env, verified by the start-flag audit below), so no ticks
    # fire in the shared test BEAM. Sweeper tests start a per-case
    # instance under DataCase's `supervised_with_repo` allow-list and
    # use stub scanner modules that only send a message back to the
    # test PID (no Repo calls in the spawned body). Stage 3+ real
    # scanner bodies DO touch Repo (via `FindingFiler → Tasks`), so
    # this exemption must be revisited when those land — either the
    # scanner call sites wrap in `rescue DBConnection.OwnershipError`
    # or the test-injection seam swaps in a stub.
    "lib/platform/security/sweeper.ex",

    # `Platform.Plugins.ChangeAnnouncer.announce/3` (task 01a2445a stage 4;
    # moved out of `Platform.Plugins.Tools` by task 01a2450d stage 2)
    # gives the cluster's peers who changed a plugin, then broadcasts
    # `{:plugin_changed, name, :changed_by}`. The spawned body makes
    # `:plugins_peer_rpc` calls (`:erpc` in production, where the peer's
    # loader sets an in-memory status in its own process on its own node)
    # and one PubSub broadcast; it never calls `Repo`. In test env the rpc
    # stand-ins only send messages or call a registry-scoped loader whose
    # `put_status_local` writes no row. Its own `rescue`/`catch` logs and
    # drops every failure. Exercised by the "who changed it" cases in
    # test/platform/plugins/tools_test.exs (async: false, drained by
    # DataCase's `await_supervised_writes/1`). The entry is narrowed to the
    # module that holds only this spawn, and
    # test/platform/plugins/change_announcer_source_test.exs keeps `Repo`
    # out of it, since this audit is path-based and never reads for `Repo`.
    "lib/platform/plugins/change_announcer.ex"
  ]

  # Explicit list of `:start_*` flags the Platform.Application boot
  # gates read (as of 2026-07-07 / d9307abf). The application.ex
  # traversal below programmatically extracts the flags in-use and
  # asserts this list matches — a future PR that adds a new
  # `maybe_add_*` gate MUST either extend this list AND flip the flag
  # off in `config/test.exs` OR fail the audit. This is the belt half of
  # the belt-and-braces pair; the braces half is the runtime
  # `Application.get_env` assertion further down.
  @expected_disabled_flags [
    :start_support_access_sweeper,
    # Task 01a25b38 stage 2 — plugin scheduled jobs ticker. Touches Repo on
    # every tick; tests start their own tickers with `tick_ms: :manual`.
    :start_plugin_jobs,
    :start_instruction_pack_poller,
    # Task 01a2522c — module application watch. No Repo; tests start their
    # own instance with explicit apps.
    :start_module_app_watch,
    :start_calendar_refresh,
    :start_attention_router,
    :start_system_event_scheduler,
    :start_responsibilities_registry,
    :start_responsibility_router,
    :start_space_goal_scheduler,
    :start_cutover_monitor,
    :start_wiki_indexer,
    :start_meeting_historian_handler,
    :start_meeting_notifier,
    :start_meeting_intent_classifier,
    :start_meeting_intent_dispatcher,
    :start_summarizer_sweeper,
    :start_stall_registry,
    # Task 019fe1b6 — lifecycle hook step registry (ADR-0046). Pure
    # in-memory, never touches Repo, but tests start per-case instances
    # so registered steps cannot leak between cases.
    :start_lifecycle_step_registry,
    :start_security_sweeper,
    :start_space_purger,
    # Task 01a0d415 stage 3 — the Experiments MailSubscriber. Subscribes to
    # "mail:inbound" and reconciles unsignalled inbound rows at start, both of
    # which touch Repo from its own process and Task children. Tests
    # start_supervised/1 it inside their sandbox.
    :start_experiments_mail_subscriber,
    # Task 01a1f426 stage 3 — the mail triage Subscriber. Same shape as the
    # Experiments one: subscribes to "mail:inbound" and reconciles at start.
    :start_mail_triage_subscriber,
    :start_usage_batcher,
    # Task 01a28f20 stage 1 — one-shot boot Task that logs the feedback
    # installation label. Reads the install_sharing row (and may seed it), so
    # it must not run outside a sandbox at suite boot.
    :start_feedback_installation_label_log,
    # Task 01a07402 stage 3 — the canvas body search backfill's boot-time
    # one-shot. A `Task`, not a ticker, but the same hazard: left on it would
    # run `CanvasSearchBackfill.run/1` from its own process at suite boot,
    # touching Repo outside every sandbox and writing `chat_canvas_search`
    # rows for fixture canvases the suite is about to roll back — including
    # in the tests that assert an index row is ABSENT. Tests call `run/1`
    # directly inside the DataCase sandbox.
    :start_canvas_search_backfill,
    # Task 01a10a44 stage 1 — the Burrow Docs seed's boot-time one-shot.
    # Same hazard as the canvas backfill: left on it would write
    # `burrow/page/*` rows from its own process at suite boot, outside every
    # sandbox. Tests call `Platform.Org.BurrowDocs.sync/0` directly.
    :start_burrow_docs_seed,
    # Task 01a10322 stage 6: `Platform.Chat.DefaultSpace.run_at_boot/0` inserts
    # "#general" on an install with no channel, from its own process at boot.
    # Tests call `DefaultSpace.ensure/0` inside the sandbox instead.
    :start_default_space_seed,
    # Task 01a22de1 stage 2: `CohostProfiles.import_from_env/0` may insert the
    # install's cohost profile from its own process at boot. Tests call it
    # inside the sandbox instead.
    :start_cohost_profile_import,
    # Task 01a1e65e stage 2: `EmailLoginCodeBoot.run_at_boot/0` reads and
    # writes `install_boot_markers` from its own process at boot. Tests call
    # `run_at_boot/1` inside the sandbox instead.
    :start_pocket_id_email_login_code,
    # Task 019f4eaa — container retention purger. Sibling of
    # :start_space_purger (which is channel-specific by contract); this one
    # hard-deletes deletion-scheduled projects and the cascade-hidden
    # children of deletion-scheduled orgs once the retention window elapses.
    :start_container_purger,
    # Task 019f7cb0 stage 3 — file retention purger. Hard-deletes
    # soft-deleted platform_files (bytes + row) once the 30-day restore
    # window elapses. Tests call `Platform.Files.Purger.sweep/1` directly.
    :start_file_purger,
    # Task 01a2b09a: repeats sign-in identity deletions every ten minutes.
    # Tests call `IdentityDeletion.retry_pending/0` directly.
    :start_identity_deletion_sweeper,
    # Task 01a1316b-4e46 stage 1 — prototype version retention. Same shape as
    # the file purger. Tests call `Platform.Prototypes.Purger.sweep/1` directly.
    :start_prototype_purger,
    # task 01a13867 stage 1: hourly hard-delete of expired memory_insights.
    :start_insight_purger,
    # task 01a1b6a1 stage 2: daily prune of habit_signals past retention.
    :start_habits_pruner,
    # task 01a1b8a5 stage 5: daily prune of expired calendar_drafts.
    :start_calendar_draft_pruner,
    # task 01a13867 stage 3: daily insight briefing delivery. Tests call
    # `Platform.Memory.Insights.Disseminator.run/1` directly.
    :start_insight_disseminator,
    # Task 019fb978 stage 2 — the declarative TaskRouter watcher. This entry
    # is the audit test working exactly as designed: adding the gate to
    # application.ex failed this assertion on the first full-suite run, which
    # is what forced the flag to be registered here rather than left
    # defaulting to `true` in some future environment.
    #
    # The measurement behind it: as an ungated singleton it raised 145 of the
    # 212 sandbox-ownership violations in a full-suite run (68%), by
    # servicing `tasks:board` broadcasts on connections owned by tests that
    # had already finished. The 2026-07-03 cascade this list guards against
    # is the same shape — see the rationale below and
    # notes/2026-07-31-execution-flake-localization.md.
    #
    # Tests that need a live watcher `start_supervised!/1` their own.
    :start_task_router_watcher,
    # Task 019fa63a stage 6 — polls `gh pr list` for merges in repositories
    # that have no webhook installed, so their per-repo `pr_merged` gate can
    # be passed on an observed merge instead of hanging forever. Tests call
    # `Platform.Tasks.DeployMergeReconciler.sweep/1` directly with a stub
    # runner; left running it would both hit Repo outside the sandbox and
    # shell out to `gh` from a test process.
    :start_deploy_merge_reconciler,
    # Task 01a0008c stage 3 — `Platform.Files.CatalogEmitter`. This entry is
    # the audit test working as designed a second time: adding the gate to
    # application.ex failed this assertion on the first full-suite run.
    #
    # It is precisely the singleton shape this list guards against. The
    # emitter subscribes to `[:platform, :files, :ingested, :stop]` for the
    # whole VM and then runs `Files.list_catalogable_files/2` from its own
    # process, which owns no sandbox connection — so a globally-booted
    # instance would turn every existing ingest test into an ownership
    # violation, and would additionally try to spend provider money on
    # fixture rows. `Platform.Files.CatalogEmitterTest` starts its own
    # named instance with `start_supervised!/1`; each instance attaches its
    # own handler in `init/1` and detaches it in `terminate/2`.
    :start_catalog_emitter,

    # CandidateSweeper (task 01a03fba stage 3): a one-second tick that
    # claims due `meeting_candidates` rows and mints a task or a canvas
    # for each. An ambient instance under DataCase would fire other
    # suites' candidates from outside their sandbox, so it is off in
    # test and the countdown suites either call `sweep/1` directly (the
    # timing assertions need an injectable `now`) or start their own
    # named instance with `start_supervised!/1`.
    :start_candidate_sweeper,

    # Task 01a1e670 stage 2 — the feedback IntakeSweeper claims pending
    # intake records from its own process. Tests call
    # `Intake.retry_pending/1` directly or start their own named instance.
    :start_feedback_intake_sweeper,

    # Task 01a24683 stage 1 — the updates HoldWatcher writes update_holds
    # from its own process. Tests call `HoldWatcher.sweep/1` directly.
    :start_update_hold_watcher,

    # Completion retries belong to explicit lifecycle fixtures; the ambient
    # singleton must never query another DataCase sandbox.
    :start_meeting_completion_sweeper
  ]

  # ── Assertion 1: Task-Supervisor rescue audit ─────────────────────

  describe "Task.Supervisor sites under Platform.TaskSupervisor" do
    test "every caller either rescues DBConnection.OwnershipError or is in @known_safe" do
      offenders = scan_task_supervisor_sites()

      assert offenders == [], format_offenders(offenders)
    end

    test "every @known_safe entry actually contains a Task.Supervisor call site" do
      # Guard against @known_safe rotting — an entry with no matching
      # site is dead code that gives false confidence.
      stale =
        Enum.filter(@known_safe, fn relative_path ->
          full = Path.join(@lib_root |> Path.dirname() |> Path.dirname(), relative_path)
          source = File.read!(full)

          not Regex.match?(@task_supervisor_site_regex, source)
        end)

      assert stale == [], """
      @known_safe lists modules that no longer spawn under
      Platform.TaskSupervisor — clean these up so the audit doesn't
      silently drift:

      #{Enum.map_join(stale, "\n", &"  - #{&1}")}
      """
    end
  end

  # ── Anti-vacuity: rescue-clause detection widening ────────────────
  #
  # Task 01a089e5 stage 2. These fixtures are synthetic source strings
  # (never edits to real lib/ files) that pin `rescues_ownership_error?/1`
  # against exactly the shapes the widening was meant to accept — and the
  # one shape it must still reject — so the relaxation is proven to widen
  # accepted SYNTAX without widening what counts as protected BEHAVIOR.
  describe "rescues_ownership_error?/1 (fixture-based, anti-vacuity)" do
    test "PASSES a bound rescue form (`e in DBConnection.OwnershipError ->`)" do
      source = """
      defmodule Fixture.BoundRescue do
        def spawn_it do
          Task.Supervisor.async_nolink(Platform.TaskSupervisor, fn ->
            try do
              Repo.get(User, 1)
            rescue
              e in DBConnection.OwnershipError -> {:error, e}
            end
          end)
        end
      end
      """

      assert rescues_ownership_error?(source)
    end

    test "PASSES an unbound form with a comment between `rescue` and the clause head" do
      source = """
      defmodule Fixture.CommentedRescue do
        def spawn_it do
          Task.Supervisor.async_nolink(Platform.TaskSupervisor, fn ->
            try do
              Repo.get(User, 1)
            rescue
              # sandbox owner may have already checked its connection back
              # in by the time this child runs — expected under async: true.
              DBConnection.OwnershipError -> :ok
            end
          end)
        end
      end
      """

      assert rescues_ownership_error?(source)
    end

    test "FAILS a Task.Supervisor site with genuinely no rescue clause at all" do
      source = """
      defmodule Fixture.NoRescue do
        def spawn_it do
          Task.Supervisor.async_nolink(Platform.TaskSupervisor, fn ->
            Repo.get(User, 1)
          end)
        end
      end
      """

      refute rescues_ownership_error?(source)
    end
  end

  # ── Assertion 2: Start-flag audit ─────────────────────────────────

  describe "Platform.Application maybe_add_* start flags" do
    test "every :start_* flag application.ex reads is false in test env" do
      flags = discover_start_flags(File.read!(@application_ex))

      # Cross-check the discovered set against @expected_disabled_flags
      # — anything new must be added to both this list AND config/test.exs.
      new_flags = flags -- @expected_disabled_flags
      removed_flags = @expected_disabled_flags -- flags

      assert new_flags == [], """
      Platform.Application added new maybe_add_* gates without updating
      the audit test. Add the new flag(s) to
      @expected_disabled_flags in
      test/platform/regression/supervised_task_repo_audit_test.exs AND
      set them to `false` in config/test.exs:

      #{Enum.map_join(new_flags, "\n", &"  - #{&1}")}

      Rationale: a maybe_add_* gate that defaults to `true` will boot a
      real singleton under the DataCase sandbox — if that singleton
      touches Repo from an unallowed process it recreates the
      2026-07-03 cascade. See
      apps/platform/notes/2026-07-06-datacase-cascade-rootcause.md.
      """

      assert removed_flags == [], """
      @expected_disabled_flags references flags no longer read by
      Platform.Application. Remove these stale entries:

      #{Enum.map_join(removed_flags, "\n", &"  - #{&1}")}
      """

      # Runtime assertion: each flag reads as `false` in test env.
      # Belt-and-braces alongside the config/test.exs static scan above.
      not_disabled =
        Enum.reject(flags, fn flag ->
          Application.get_env(:platform, flag) == false
        end)

      assert not_disabled == [], """
      One or more :start_* flags did not resolve to `false` in the test
      environment. Every maybe_add_* gate MUST be explicitly disabled
      in config/test.exs so tests start per-case instances under
      DataCase sandbox ownership (see other flags for the pattern).
      Un-disabled flags:

      #{Enum.map_join(not_disabled, "\n", fn flag -> "  - #{flag} = #{inspect(Application.get_env(:platform, flag))}" end)}
      """
    end

    test "config/test.exs contains a `false` literal for every expected flag" do
      # Guards against runtime patching that flips a flag mid-test and
      # forgets to restore it — the on-disk config is the ground truth.
      test_config = File.read!(Path.expand("../../../config/test.exs", __DIR__))

      missing =
        Enum.filter(@expected_disabled_flags, fn flag ->
          not Regex.match?(
            ~r/config\s+:platform\s*,\s*:#{flag}\s*,\s*false\b/,
            test_config
          )
        end)

      assert missing == [], """
      config/test.exs is missing `config :platform, :<flag>, false`
      lines for the following flags:

      #{Enum.map_join(missing, "\n", &"  - #{&1}")}

      Every maybe_add_* gate must be explicitly disabled in test env.
      """
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────

  # Walks `apps/platform/lib/**/*.ex`, finds every file that calls
  # `Task.Supervisor.(async_nolink|start_child)` targeting
  # `Platform.TaskSupervisor` (or the `task_supervisor()` accessor used
  # by `Platform.Tasks.StackDeployer`), and returns a list of
  # `{relative_path, line_numbers}` for any file that lacks a `rescue
  # DBConnection.OwnershipError` clause AND is not in `@known_safe`.
  defp scan_task_supervisor_sites do
    lib_dir = @lib_root |> Path.dirname() |> Path.dirname()

    Path.wildcard(Path.join(@lib_root, "**/*.ex"))
    |> Enum.reduce([], fn absolute_path, acc ->
      source = File.read!(absolute_path)

      site_lines =
        source
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.filter(fn {line, _idx} -> Regex.match?(@task_supervisor_site_regex, line) end)
        |> Enum.map(fn {_line, idx} -> idx end)

      relative_path = Path.relative_to(absolute_path, lib_dir)

      cond do
        site_lines == [] ->
          acc

        relative_path in @known_safe ->
          acc

        # Match the literal clause head `DBConnection.OwnershipError ->`
        # rather than the bare token so a docstring / comment mention
        # or a bindings-only reference doesn't satisfy the audit. The
        # `->` on the same clause head is the load-bearing bit. See
        # `@rescue_clause_regex` above for the accepted shapes (unbound,
        # bound, comment-interposed).
        rescues_ownership_error?(source) ->
          acc

        true ->
          [{relative_path, site_lines} | acc]
      end
    end)
    |> Enum.sort()
  end

  defp format_offenders(offenders) do
    body =
      Enum.map_join(offenders, "\n\n", fn {path, lines} ->
        line_list = Enum.map_join(lines, ", ", &Integer.to_string/1)
        "  #{path} — line(s) #{line_list}"
      end)

    """
    The following module(s) spawn work under Platform.TaskSupervisor
    but do NOT contain `rescue DBConnection.OwnershipError` and are not
    listed in @known_safe. In an `async: true` test the sandbox is in
    MANUAL mode (`data_case.ex` calls `Sandbox.start_owner!(Repo, shared:
    not tags[:async])`), the spawned Task-Supervised child is not in the
    DataCase sandbox owner chain, and any Repo call inside the spawn body
    raises DBConnection.OwnershipError — the exact shape that caused the
    2026-07-03 CI cascade.

    Under `async: false` the sandbox is SHARED and the child INHERITS the
    owner's connection, so no OwnershipError arises; the failure there is
    the owner exiting mid-write, which arrives as a process exit and which
    `Platform.SandboxHelpers.await_supervised_writes/1` handles instead.
    The earlier version of this message stated the manual-mode claim
    unconditionally, which is false for every `async: false` file — see
    the moduledoc's "Necessary, not sufficient" note (task 019f9d80
    stage 3) and the prose guard in
    boot_telemetry_handler_detach_audit_test.exs (stage 4).

    Fix ONE of:

      (a) Wrap the Repo-touching path in `try/rescue
          DBConnection.OwnershipError -> ...` inside the spawned body.
          Follow the pattern in
          apps/platform/lib/platform/responsibilities/router.ex
          (`safe_assignee_for/1`, `fire_trigger/3`) or
          apps/platform/lib/platform/meetings/summarizer.ex
          (`safe_fail_transcript/2`).

      (b) If the spawn path is unreachable in test env (config-gated
          off / sync-fallback), add the module to `@known_safe` in
          this file with a comment explaining why the sandbox-owner
          leak cannot ride the path.

    Root cause writeup:
      apps/platform/notes/2026-07-06-datacase-cascade-rootcause.md

    Offending sites:

    #{body}
    """
  end

  # Returns true when `source` contains a rescue clause protecting
  # DBConnection.OwnershipError in one of the shapes described at
  # `@rescue_clause_regex` above. Extracted to a named predicate so
  # fixture-based tests can exercise the matching logic directly against
  # synthetic source strings without touching real lib/ files.
  defp rescues_ownership_error?(source) do
    Regex.match?(@rescue_clause_regex, source)
  end

  # Parses `Platform.Application`'s source for every
  # `Application.get_env(:platform, :start_XXX, ...)` call, and every
  # `flag.(:platform, :start_XXX, ...)` call inside a `maybe_add_*`
  # function body (task 01a155a6: `children/2` reads its gates through the
  # `flag` it is given, which is `Application.get_env/3` at boot). Returns
  # the discovered atoms as a sorted list.
  defp discover_start_flags(source) do
    ~r/(?:Application\.get_env|flag\.)\(\s*:platform\s*,\s*:(start_[a-z_]+)\s*,/
    |> Regex.scan(source, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&String.to_atom/1)
    |> Enum.uniq()
    |> Enum.sort()
  end
end
