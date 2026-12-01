defmodule Platform.Orchestration.OwedFixStageCatchUpTriggerTest do
  @moduledoc """
  Task 01a19f54 stage 3: a fix stage that is OWED but was never opened is
  caught up when the task leaves `blocked`, when a person releases a
  `needs_human` hold, and once when the watcher boots.

  ## What was broken

  Stage 1 opens the fix stage when a behavioural gate FAILS, and holds on
  purpose while the block was raised by a person or a `needs_human` hold is
  open. When that task later left `blocked`, nothing opened the stage: a
  router only starts a stage that is already pending. Rows stranded before
  stage 1 shipped were in the same shape and never saw another event.

  ## Every case is DRIVEN through functions that existed before this stage

  Status moves go through `Tasks.transition_task/3`, `Tasks.apply_task_update/3`
  and `Tasks.drop_task_to_column/3`; the boot sweep is a watcher boot. No
  case names the module this stage adds, so the cases that describe the
  defect (U1, U2, U4) fail on BEHAVIOUR without the fix.

  ## Nothing-happens cases are paired

  Each case that asserts nothing was opened uses the same fixture as a case
  that DOES open a stage, with one condition changed:

    * U5 = U1 with could-not-evaluate evidence on every case
    * U6 (agent exit) = U1 + an open needs_human hold on the gate
    * U7, U8 (boot) = U4's stranded row with one condition changed
    * U8 (exits) = U1 with the exit going to `backlog` / `cancelled`

  ## What a dispatch is, for counting

  As in `review_failure_settlement_trigger_test.exs`: an `"attention"`
  broadcast on a runtime topic whose prompt carries the fix stage's ack
  instruction, with the dispatch debounce set to zero.
  """

  use Platform.DataCase, async: false

  import Ecto.Query
  import Platform.OwedFixStageFixtures

  alias Platform.Orchestration.{LeaseManager, TaskRouterWatcher}
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{PhaseTransitions, Plan, ReviewFailureSettlement, Stage}

  @b_rounds 6
  @b_callers 4
  @b_window_ms 400

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})

    previous = Application.get_env(:platform, :task_router_dispatch_debounce_ms)
    Application.put_env(:platform, :task_router_dispatch_debounce_ms, 0)

    ctx = context!()
    :ok = PlatformWeb.Endpoint.subscribe("runtime:#{ctx.runtime_id}")

    on_exit(fn ->
      PlatformWeb.Endpoint.unsubscribe("runtime:#{ctx.runtime_id}")

      case previous do
        nil -> Application.delete_env(:platform, :task_router_dispatch_debounce_ms)
        ms -> Application.put_env(:platform, :task_router_dispatch_debounce_ms, ms)
      end
    end)

    ctx
  end

  # ── U1 ─────────────────────────────────────────────────────────────────

  describe "U1: blocked with no cause, gate failed, then an agent moves it to in_progress" do
    test "through Tasks.transition_task/3: one fix stage, one round, running, one dispatch",
         ctx do
      f = ctx |> stranded!() |> track()
      boot_watcher!()
      refute TaskRouterWatcher.router_running?(f.task.id)
      assert_nothing_opened!(f)

      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:agent, ctx.agent.id})
      contents = observe(f)

      assert_fix_stage_opened!(f, contents)

      # The move out of `blocked` is the agent's; the catch-up moved nothing.
      assert [move] =
               f.task.id
               |> PhaseTransitions.list_for_task()
               |> Enum.filter(&(&1.from_status == "blocked"))

      assert move.to_status == "in_progress"
      assert move.actor_kind == "agent"
    end

    test "through Tasks.apply_task_update/3 (the MCP task_update write): same end state", ctx do
      f = ctx |> stranded!() |> track()
      boot_watcher!()
      assert_nothing_opened!(f)

      assert {:ok, _} =
               Tasks.apply_task_update(record(f), %{},
                 status: "in_progress",
                 actor: {:agent, ctx.agent.id}
               )

      contents = observe(f)
      assert_fix_stage_opened!(f, contents)
    end

    test "at the bound it re-plans instead: plan superseded, task at planning, no fix stage",
         ctx do
      f = ctx |> stranded!(rounds_spent: Tasks.max_review_rounds() - 1) |> track()
      assert rounds(f) == Tasks.max_review_rounds() - 1

      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:agent, ctx.agent.id})

      assert rounds(f) == Tasks.max_review_rounds()
      assert status(f) == "planning"
      assert Repo.get!(Plan, f.plan.id).status == "superseded"
      assert remediation_stages(f) == []
    end
  end

  # ── U2 ─────────────────────────────────────────────────────────────────

  describe "U2: the same exit through the board drag" do
    test "one fix stage, one round, running, one dispatch", ctx do
      f = ctx |> stranded!() |> track()
      boot_watcher!()
      assert_nothing_opened!(f)

      assert {:ok, _} =
               Tasks.drop_task_to_column(record(f), "in_progress", {:user, ctx.user.id})

      contents = observe(f)
      assert_fix_stage_opened!(f, contents)
    end
  end

  # ── U4 ─────────────────────────────────────────────────────────────────

  describe "U4: a row stranded without any trigger firing, then the watcher boots" do
    test "in_progress: settled once at boot, and a second boot adds nothing", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert status(f) == "in_progress"
      assert_nothing_opened!(f)

      boot_watcher!()
      contents = observe(f)
      assert_fix_stage_opened!(f, contents)

      :ok = stop_supervised(TaskRouterWatcher)
      boot_watcher!()
      _ = observe(f)

      assert [%{status: "running"}] = remediation_stages(f)
      assert rounds(f) == 1
    end

    test "safety-net blocked: settled once at boot, unblocked as the system", ctx do
      f = ctx |> stranded!() |> rewrite!(:safety_net) |> track()
      assert status(f) == "blocked"
      assert_nothing_opened!(f)

      boot_watcher!()
      contents = observe(f)
      assert_fix_stage_opened!(f, contents)

      refute Map.has_key?(record(f).metadata || %{}, "blocked_cause")

      assert [%{actor_kind: "system", via: "review_failure_settled"}] =
               f.task.id
               |> PhaseTransitions.list_for_task()
               |> Enum.filter(&(&1.to_status == "in_progress" and &1.from_status == "blocked"))
    end
  end

  # ── U5 ─────────────────────────────────────────────────────────────────

  describe "U5: every failed case could_not_evaluate" do
    test "the unblock and the boot both write nothing", ctx do
      f = ctx |> stranded!(evidence: unrunnable(), fail: :all) |> track()
      before = snapshot(f)
      assert blocked_events(f) == []

      # No watcher, no router: nothing but the unblock itself can write.
      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:agent, ctx.agent.id})
      assert snapshot(f) == %{before | status: "in_progress"}

      boot_watcher!()
      _ = observe(f)

      assert_nothing_opened!(f)
      assert blocked_events(f) == []
      assert snapshot(f).stages == before.stages
    end
  end

  # ── U6 ─────────────────────────────────────────────────────────────────

  describe "U6: an open needs_human hold on the gate stage" do
    test "an agent's exit opens nothing; a person's release then opens exactly one", ctx do
      f = ctx |> build!(block: :no_cause, hold: true) |> track()
      fail_gate!(f, genuine())
      boot_watcher!()
      assert_nothing_opened!(f)

      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:agent, ctx.agent.id})
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "in_progress"
      assert open_hold?(f), "an agent's move must not release the hold"

      # A person takes it back and releases it.
      assert {:ok, _} = Tasks.transition_task(record(f), "blocked", {:user, ctx.user.id})
      assert open_hold?(f)
      drain_attention()

      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:user, ctx.user.id})
      contents = observe(f)

      refute open_hold?(f)
      assert_fix_stage_opened!(f, contents)
    end

    test "a person moving a held, safety-net-blocked task out of blocked opens exactly one",
         ctx do
      f = ctx |> build!(block: :safety_net, hold: true) |> track()
      fail_gate!(f, genuine())
      boot_watcher!()
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "blocked"
      assert open_hold?(f)

      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:user, ctx.user.id})
      contents = observe(f)

      refute open_hold?(f)
      assert_fix_stage_opened!(f, contents)
    end

    test "the same release through the board drag opens exactly one", ctx do
      f = ctx |> build!(block: :no_cause, hold: true) |> track()
      fail_gate!(f, genuine())
      boot_watcher!()
      assert_nothing_opened!(f)

      assert {:ok, _} =
               Tasks.drop_task_to_column(record(f), "in_progress", {:user, ctx.user.id})

      contents = observe(f)

      refute open_hold?(f)
      assert_fix_stage_opened!(f, contents)
    end
  end

  # ── U7 ─────────────────────────────────────────────────────────────────

  describe "U7: rows a boot and a later write must leave exactly as they are" do
    test "the 01a18d0a shape: 4 stages ending in a failed gate, closed as delivered", ctx do
      f = ctx |> stranded!(impl_stages: 3) |> track()
      admin = Platform.TenancyFixtures.root_admin!()
      assert {:ok, closed} = Tasks.close_as_delivered(f.task.id, "abc1234 (#1)", admin)
      assert closed.status == "done"

      before = snapshot(f)

      assert [{1, _, "passed"}, {2, _, "passed"}, {3, _, "passed"}, {4, _, "failed"}] =
               before.stages

      boot_watcher!()
      _ = observe(f)
      assert snapshot(f) == before

      # A later status-neutral write, then a status write.
      assert {:ok, _} = Tasks.update_task(record(f), %{priority: "high"})
      assert snapshot(f) == before

      assert {:ok, _} = Tasks.drop_task_to_column(record(f), "backlog", {:user, ctx.user.id})
      _ = observe(f)
      assert snapshot(f) == %{before | status: "backlog"}
    end

    test "cancelled", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> rewrite!(status: "cancelled") |> track()
      before = snapshot(f)

      boot_watcher!()
      _ = observe(f)
      assert snapshot(f) == before
    end

    test "soft-deleted", ctx do
      f =
        ctx
        |> stranded!()
        |> rewrite!(:in_progress)
        |> rewrite!(deleted_at: DateTime.utc_now())
        |> track()

      before = snapshot(f)

      boot_watcher!()
      _ = observe(f)
      assert snapshot(f) == before
    end

    test "a failed gate on a superseded plan while the current plan is clean", ctx do
      f = ctx |> stranded!() |> track()

      {1, _} =
        Repo.update_all(from(p in Plan, where: p.id == ^f.plan.id), set: [status: "superseded"])

      {:ok, current} = Tasks.create_plan(%{task_id: f.task.id, status: "approved", version: 2})
      {:ok, stage} = Tasks.create_stage(%{plan_id: current.id, position: 1, name: "Rebuild"})
      {:ok, _running} = Tasks.transition_stage(stage, "running")
      assert Tasks.current_plan(f.task.id).id == current.id

      rewrite!(f, :in_progress)
      before = snapshot(f)

      boot_watcher!()
      _ = observe(f)

      # `snapshot/1` reads the SUPERSEDED plan's stages: untouched.
      assert snapshot(f).stages == before.stages
      assert rounds(f) == 0
      assert Repo.get!(Stage, f.gate.id).status == "failed"

      assert Repo.all(from(s in Stage, where: s.plan_id == ^current.id, select: s.name)) ==
               ["Rebuild"]
    end
  end

  # ── U8 ─────────────────────────────────────────────────────────────────

  describe "U8: rows the boot sweep skips" do
    test "blocked with no cause", ctx do
      f = ctx |> stranded!() |> track()
      before = snapshot(f)

      boot_watcher!()
      _ = observe(f)
      assert snapshot(f) == before
    end

    test "safety-net blocked with an open needs_human hold on the gate", ctx do
      f = ctx |> build!(block: :safety_net, hold: true) |> track()
      fail_gate!(f, genuine())
      assert_nothing_opened!(f)

      boot_watcher!()
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "blocked"
      assert open_hold?(f)
    end

    test "a dispatch-paused project", ctx do
      {:ok, paused} = Tasks.create_project(%{name: "Paused #{System.unique_integer()}"})
      f = ctx |> stranded!(project: paused) |> rewrite!(:in_progress) |> track()
      {:ok, _} = Tasks.update_project(paused, %{dispatch_paused: true})

      boot_watcher!()
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "in_progress"
    end

    test "a task with a pending stage", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()

      {:ok, _pending} =
        Tasks.create_stage(%{plan_id: f.plan.id, position: 3, name: "Already queued"})

      boot_watcher!()
      _ = observe(f)

      assert remediation_stages(f) == []
      assert rounds(f) == 0
    end

    test "a task whose gate passed", ctx do
      f = ctx |> build!(block: :none) |> track()

      for v <- f.validations do
        {:ok, _} =
          Tasks.PlanEngine.evaluate_validation(v.id, %{
            status: "passed",
            evaluated_by: "test",
            evidence: %{"observed" => "held"}
          })
      end

      assert Repo.get!(Stage, f.gate.id).status == "passed"

      boot_watcher!()
      _ = observe(f)

      assert remediation_stages(f) == []
      assert rounds(f) == 0
    end

    test "an exit from blocked to backlog opens nothing", ctx do
      f = ctx |> stranded!() |> track()
      boot_watcher!()

      assert {:ok, _} = Tasks.transition_task(record(f), "backlog", {:agent, ctx.agent.id})
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "backlog"
    end

    test "an exit from blocked to cancelled opens nothing", ctx do
      f = ctx |> stranded!() |> track()
      boot_watcher!()

      assert {:ok, _} = Tasks.transition_task(record(f), "cancelled", {:agent, ctx.agent.id})
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "cancelled"
    end
  end

  # ── an exit to in_review (pinned, see OwedFixStages moduledoc) ──────────

  describe "an exit from blocked to in_review" do
    test "PINNED: the settlement holds in_review, so nothing opens until in_progress", ctx do
      f = ctx |> stranded!() |> track()
      boot_watcher!()

      assert {:ok, _} = Tasks.transition_task(record(f), "in_review", {:agent, ctx.agent.id})
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "in_review"

      assert {:noop, {:held, "in_review"}} =
               ReviewFailureSettlement.settle(f.gate.id, trigger: :catch_up)
    end
  end

  # ── A: review assignee and execution assignee are different agents ─────

  describe "A: the review and execution assignees are DIFFERENT agents" do
    setup ctx do
      {review_agent, review_runtime_id} = agent_with_runtime!(ctx.user, "review")
      :ok = PlatformWeb.Endpoint.subscribe("runtime:#{review_runtime_id}")
      on_exit(fn -> PlatformWeb.Endpoint.unsubscribe("runtime:#{review_runtime_id}") end)

      %{review_agent: review_agent, execution_topic: "runtime:#{ctx.runtime_id}"}
    end

    test "stage 1's seam on a safety-net block: one stage, one round, one dispatch", ctx do
      f = ctx |> build!(block: :safety_net, review_agent: ctx.review_agent) |> track()

      assert record(f).assignee_id == ctx.review_agent.id,
             "precondition: the blocked task's flat pointer is the REVIEW agent, so the " <>
               "move to in_progress re-points it and broadcasts from inside the transaction"

      boot_watcher!()
      drain_attention()

      fail_gate!(f, genuine())
      contents = observe(f)

      assert_fix_stage_opened!(f, contents, topic: ctx.execution_topic)
      assert record(f).assignee_id == ctx.agent.id
    end

    test "catch-up on an exit from blocked: one stage, one round, one dispatch", ctx do
      f = ctx |> stranded!(review_agent: ctx.review_agent) |> track()
      assert record(f).assignee_id == ctx.review_agent.id
      boot_watcher!()
      drain_attention()

      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:agent, ctx.agent.id})
      contents = observe(f)

      assert_fix_stage_opened!(f, contents, topic: ctx.execution_topic)
      assert record(f).assignee_id == ctx.agent.id
    end
  end

  # ── B: the router's in_review bounce and the settlement, concurrently ──

  describe "B: the router's in_review bounce and stage 1's settle on the SAME failed gate" do
    # Each round: a task at `in_review` with its router alive. `@b_callers`
    # processes are parked on a barrier, then released together to call
    # `ReviewFailureSettlement.settle/2` (the call the engine's stage-failed
    # seam makes) in a tight loop for `@b_window_ms`, while this process
    # fails the gate, which runs the seam itself and then hands the failure
    # to the router's in_review arm. The loop therefore lands before, during
    # and after the router's spend / move / open sequence.
    test "one fix stage and one review round in every round", ctx do
      outcomes =
        for round <- 1..@b_rounds do
          f = ctx |> build!(block: :none) |> track()

          {:ok, _} = Tasks.transition_task_status(record(f), "in_review")
          start_router!(f)
          drain_attention()

          callers =
            for _ <- 1..@b_callers do
              Task.async(fn ->
                receive do
                  :go -> :ok
                end

                hammer(f.gate.id, System.monotonic_time(:millisecond) + @b_window_ms, [])
              end)
            end

          Enum.each(callers, &send(&1.pid, :go))
          fail_gate!(f, genuine())

          seen = callers |> Task.await_many(10_000) |> List.flatten()
          _ = observe(f)

          fixes = remediation_stages(f)

          assert length(fixes) == 1,
                 "round #{round}: expected one fix stage, got #{length(fixes)}; " <>
                   "settle outcomes: #{inspect(Enum.frequencies(seen))}"

          assert rounds(f) == 1,
                 "round #{round}: expected review_round_count 1, got #{rounds(f)}; " <>
                   "settle outcomes: #{inspect(Enum.frequencies(seen))}"

          seen
        end

      IO.puts(
        "\n[01a19f54 B] #{@b_rounds} rounds x #{@b_callers} concurrent callers x " <>
          "#{@b_window_ms}ms; settle outcomes seen: " <>
          inspect(outcomes |> List.flatten() |> Enum.frequencies())
      )
    end
  end

  describe "B, deterministic: a settle placed INSIDE the router's bounce" do
    # The router's in_review arm is `ReviewRoundRouting.spend_and_route/3`:
    # spend a round, move the task to `in_progress`, THEN open the fix stage,
    # as three separate writes with no lock on the task row. Its move is an
    # injectable function, so this test puts one settle call exactly between
    # the move and the open, which no amount of hammering reached above.
    test "PINNED: a settle between the router's move and its open spends a second round", ctx do
      f = ctx |> build!(block: :none) |> track()
      {:ok, _} = Tasks.transition_task_status(record(f), "in_review")
      fail_gate!(f, genuine())
      assert status(f) == "in_review"
      assert_nothing_opened!(f)

      test_pid = self()

      outcome =
        Tasks.ReviewRoundRouting.spend_and_route(record(f), f.gate.id,
          to_in_progress: fn task ->
            moved = Tasks.transition_task(task, "in_progress")
            send(test_pid, {:inside, ReviewFailureSettlement.settle(f.gate.id)})
            moved
          end,
          by: "test",
          log_tag: "test"
        )

      assert_received {:inside, inside}

      IO.puts(
        "\n[01a19f54 B2] settle inside the bounce: #{inspect(elem(inside, 0))}; " <>
          "router outcome: #{inspect(elem(outcome, 0))}, its own open " <>
          "#{if match?({:bounced, _, {:ok, _}}, outcome), do: "succeeded", else: "did not"}; " <>
          "fix stages #{length(remediation_stages(f))}, review_round_count #{rounds(f)}"
      )

      assert {:remediated, _stage, 2} = inside
      assert rounds(f) == 2
      assert length(remediation_stages(f)) == 1
    end
  end

  # ── E: an older needs_human hold under a newer lease on the gate ───────

  describe "E: an OLDER needs_human hold with a NEWER live lease on the same gate stage" do
    test "PINNED: the catch-up reads only the newest lease, so the older hold is bypassed",
         ctx do
      f = ctx |> build!(block: :no_cause, hold: true) |> track()
      fail_gate!(f, genuine())
      assert_nothing_opened!(f)

      newer_active_lease!(f)

      assert hold_row_open?(f), "the needs_human hold row is still open"
      refute open_hold?(f), "but the engine's predicate reads the newest lease and says no"

      assert {:ok, _} = Tasks.transition_task(record(f), "in_progress", {:agent, ctx.agent.id})

      # The hold was not released, and the fix stage opened anyway.
      assert hold_row_open?(f)
      assert [_one] = remediation_stages(f)
      assert rounds(f) == 1
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp record(f), do: Tasks.get_task_record(f.task.id)

  defp hammer(gate_id, deadline, acc) do
    if System.monotonic_time(:millisecond) >= deadline do
      acc
    else
      outcome =
        case ReviewFailureSettlement.settle(gate_id, trigger: :gate_failure) do
          {:noop, reason} -> {:noop, reason}
          {:remediated, _stage, count} -> {:remediated, count}
          other -> other
        end

      hammer(gate_id, deadline, [outcome | acc])
    end
  end

  defp boot_watcher! do
    start_supervised!(TaskRouterWatcher)
    TaskRouterWatcher.sync()
  end

  defp track(f) do
    task_id = f.task.id

    on_exit(fn ->
      stop_router(task_id)

      case :ets.info(:orchestration_lease_manager) do
        :undefined -> :ok
        _ -> LeaseManager.clear(task_id)
      end
    end)

    f
  end
end
