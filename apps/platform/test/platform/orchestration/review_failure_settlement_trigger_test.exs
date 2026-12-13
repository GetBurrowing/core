defmodule Platform.Orchestration.ReviewFailureSettlementTriggerTest do
  @moduledoc """
  Task 01a19f54 stage 1: a behavioural gate that fails while its task is
  safety-net-blocked (or plain `in_progress`) still gets its fix stage.

  ## What was broken

  `TaskRouter` only opened "Address the failed behavioural gate" from its
  `in_review` arm. A failed gate on a task in any other status fell through
  `true -> :bounced`, which opens nothing. And a `blocked` task has no router
  at all (`TaskRouterWatcher.should_run?/1`), so nothing even received the
  failure.

  ## Every case is DRIVEN through functions that exist on main

  The gate fails through `PlanEngine.evaluate_validation/2`; the block is
  `Tasks.stamp_blocked_reason/3`; the hold is the `report_blocker` tool. No
  case names the module the fix adds, so on main this file compiles and the
  cases that describe the defect (T1, T2, T7, T8) fail on BEHAVIOUR.

  ## Nothing-happens cases are paired

  T4, T5 and T6 assert that nothing was opened. Each uses `build!/2` with one
  option changed from T1's fixture, and T1 shows that the fixture without
  that option DOES open a stage:

    * T4 = T1 + `hold: true`
    * T5 = T1 with `block: :no_cause` / `block: :no_ack`
    * T6 = T1 with could-not-evaluate evidence instead of a genuine verdict

  ## What a dispatch is, for counting

  An `"attention"` broadcast on the runtime topic whose prompt carries the fix
  stage's ack instruction (`stage_id="<id>"`), as in
  `task_router_late_ack_resume_test.exs`. The dispatch debounce is set to
  zero, as in `task_router_remediation_dispatch_test.exs`, so a second
  request for a dispatch is observable rather than swallowed by a window.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Federation.ToolSurface
  alias Platform.Orchestration.{LeaseManager, RuntimeEvent, RuntimeSupervision}
  alias Platform.Orchestration.{TaskRouter, TaskRouterWatcher}
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{PhaseTransitions, Plan, PlanEngine, Stage, Validation}

  @observe_ms 1_500

  @e2e_payload %{
    "setup" => "A task sits at its behavioural review gate.",
    "actions" => "Fail one behavioural check.",
    "expected" => "A fix stage is opened in front of the gate."
  }

  @genuine %{
    "observed" => "The button does nothing.",
    "expected" => "The button submits the form."
  }

  @unrunnable %{
    "disposition" => "could_not_evaluate",
    "reason" => "dev server would not boot"
  }

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})

    previous = Application.get_env(:platform, :task_router_dispatch_debounce_ms)
    Application.put_env(:platform, :task_router_dispatch_debounce_ms, 0)

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "review_settle_#{n}@example.com",
        name: "Review Settle",
        oidc_sub: "oidc-review-settle-#{n}"
      })

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{slug: "review-settle-#{n}", name: "Review Settle", status: "active"})
      |> Repo.insert()

    {:ok, runtime} = Federation.register_runtime(user.id, %{runtime_id: "review-settle-rt-#{n}"})
    {:ok, activated, _raw_token} = Federation.activate_runtime(runtime)
    {:ok, _linked} = Federation.link_agent(activated, agent)

    runtime_id = activated.runtime_id
    :ok = PlatformWeb.Endpoint.subscribe("runtime:#{runtime_id}")

    {:ok, project} = Tasks.create_project(%{name: "Review Settle #{n}"})

    on_exit(fn ->
      PlatformWeb.Endpoint.unsubscribe("runtime:#{runtime_id}")

      case previous do
        nil -> Application.delete_env(:platform, :task_router_dispatch_debounce_ms)
        ms -> Application.put_env(:platform, :task_router_dispatch_debounce_ms, ms)
      end
    end)

    %{project: project, agent: agent, runtime_id: runtime_id}
  end

  # ── T1 ─────────────────────────────────────────────────────────────────

  describe "T1: safety-net block naming the gate, genuine failure, NO router alive" do
    test "opens one fix stage, spends one round, unblocks, starts and dispatches it", ctx do
      f = build!(ctx, block: :safety_net)
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()

      assert Registry.lookup(Platform.Orchestration.Registry, f.task.id) == [],
             "precondition: no router may be alive for the blocked task"

      refute TaskRouterWatcher.router_running?(f.task.id)

      fail_gate!(f, @genuine)
      contents = observe(f)

      assert_fix_stage_opened!(f, contents)

      record = Tasks.get_task_record(f.task.id)
      refute Map.has_key?(record.metadata || %{}, "blocked_cause")

      # The move out of `blocked` is the engine's, not a person's.
      assert [move] =
               f.task.id
               |> PhaseTransitions.list_for_task()
               |> Enum.filter(&(&1.from_status == "blocked"))

      assert move.to_status == "in_progress"
      assert move.actor_kind == "system"
      assert move.via == "review_failure_settled"
    end
  end

  # ── T2 ─────────────────────────────────────────────────────────────────

  describe "T2: safety-net block naming the gate, genuine failure, router ALIVE" do
    test "same end state: one fix stage, one round, one dispatch", ctx do
      f = build!(ctx, block: :safety_net)
      start_router!(f)
      assert TaskRouterWatcher.router_running?(f.task.id)
      assert status(f) == "blocked"
      drain_attention()

      fail_gate!(f, @genuine)
      contents = observe(f)

      assert_fix_stage_opened!(f, contents)
      refute Map.has_key?(Tasks.get_task_record(f.task.id).metadata || %{}, "blocked_cause")
    end
  end

  # ── T4 ─────────────────────────────────────────────────────────────────

  describe "T4: an open needs_human hold on the gate stage" do
    test "keeps the task blocked: no fix stage, no round, lease still open", ctx do
      f = build!(ctx, block: :safety_net, hold: true)

      # The cause is still the safety net's, so the hold is the ONLY thing
      # that separates this fixture from T1's.
      assert Tasks.get_task_record(f.task.id).metadata["blocked_cause"]["kind"] ==
               "execution.safety_net_fired"

      assert open_hold?(f)

      fail_gate!(f, @genuine)
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "blocked"
      assert open_hold?(f), "the needs_human lease must still be open"
    end
  end

  # ── T5 ─────────────────────────────────────────────────────────────────

  describe "T5: a block that is not the safety net's" do
    test "blocked with no cause: nothing changes", ctx do
      f = build!(ctx, block: :no_cause)
      refute Map.has_key?(Tasks.get_task_record(f.task.id).metadata || %{}, "blocked_cause")

      fail_gate!(f, @genuine)
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "blocked"
    end

    test "blocked with cause kind execution.no_ack_timeout: nothing changes", ctx do
      f = build!(ctx, block: :no_ack)

      fail_gate!(f, @genuine)
      _ = observe(f)

      assert_nothing_opened!(f)
      assert status(f) == "blocked"

      assert Tasks.get_task_record(f.task.id).metadata["blocked_cause"]["kind"] ==
               "execution.no_ack_timeout"
    end
  end

  # ── T6 ─────────────────────────────────────────────────────────────────

  describe "T6: every case could_not_evaluate on a safety-net block" do
    test "one needs_human blocked event, no fix stage, no round, still blocked", ctx do
      f = build!(ctx, block: :safety_net)
      assert blocked_events(f) == []

      for v <- f.validations do
        {:ok, _} =
          PlanEngine.evaluate_validation(v.id, %{
            status: "failed",
            evaluated_by: "test",
            evidence: @unrunnable
          })
      end

      _ = observe(f)

      assert [event] = blocked_events(f)
      assert event.payload["needs_human"] == true
      assert event.payload["stage_id"] == f.gate.id

      assert remediation_stages(f) == []
      assert Tasks.get_task_record(f.task.id).review_round_count == 0
      assert status(f) == "blocked"

      assert Tasks.get_task_record(f.task.id).metadata["blocked_cause"]["kind"] ==
               "execution.safety_net_fired"
    end
  end

  # ── T7 ─────────────────────────────────────────────────────────────────

  describe "T7: the failure that reaches the bound, from a blocked task" do
    test "plan superseded, task at planning, no fix stage", ctx do
      f = build!(ctx, block: :safety_net, rounds_spent: Tasks.max_review_rounds() - 1)

      assert Tasks.get_task_record(f.task.id).review_round_count ==
               Tasks.max_review_rounds() - 1

      fail_gate!(f, @genuine)
      _ = observe(f)

      record = Tasks.get_task_record(f.task.id)
      assert record.review_round_count == Tasks.max_review_rounds()
      assert record.status == "planning"
      assert Repo.get!(Plan, f.plan.id).status == "superseded"
      assert remediation_stages(f) == []
    end

    test "CONTROL: one round short of the bound still opens the fix stage", ctx do
      f = build!(ctx, block: :safety_net, rounds_spent: Tasks.max_review_rounds() - 2)

      fail_gate!(f, @genuine)
      _ = observe(f)

      record = Tasks.get_task_record(f.task.id)
      assert record.review_round_count == Tasks.max_review_rounds() - 1
      assert record.status == "in_progress"
      assert [%{status: "running"}] = remediation_stages(f)
      assert Repo.get!(Plan, f.plan.id).status == "approved"
    end
  end

  # ── T8 ─────────────────────────────────────────────────────────────────

  describe "T8: a plain in_progress task (never blocked), genuine failure" do
    test "with NO router alive: one fix stage, one round, one dispatch once a router boots",
         ctx do
      f = build!(ctx, block: :none)
      assert status(f) == "in_progress"

      assert Registry.lookup(Platform.Orchestration.Registry, f.task.id) == [],
             "precondition: no router may be alive at the failure"

      assert Process.whereis(TaskRouterWatcher) == nil,
             "precondition: no watcher either, so nothing can start a router mid-failure"

      fail_gate!(f, @genuine)

      # Settled with nobody listening: the stage is open and running before
      # any router exists.
      assert [%{status: "running"}] = remediation_stages(f)
      assert Tasks.get_task_record(f.task.id).review_round_count == 1
      assert Registry.lookup(Platform.Orchestration.Registry, f.task.id) == []

      # A watcher boots afterwards (a deploy, a restart). Its router must
      # dispatch the open stage exactly once.
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()
      contents = observe(f)

      assert_fix_stage_opened!(f, contents)
    end

    test "with a router ALIVE: one fix stage, one round, one dispatch", ctx do
      f = build!(ctx, block: :none)
      start_router!(f)

      assert status(f) == "in_progress",
             "precondition: the task must NOT be in_review, or this case exercises " <>
               "the router's existing in_review arm instead of the fallthrough"

      assert Repo.get!(Stage, f.gate.id).status == "running"
      drain_attention()

      fail_gate!(f, @genuine)
      contents = observe(f)

      assert_fix_stage_opened!(f, contents)
    end
  end

  # ── T9 ─────────────────────────────────────────────────────────────────

  describe "T9: a by-hand PlanEngine.open_remediation_stage call" do
    test "leaves review_round_count unchanged", ctx do
      # A person-raised block: the failure settles nothing by itself, which
      # leaves the gate failed for the by-hand call.
      f = build!(ctx, block: :no_cause, rounds_spent: 1)

      fail_gate!(f, @genuine)
      _ = observe(f)
      assert remediation_stages(f) == []
      assert Tasks.get_task_record(f.task.id).review_round_count == 1

      assert {:ok, stage} = PlanEngine.open_remediation_stage(f.gate.id)
      assert stage.name == PlanEngine.remediation_stage_name()

      assert Tasks.get_task_record(f.task.id).review_round_count == 1,
             "a by-hand open must not spend a review round"
    end
  end

  # ── fixture ────────────────────────────────────────────────────────────

  # An agent-assigned task with an approved plan: one passed implementation
  # stage and a RUNNING behavioural gate hosting two e2e_behavior cases.
  #
  #   * `:block` - `:safety_net` (cause names the gate), `:no_cause`,
  #     `:no_ack` (cause kind execution.no_ack_timeout) or `:none`.
  #     A blocked task is moved to `in_review` first, as the gate does.
  #   * `:hold` - the runtime files `report_blocker(needs_human: true)` on the
  #     gate stage after the block.
  #   * `:rounds_spent` - review rounds already spent before the failure.
  defp build!(ctx, opts) do
    block = Keyword.fetch!(opts, :block)
    phase = %{"assignee_id" => ctx.agent.id, "assignee_type" => "agent"}

    {:ok, task} =
      Tasks.create_task(%{
        project_id: ctx.project.id,
        title: "Review settle #{System.unique_integer([:positive])}",
        status: "in_progress",
        assignee_id: ctx.agent.id,
        assignee_type: "agent",
        phase_assignees: %{"execution" => phase, "review" => phase},
        deploy_strategy: %{"type" => "manual"},
        deploy_target: "production"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})
    {:ok, build} = Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Build"})
    {:ok, running} = Tasks.transition_stage(build, "running")
    {:ok, _passed} = Tasks.transition_stage(running, "passed")

    {:ok, gate} = Tasks.create_stage(%{plan_id: plan.id, position: 2, name: "Task-level review"})

    validations =
      for _ <- 1..2 do
        {:ok, v} =
          Tasks.create_validation(%{
            stage_id: gate.id,
            kind: "e2e_behavior",
            evaluation_payload: @e2e_payload
          })

        v
      end

    {:ok, _} = PlanEngine.start_stage(gate.id)

    for _ <- 1..Keyword.get(opts, :rounds_spent, 0)//1 do
      {:ok, _, _} = Tasks.spend_review_round(Tasks.get_task_record(task.id))
    end

    f = %{
      task: task,
      plan: plan,
      gate: gate,
      validations: validations,
      runtime_id: ctx.runtime_id
    }

    on_exit(fn ->
      stop_router(task.id)

      case :ets.info(:orchestration_lease_manager) do
        :undefined -> :ok
        _ -> LeaseManager.clear(task.id)
      end
    end)

    block!(f, block)
    if Keyword.get(opts, :hold, false), do: needs_human_blocker!(f)
    f
  end

  defp block!(_f, :none), do: :ok

  defp block!(f, kind) do
    {:ok, in_review} =
      Tasks.transition_task_status(Tasks.get_task_record(f.task.id), "in_review")

    case kind do
      :no_cause ->
        {:ok, _} = Tasks.transition_task_status(in_review, "blocked")

      :safety_net ->
        {:ok, _} =
          Tasks.stamp_blocked_reason(in_review, "Stage safety-net exceeded (test)",
            cause: %{
              kind: "execution.safety_net_fired",
              stage_id: f.gate.id,
              runtime_id: f.runtime_id
            }
          )

      :no_ack ->
        {:ok, _} =
          Tasks.stamp_blocked_reason(in_review, "No ack within 300s (test)",
            cause: %{
              kind: "execution.no_ack_timeout",
              stage_id: f.gate.id,
              runtime_id: f.runtime_id
            }
          )
    end

    assert status(f) == "blocked"
    :ok
  end

  defp needs_human_blocker!(f) do
    assert {:ok, %{blocked: true}} =
             ToolSurface.execute(
               "report_blocker",
               %{
                 "task_id" => f.task.id,
                 "stage_id" => f.gate.id,
                 "description" => "needs a person",
                 "category" => "decision",
                 "needs_human" => true,
                 "memory_ref" => "org/page/identity.md",
                 "attempts" => ["tried one", "tried two", "tried three"],
                 "unblock_action" => "A person picks option A or B"
               },
               %{runtime_id: Platform.RuntimeProfileFixtures.ensure_task_runtime!(f.runtime_id)}
             )

    :ok
  end

  # ── drivers ────────────────────────────────────────────────────────────

  # One case fails with `evidence`, the other passes. The gate stage only
  # moves to `failed` once EVERY case has a ruling (the engine holds an e2e
  # host's verdict until the round is settled), so failing one case alone
  # leaves the gate `running` and proves nothing. `assert_nothing_opened!/1`
  # asserts the gate IS `failed`, so each "nothing was opened" case means "a
  # failed gate opened nothing".
  defp fail_gate!(f, evidence) do
    [failing, passing] = f.validations

    {:ok, _failed} =
      PlanEngine.evaluate_validation(failing.id, %{
        status: "failed",
        evaluated_by: "test",
        evidence: evidence
      })

    {:ok, _passed} =
      PlanEngine.evaluate_validation(passing.id, %{
        status: "passed",
        evaluated_by: "test",
        evidence: %{"observed" => "this case held"}
      })

    :ok
  end

  defp start_router!(f) do
    {:ok, pid} =
      TaskRouter.start_link(task_id: f.task.id, assignee: %{type: :federated, id: f.runtime_id})

    TaskRouter.current_status(f.task.id)
    pid
  end

  defp stop_router(task_id) do
    case Registry.lookup(Platform.Orchestration.Registry, task_id) do
      [{pid, _}] ->
        try do
          GenServer.stop(pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end

      [] ->
        :ok
    end
  end

  # ── observations ───────────────────────────────────────────────────────

  # Drain the watcher and the router, then collect every attention prompt
  # delivered to the runtime inside a fixed window. "No second dispatch" is
  # an absence claim and is only provable against a window.
  defp observe(f) do
    if Process.whereis(TaskRouterWatcher), do: TaskRouterWatcher.sync()

    if TaskRouterWatcher.router_running?(f.task.id) do
      try do
        TaskRouter.current_status(f.task.id)
      catch
        :exit, _ -> :ok
      end
    end

    collect_attention(System.monotonic_time(:millisecond) + @observe_ms, [])
  end

  defp collect_attention(deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      %Phoenix.Socket.Broadcast{event: "attention", payload: %{message: %{content: content}}}
      when is_binary(content) ->
        collect_attention(deadline, [content | acc])

      %Phoenix.Socket.Broadcast{event: "attention"} ->
        collect_attention(deadline, acc)
    after
      remaining -> Enum.reverse(acc)
    end
  end

  defp drain_attention do
    receive do
      %Phoenix.Socket.Broadcast{event: "attention"} -> drain_attention()
    after
      200 -> :ok
    end
  end

  defp status(f), do: Tasks.get_task_record(f.task.id).status

  defp ordered_stages(f) do
    Repo.all(from(s in Stage, where: s.plan_id == ^f.plan.id, order_by: [asc: s.position]))
  end

  defp remediation_stages(f) do
    Enum.filter(ordered_stages(f), &(&1.name == PlanEngine.remediation_stage_name()))
  end

  defp blocked_events(f) do
    Repo.all(
      from(e in RuntimeEvent,
        where: e.task_id == ^f.task.id and e.event_type == "execution.blocked"
      )
    )
  end

  defp open_hold?(f) do
    f.task.id
    |> RuntimeSupervision.current_lease_for_stage(f.gate.id)
    |> RuntimeSupervision.needs_human_hold?()
  end

  # The whole "a fix stage was opened and handed to an executor" end state.
  defp assert_fix_stage_opened!(f, contents) do
    stages = ordered_stages(f)

    fixes = Enum.filter(stages, &(&1.name == PlanEngine.remediation_stage_name()))

    assert length(fixes) == 1,
           "expected exactly one fix stage, got stages: " <>
             inspect(Enum.map(stages, &{&1.position, &1.name, &1.status}))

    [fix] = fixes

    gate = Enum.find(stages, &(&1.id == f.gate.id))
    assert fix.position == gate.position - 1, "the fix stage must sit immediately before the gate"
    assert gate.status == "pending"
    assert fix.status == "running"

    [failing | _] = f.validations
    reloaded = Repo.get!(Validation, failing.id)
    assert reloaded.status == "pending"
    assert [%{"status" => "failed"}] = reloaded.evidence["prior_rulings"]

    record = Tasks.get_task_record(f.task.id)
    assert record.status == "in_progress"
    assert record.review_round_count == 1

    dispatches = Enum.filter(contents, &String.contains?(&1, ~s(stage_id="#{fix.id}")))

    assert length(dispatches) == 1,
           "expected exactly one execution dispatch for the fix stage, got " <>
             "#{length(dispatches)} (of #{length(contents)} attention prompts in the window)"

    fix
  end

  defp assert_nothing_opened!(f) do
    assert remediation_stages(f) == []
    assert Repo.get!(Stage, f.gate.id).status == "failed"
    assert Tasks.get_task_record(f.task.id).review_round_count == 0
  end
end
