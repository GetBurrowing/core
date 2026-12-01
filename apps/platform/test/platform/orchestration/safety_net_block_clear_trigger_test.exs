defmodule Platform.Orchestration.SafetyNetBlockClearTriggerTest do
  @moduledoc """
  Task 01a19f54 stage 2: a safety-net block is cleared when the stage it
  named passes.

  ## What was broken

  The stage safety net moves a task to `blocked`, and a `blocked` task has no
  router (`TaskRouterWatcher.should_run?/1`). When the executor then finished
  the stage, the engine passed it and started the next one, but nothing moved
  the task out of `blocked`, so the next stage was never dispatched until a
  person moved the task by hand.

  ## Every case is DRIVEN through functions that exist before the fix

  The stage passes through `PlanEngine.evaluate_validation/2`; the block is
  `Tasks.stamp_blocked_reason/3` or `Tasks.transition_task_status/2`; the hold
  is the `report_blocker` tool. No case names the module the fix adds, so
  before the fix this file compiles and S1 fails on BEHAVIOUR.

  ## Nothing-happens cases are paired

  S2 to S5 assert that the task stays blocked. They pass with no fix at all,
  so each is paired with the same `build!/2` fixture minus the one blocking
  condition, shown to clear:

    * S2 = S1 + `hold: true`
    * S3 = S1 with `block: :no_cause`
    * S4 = S1 with `block: :no_ack`
    * S5 = S1 with `names: :follow_up`; and S5's own CONTROL passes the stage
      the cause DOES name on that same task and shows the block clear then

  ## What a dispatch is, for counting

  An `"attention"` broadcast on the runtime topic whose prompt carries the
  next stage's ack instruction (`stage_id="<id>"`), as in
  `review_failure_settlement_trigger_test.exs`. The dispatch debounce is zero
  so a second request for a dispatch is observable rather than swallowed.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Federation.ToolSurface
  alias Platform.Orchestration.{LeaseManager, RuntimeSupervision}
  alias Platform.Orchestration.TaskRouterWatcher
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{PhaseTransitions, PlanEngine, Stage}

  @observe_ms 1_500
  @via "safety_net_block_cleared"

  @e2e_payload %{
    "setup" => "A task sits at its behavioural review gate.",
    "actions" => "Run the behavioural check.",
    "expected" => "The check holds."
  }

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})

    previous = Application.get_env(:platform, :task_router_dispatch_debounce_ms)
    Application.put_env(:platform, :task_router_dispatch_debounce_ms, 0)

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "net_clear_#{n}@example.com",
        name: "Net Clear",
        oidc_sub: "oidc-net-clear-#{n}"
      })

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{slug: "net-clear-#{n}", name: "Net Clear", status: "active"})
      |> Repo.insert()

    {:ok, runtime} = Federation.register_runtime(user.id, %{runtime_id: "net-clear-rt-#{n}"})
    {:ok, activated, _raw_token} = Federation.activate_runtime(runtime)
    {:ok, _linked} = Federation.link_agent(activated, agent)

    runtime_id = activated.runtime_id
    :ok = PlatformWeb.Endpoint.subscribe("runtime:#{runtime_id}")

    {:ok, project} = Tasks.create_project(%{name: "Net Clear #{n}"})

    on_exit(fn ->
      PlatformWeb.Endpoint.unsubscribe("runtime:#{runtime_id}")

      case previous do
        nil -> Application.delete_env(:platform, :task_router_dispatch_debounce_ms)
        ms -> Application.put_env(:platform, :task_router_dispatch_debounce_ms, ms)
      end
    end)

    %{project: project, agent: agent, runtime_id: runtime_id}
  end

  # ── S1 ─────────────────────────────────────────────────────────────────

  describe "S1: safety-net block naming the running stage, and the stage passes" do
    test "task back at prior_status, cause gone, system move, next stage dispatched once",
         ctx do
      f = build!(ctx, block: :safety_net)
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()

      assert cause(f)["prior_status"] == "in_progress"

      assert Registry.lookup(Platform.Orchestration.Registry, f.task.id) == [],
             "precondition: no router may be alive for the blocked task"

      pass_stage!(f.build)
      contents = observe(f)

      assert_cleared!(f, "in_progress")

      assert stage_status(f.build) == "passed"
      assert stage_status(f.follow_up) == "running"
      assert stage_status(f.final) == "pending"

      dispatches = Enum.filter(contents, &String.contains?(&1, ~s(stage_id="#{f.follow_up.id}")))

      assert length(dispatches) == 1,
             "expected exactly one execution dispatch for the next stage, got " <>
               "#{length(dispatches)} (of #{length(contents)} attention prompts in the window)"
    end
  end

  # ── S2 ─────────────────────────────────────────────────────────────────

  describe "S2: the same, plus an open needs_human hold on the stage" do
    test "still blocked, cause still present, lease still open", ctx do
      f = build!(ctx, block: :safety_net, hold: true)
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()

      # The cause is the safety net's and names the stage, so the hold is the
      # ONLY thing that separates this fixture from S1's.
      assert cause(f)["kind"] == "execution.safety_net_fired"
      assert cause(f)["stage_id"] == f.build.id
      assert open_hold?(f)

      pass_stage!(f.build)
      _ = observe(f)

      assert stage_status(f.build) == "passed", "the stage must really have passed"
      assert_still_blocked!(f)
      assert cause(f)["kind"] == "execution.safety_net_fired"
      assert open_hold?(f), "the needs_human lease must still be open"
    end
  end

  # ── S3 ─────────────────────────────────────────────────────────────────

  describe "S3: blocked with no cause (a person, an agent or a dependency)" do
    test "still blocked", ctx do
      f = build!(ctx, block: :no_cause)
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()
      assert cause(f) == nil

      pass_stage!(f.build)
      _ = observe(f)

      assert stage_status(f.build) == "passed", "the stage must really have passed"
      assert_still_blocked!(f)
      assert cause(f) == nil
    end
  end

  # ── S4 ─────────────────────────────────────────────────────────────────

  describe "S4: cause kind execution.no_ack_timeout naming the stage" do
    test "still blocked: this rule does not clear a no-ack block", ctx do
      f = build!(ctx, block: :no_ack)
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()

      assert cause(f)["stage_id"] == f.build.id

      pass_stage!(f.build)
      _ = observe(f)

      assert stage_status(f.build) == "passed", "the stage must really have passed"
      assert_still_blocked!(f)
      assert cause(f)["kind"] == "execution.no_ack_timeout"
    end
  end

  # ── S5 ─────────────────────────────────────────────────────────────────

  describe "S5: the cause names a different stage than the one that passed" do
    test "still blocked", ctx do
      f = build!(ctx, block: :safety_net, names: :follow_up)
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()

      assert cause(f)["stage_id"] == f.follow_up.id

      pass_stage!(f.build)
      _ = observe(f)

      assert stage_status(f.build) == "passed", "the stage must really have passed"
      assert_still_blocked!(f)
      assert cause(f)["stage_id"] == f.follow_up.id
    end

    test "CONTROL: the stage the cause DOES name then passes on that same task, and it clears",
         ctx do
      f = build!(ctx, block: :safety_net, names: :follow_up)
      start_supervised!(TaskRouterWatcher)
      TaskRouterWatcher.sync()

      pass_stage!(f.build)
      _ = observe(f)
      assert_still_blocked!(f)
      assert stage_status(f.follow_up) == "running"

      pass_stage!(f.follow_up)
      contents = observe(f)

      assert_cleared!(f, "in_progress")
      assert stage_status(f.final) == "running"

      dispatches = Enum.filter(contents, &String.contains?(&1, ~s(stage_id="#{f.final.id}")))
      assert length(dispatches) == 1
    end
  end

  # ── S7 ─────────────────────────────────────────────────────────────────

  describe "S7: the stage that passes is the behavioural gate on a blocked task" do
    test "the existing lift to in_review is unchanged and exactly one deploy stage is injected",
         ctx do
      f = build_gate!(ctx)
      assert cause(f)["kind"] == "execution.safety_net_fired"
      assert cause(f)["stage_id"] == f.gate.id

      for v <- f.validations do
        {:ok, _} =
          PlanEngine.evaluate_validation(v.id, %{
            status: "passed",
            evaluated_by: "test",
            evidence: %{"observed" => "this case held"}
          })
      end

      _ = observe(f)

      assert stage_status(f.gate) == "passed"

      # The lift is the engine's own, inside the pass transaction. Nothing
      # else may have moved the task out of `blocked`.
      assert [move] = moves_out_of_blocked(f)
      assert move.to_status == "in_review"
      assert move.actor_kind == "system"
      refute move.via == @via

      deploys = Enum.filter(ordered_stages(f), &PlanEngine.deploy_stage?/1)

      assert length(deploys) == 1,
             "expected exactly one deploy stage, got stages: " <>
               inspect(Enum.map(ordered_stages(f), &{&1.position, &1.name, &1.status}))

      refute status(f) == "blocked"
      assert cause(f) == nil
    end
  end

  # ── fixtures ───────────────────────────────────────────────────────────

  # An agent-assigned `in_progress` task with an approved plan of three
  # implementation stages: "Build" RUNNING, "Follow-up" and "Final" pending.
  # Each hosts one `test_pass` validation, so a stage passes when that row is
  # evaluated `passed` and the engine starts the next one.
  #
  #   * `:block` - `:safety_net`, `:no_cause` or `:no_ack` (cause kind
  #     execution.no_ack_timeout).
  #   * `:names` - which stage the cause names: `:build` (default, the running
  #     stage) or `:follow_up`.
  #   * `:hold` - the runtime files `report_blocker(needs_human: true)` on the
  #     Build stage after the block.
  defp build!(ctx, opts) do
    block = Keyword.fetch!(opts, :block)
    task = create_task!(ctx)

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})

    [build, follow_up, final] =
      for {name, position} <- [{"Build", 1}, {"Follow-up", 2}, {"Final", 3}] do
        {:ok, stage} = Tasks.create_stage(%{plan_id: plan.id, position: position, name: name})
        {:ok, _v} = Tasks.create_validation(%{stage_id: stage.id, kind: "test_pass"})
        stage
      end

    {:ok, _} = PlanEngine.start_stage(build.id)

    f = %{
      task: task,
      plan: plan,
      build: build,
      follow_up: follow_up,
      final: final,
      runtime_id: ctx.runtime_id
    }

    named =
      case Keyword.get(opts, :names, :build) do
        :build -> build
        :follow_up -> follow_up
      end

    block!(f, block, named)
    if Keyword.get(opts, :hold, false), do: needs_human_blocker!(f, build)
    f
  end

  # One passed implementation stage and a RUNNING behavioural gate hosting two
  # e2e_behavior cases; the task is `in_review` and then safety-net blocked
  # with the cause naming the gate.
  defp build_gate!(ctx) do
    task = create_task!(ctx)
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

    {:ok, _in_review} =
      Tasks.transition_task_status(Tasks.get_task_record(task.id), "in_review")

    f = %{
      task: task,
      plan: plan,
      gate: gate,
      validations: validations,
      runtime_id: ctx.runtime_id
    }

    block!(f, :safety_net, gate)
    f
  end

  defp create_task!(ctx) do
    phase = %{"assignee_id" => ctx.agent.id, "assignee_type" => "agent"}

    {:ok, task} =
      Tasks.create_task(%{
        project_id: ctx.project.id,
        title: "Net clear #{System.unique_integer([:positive])}",
        status: "in_progress",
        assignee_id: ctx.agent.id,
        assignee_type: "agent",
        phase_assignees: %{"execution" => phase, "review" => phase},
        deploy_strategy: %{"type" => "manual"},
        deploy_target: "production"
      })

    on_exit(fn ->
      stop_router(task.id)

      case :ets.info(:orchestration_lease_manager) do
        :undefined -> :ok
        _ -> LeaseManager.clear(task.id)
      end
    end)

    task
  end

  defp block!(f, kind, %Stage{} = named) do
    record = Tasks.get_task_record(f.task.id)

    case kind do
      :no_cause ->
        {:ok, _} = Tasks.transition_task_status(record, "blocked")

      :safety_net ->
        {:ok, _} =
          Tasks.stamp_blocked_reason(record, "Stage safety-net exceeded (test)",
            cause: %{
              kind: "execution.safety_net_fired",
              stage_id: named.id,
              runtime_id: f.runtime_id
            }
          )

      :no_ack ->
        {:ok, _} =
          Tasks.stamp_blocked_reason(record, "No ack within 300s (test)",
            cause: %{
              kind: "execution.no_ack_timeout",
              stage_id: named.id,
              runtime_id: f.runtime_id
            }
          )
    end

    assert status(f) == "blocked"
    :ok
  end

  defp needs_human_blocker!(f, %Stage{} = stage) do
    assert {:ok, %{blocked: true}} =
             ToolSurface.execute(
               "report_blocker",
               %{
                 "task_id" => f.task.id,
                 "stage_id" => stage.id,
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

  # Pass the stage's only validation; the engine passes the stage and starts
  # the next pending one in the same transaction.
  defp pass_stage!(%Stage{id: stage_id}) do
    [validation] = Tasks.list_validations(stage_id)

    {:ok, _passed} =
      PlanEngine.evaluate_validation(validation.id, %{
        status: "passed",
        evaluated_by: "test",
        evidence: %{"summary" => "green"}
      })

    :ok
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
        Platform.Orchestration.TaskRouter.current_status(f.task.id)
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

  defp status(f), do: Tasks.get_task_record(f.task.id).status

  defp cause(f), do: (Tasks.get_task_record(f.task.id).metadata || %{})["blocked_cause"]

  defp stage_status(%Stage{id: id}), do: Repo.get!(Stage, id).status

  defp ordered_stages(f) do
    Repo.all(from(s in Stage, where: s.plan_id == ^f.plan.id, order_by: [asc: s.position]))
  end

  defp moves_out_of_blocked(f) do
    f.task.id
    |> PhaseTransitions.list_for_task()
    |> Enum.filter(&(&1.from_status == "blocked"))
  end

  defp open_hold?(f) do
    f.task.id
    |> RuntimeSupervision.current_lease_for_stage(f.build.id)
    |> RuntimeSupervision.needs_human_hold?()
  end

  defp assert_cleared!(f, expected_status) do
    assert status(f) == expected_status
    assert cause(f) == nil, "blocked_cause must be gone once the block is cleared"

    # The move out of `blocked` is the engine's, not a person's.
    assert [move] = moves_out_of_blocked(f)
    assert move.to_status == expected_status
    assert move.actor_kind == "system"
    assert move.via == @via
  end

  defp assert_still_blocked!(f) do
    assert status(f) == "blocked"
    assert moves_out_of_blocked(f) == []
  end
end
