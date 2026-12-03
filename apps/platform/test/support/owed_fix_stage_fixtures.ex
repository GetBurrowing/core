defmodule Platform.OwedFixStageFixtures do
  @moduledoc """
  Fixtures and observations for task 01a19f54 stage 3 (catching up owed fix
  stages), shared by the driven trigger test and the selection/sweep test.

  Everything here goes through functions that existed BEFORE that stage, so
  the driven test file compiles, and fails on behaviour, without the fix.

  ## The stranded shape

  `stranded!/2` builds a task whose current plan ends in a FAILED behavioural
  gate with nothing pending: the gate fails while the task is `blocked` with
  no cause, which settles nothing. `rewrite!/2` then puts the row into the
  status a test needs with a raw `UPDATE`, so no trigger fires on the way.
  """

  import Ecto.Query
  import ExUnit.Assertions

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Federation.ToolSurface
  alias Platform.Orchestration.{ExecutionLease, RuntimeEvent, RuntimeSupervision}
  alias Platform.Orchestration.{TaskRouter, TaskRouterWatcher}
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{PlanEngine, Stage, Task, Validation}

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

  def genuine, do: @genuine
  def unrunnable, do: @unrunnable

  # ── actors ─────────────────────────────────────────────────────────────

  @doc "A user, a project, and one agent with a linked runtime."
  def context! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "owed_fix_#{n}@example.com",
        name: "Owed Fix",
        oidc_sub: "oidc-owed-fix-#{n}"
      })

    {agent, runtime_id} = agent_with_runtime!(user, "exec")
    {:ok, project} = Tasks.create_project(%{name: "Owed Fix #{n}"})

    %{user: user, project: project, agent: agent, runtime_id: runtime_id}
  end

  @doc "A second agent with its own runtime, owned by `user`."
  def agent_with_runtime!(user, label) do
    n = System.unique_integer([:positive])

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{slug: "owed-fix-#{label}-#{n}", name: "Owed Fix", status: "active"})
      |> Repo.insert()

    {:ok, runtime} = Federation.register_runtime(user.id, %{runtime_id: "owed-fix-rt-#{n}"})
    {:ok, activated, _raw_token} = Federation.activate_runtime(runtime)
    {:ok, _linked} = Federation.link_agent(activated, agent)

    {agent, activated.runtime_id}
  end

  # ── fixture ────────────────────────────────────────────────────────────

  @doc """
  An agent-assigned task with an approved plan: passed implementation
  stage(s) and a RUNNING behavioural gate hosting two e2e_behavior cases.

    * `:block` - `:none`, `:no_cause`, `:safety_net` (cause names the gate)
      or `:no_ack`. A blocked task is moved to `in_review` first.
    * `:hold` - the runtime files `report_blocker(needs_human: true)` on the
      gate stage after the block.
    * `:rounds_spent` - review rounds already spent.
    * `:impl_stages` - passed implementation stages before the gate (1).
    * `:review_agent` - a DIFFERENT agent for the review phase.
    * `:project` - a project other than the context's.
  """
  def build!(ctx, opts \\ []) do
    block = Keyword.get(opts, :block, :none)
    impl_stages = Keyword.get(opts, :impl_stages, 1)
    project = Keyword.get(opts, :project, ctx.project)
    review_agent = Keyword.get(opts, :review_agent, ctx.agent)

    execution = %{"assignee_id" => ctx.agent.id, "assignee_type" => "agent"}
    review = %{"assignee_id" => review_agent.id, "assignee_type" => "agent"}

    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Owed fix #{System.unique_integer([:positive])}",
        status: "in_progress",
        assignee_id: ctx.agent.id,
        assignee_type: "agent",
        phase_assignees: %{"execution" => execution, "review" => review},
        deploy_strategy: %{"type" => "manual"},
        deploy_target: "production"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})

    for position <- 1..impl_stages do
      {:ok, stage} =
        Tasks.create_stage(%{plan_id: plan.id, position: position, name: "Build #{position}"})

      {:ok, running} = Tasks.transition_stage(stage, "running")
      {:ok, _passed} = Tasks.transition_stage(running, "passed")
    end

    {:ok, gate} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        position: impl_stages + 1,
        name: "Task-level review"
      })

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

    block!(f, block)
    if Keyword.get(opts, :hold, false), do: needs_human_blocker!(f)
    f
  end

  @doc """
  `build!/2` blocked with no cause, then the gate failed with `:evidence`
  (`fail: :all` fails both cases): the stranded shape, still `blocked`,
  nothing opened. Other `opts` go to `build!/2`.
  """
  def stranded!(ctx, opts \\ []) do
    {evidence, opts} = Keyword.pop(opts, :evidence, @genuine)
    {which, opts} = Keyword.pop(opts, :fail, :one)
    f = build!(ctx, Keyword.put_new(opts, :block, :no_cause))
    fail_gate!(f, evidence, which)

    assert remediation_stages(f) == [], "fixture: the failure must have opened nothing"
    assert Repo.get!(Stage, f.gate.id).status == "failed", "fixture: the gate must be failed"
    assert status(f) == "blocked"
    f
  end

  @doc """
  Raw `UPDATE` of the task row: no changeset, no hook, no broadcast.
  `:in_progress`, `:safety_net` (blocked, cause names the gate), or a
  keyword list of columns.
  """
  def rewrite!(f, :in_progress), do: rewrite!(f, status: "in_progress")

  def rewrite!(f, :safety_net) do
    cause = %{
      "kind" => "execution.safety_net_fired",
      "stage_id" => f.gate.id,
      "runtime_id" => f.runtime_id,
      "prior_status" => "in_review"
    }

    metadata = Map.put(Tasks.get_task_record(f.task.id).metadata || %{}, "blocked_cause", cause)
    rewrite!(f, status: "blocked", metadata: metadata)
  end

  def rewrite!(f, columns) when is_list(columns) do
    {1, _} = Repo.update_all(from(t in Task, where: t.id == ^f.task.id), set: columns)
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

  @doc "The runtime files `report_blocker(needs_human: true)` on the gate."
  def needs_human_blocker!(f) do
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

    assert open_hold?(f)
    :ok
  end

  @doc """
  A NEWER live lease on the gate stage from another runtime, on top of
  whatever lease is already there. With a `needs_human` hold underneath it,
  this is the "older hold under a newer lease" shape.
  """
  def newer_active_lease!(f) do
    now = DateTime.utc_now()

    %ExecutionLease{}
    |> ExecutionLease.changeset(%{
      task_id: f.task.id,
      stage_id: f.gate.id,
      phase: "review",
      runtime_id: "owed-fix-other-rt-#{System.unique_integer([:positive])}",
      status: "active",
      started_at: now,
      expires_at: DateTime.add(now, 3600, :second)
    })
    |> Repo.insert!()
  end

  # ── drivers ────────────────────────────────────────────────────────────

  @doc """
  One case fails with `evidence`, the other passes (a gate only moves to
  `failed` once every case has a ruling). `:all` fails both.
  """
  def fail_gate!(f, evidence, which \\ :one) do
    [first, second] = f.validations

    {:ok, _failed} =
      PlanEngine.evaluate_validation(first.id, %{
        status: "failed",
        evaluated_by: "test",
        evidence: evidence
      })

    {:ok, _other} =
      case which do
        :one ->
          PlanEngine.evaluate_validation(second.id, %{
            status: "passed",
            evaluated_by: "test",
            evidence: %{"observed" => "this case held"}
          })

        :all ->
          PlanEngine.evaluate_validation(second.id, %{
            status: "failed",
            evaluated_by: "test",
            evidence: evidence
          })
      end

    :ok
  end

  def start_router!(f) do
    {:ok, pid} =
      TaskRouter.start_link(task_id: f.task.id, assignee: %{type: :federated, id: f.runtime_id})

    TaskRouter.current_status(f.task.id)
    pid
  end

  def stop_router(task_id) do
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

  @doc """
  Drain the watcher and the task's router, then collect every attention
  prompt delivered to the subscribed runtime topics inside a fixed window,
  as `{topic, content}`. "No second dispatch" is an absence claim and is
  only provable against a window.
  """
  def observe(f) do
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
      %Phoenix.Socket.Broadcast{
        topic: topic,
        event: "attention",
        payload: %{message: %{content: content}}
      }
      when is_binary(content) ->
        collect_attention(deadline, [{topic, content} | acc])

      %Phoenix.Socket.Broadcast{event: "attention"} ->
        collect_attention(deadline, acc)
    after
      remaining -> Enum.reverse(acc)
    end
  end

  def drain_attention do
    receive do
      %Phoenix.Socket.Broadcast{event: "attention"} -> drain_attention()
    after
      200 -> :ok
    end
  end

  def status(f), do: Tasks.get_task_record(f.task.id).status
  def rounds(f), do: Tasks.get_task_record(f.task.id).review_round_count

  def ordered_stages(f) do
    Repo.all(from(s in Stage, where: s.plan_id == ^f.plan.id, order_by: [asc: s.position]))
  end

  def remediation_stages(f) do
    Enum.filter(ordered_stages(f), &(&1.name == PlanEngine.remediation_stage_name()))
  end

  def runtime_events(f) do
    Repo.all(from(e in RuntimeEvent, where: e.task_id == ^f.task.id))
  end

  def blocked_events(f) do
    Enum.filter(runtime_events(f), &(&1.event_type == "execution.blocked"))
  end

  @doc "Does the engine's own predicate see a hold on the gate (newest lease)?"
  def open_hold?(f) do
    f.task.id
    |> RuntimeSupervision.current_lease_for_stage(f.gate.id)
    |> RuntimeSupervision.needs_human_hold?()
  end

  @doc "Is ANY blocked needs_human lease row open on the gate stage?"
  def hold_row_open?(f) do
    Repo.exists?(
      from(l in ExecutionLease,
        where: l.task_id == ^f.task.id and l.stage_id == ^f.gate.id and l.status == "blocked",
        where: fragment("coalesce(? ->> 'needs_human', 'false') = 'true'", l.metadata)
      )
    )
  end

  @doc "Everything a write to the task or its plan would change."
  def snapshot(f) do
    record = Tasks.get_task_record(f.task.id)

    %{
      status: record.status,
      review_round_count: record.review_round_count,
      deleted_at: record.deleted_at,
      stages: Enum.map(ordered_stages(f), &{&1.position, &1.name, &1.status}),
      events: length(runtime_events(f))
    }
  end

  @doc """
  The whole "one fix stage was opened and handed to an executor" end state:
  one fix stage immediately before the gate, running; the gate pending with
  its ruling archived; the task `in_progress`; `rounds` review rounds; and
  exactly one dispatch for the fix stage, on `topic` when given.
  """
  def assert_fix_stage_opened!(f, contents, opts \\ []) do
    rounds = Keyword.get(opts, :rounds, 1)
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
    assert record.review_round_count == rounds

    dispatches = Enum.filter(contents, fn {_topic, c} -> c =~ ~s(stage_id="#{fix.id}") end)

    assert length(dispatches) == 1,
           "expected exactly one execution dispatch for the fix stage, got " <>
             "#{length(dispatches)} (of #{length(contents)} attention prompts in the window)"

    case Keyword.get(opts, :topic) do
      nil -> :ok
      topic -> assert [{^topic, _}] = dispatches
    end

    fix
  end

  @doc "The gate is failed, no fix stage exists, and `rounds` were spent."
  def assert_nothing_opened!(f, opts \\ []) do
    assert remediation_stages(f) == []
    assert Repo.get!(Stage, f.gate.id).status == "failed"
    assert rounds(f) == Keyword.get(opts, :rounds, 0)
  end
end
