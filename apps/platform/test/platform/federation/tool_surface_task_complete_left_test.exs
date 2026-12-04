defmodule Platform.Federation.ToolSurfaceTaskCompleteLeftTest do
  @moduledoc """
  The MCP `task_complete` tool on `Tasks.complete_task/3` (task 01a23eab
  stage 2).

  task_complete used to write `done` and nothing else: a done task sat beside
  a bare pending gate, and its router and leases stayed alive. It now goes
  through the same domain function as the task panel's Mark Done, so:

    * the transition row still carries via `"mcp_task_complete"` and the
      calling agent;
    * each unpassed gate keeps its status and gains `evidence.left` with
      `actor_kind: "agent"`;
    * a stale base writes no stamp and no row;
    * the review lease is abandoned and the router stopped;
    * a left gate is refused by `validation_evaluate`, recoverably.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.Federation.ToolSurface

  alias Platform.Orchestration.{
    ExecutionLease,
    LeaseManager,
    TaskRouterSupervisor,
    TaskRouterWatcher
  }

  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{PhaseTransition, PhaseTransitions, Task, Validation}

  setup do
    {:ok, project} =
      Tasks.create_project(%{name: "Task Complete Left #{System.unique_integer()}"})

    n = System.unique_integer([:positive])
    agent = Repo.insert!(%Agent{slug: "tc-left-#{n}", name: "Closer #{n}", status: "active"})
    %{project: project, agent: agent}
  end

  # An in_review task whose current plan holds a passed, a pending and a
  # failed gate.
  defp in_review_task(project) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Task Complete Left #{System.unique_integer([:positive])}",
        deploy_target: "production"
      })

    {:ok, task} = Tasks.transition_task_status(task, "in_progress")
    {:ok, task} = Tasks.transition_task_status(task, "in_review")

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

    {:ok, stage} =
      Tasks.create_stage(%{plan_id: plan.id, name: "Review", position: 1, status: "running"})

    %{
      task: Repo.get!(Task, task.id),
      passed: validation!(stage, "test_pass", "passed", %{"result" => "ok"}),
      pending: validation!(stage, "pr_merged", "pending", %{"pr_url" => "prior-evidence"}),
      failed: validation!(stage, "ci_passed", "failed", %{"run" => "red"})
    }
  end

  defp validation!(stage, kind, status, evidence) do
    {:ok, v} =
      Tasks.create_validation(%{
        stage_id: stage.id,
        kind: kind,
        status: status,
        evidence: evidence
      })

    v
  end

  defp reload(%Validation{id: id}), do: Repo.get!(Validation, id)

  defp transitions(task_id) do
    Repo.all(from(t in PhaseTransition, where: t.task_id == ^task_id, select: t.id))
  end

  defp done_row(task_id) do
    task_id |> PhaseTransitions.list_for_task() |> Enum.find(&(&1.to_status == "done"))
  end

  describe "success" do
    test "records the agent and via, stamps unpassed gates as left by the agent, keeps statuses",
         %{project: project, agent: agent} do
      fx = in_review_task(project)

      assert {:ok, envelope} =
               ToolSurface.execute("task_complete", %{"task_id" => fx.task.id}, %{
                 agent_id: agent.id
               })

      assert envelope.status == "done"
      assert envelope.previous_updated_at == fx.task.updated_at
      assert is_integer(envelope.leases_released)

      assert Enum.sort_by(envelope.left, & &1.kind) == [
               %{validation_id: fx.failed.id, kind: "ci_passed", as: "failed"},
               %{validation_id: fx.pending.id, kind: "pr_merged", as: "pending"}
             ]

      row = done_row(fx.task.id)
      assert row.from_status == "in_review"
      assert row.via == "mcp_task_complete"
      assert row.actor_kind == "agent"
      assert row.actor_id == agent.id

      pending = reload(fx.pending)
      assert pending.status == "pending"
      assert pending.evidence["pr_url"] == "prior-evidence"

      assert %{
               "as" => "pending",
               "actor_kind" => "agent",
               "actor_id" => actor_id,
               "via" => "mcp_task_complete"
             } = pending.evidence["left"]

      assert actor_id == agent.id

      failed = reload(fx.failed)
      assert failed.status == "failed"
      assert failed.evidence["left"]["as"] == "failed"
      assert failed.evidence["left"]["actor_kind"] == "agent"

      passed = reload(fx.passed)
      assert passed.status == "passed"
      assert passed.evidence == %{"result" => "ok"}
    end
  end

  describe "refusals write nothing" do
    test "a stale base leaves no stamp and no transition row", %{project: project, agent: agent} do
      fx = in_review_task(project)
      stale = fx.task.updated_at |> DateTime.add(-60, :second) |> DateTime.to_iso8601()
      before = transitions(fx.task.id)

      assert {:error, %{error: "stale_base: " <> _ = message, recoverable: true}} =
               ToolSurface.execute(
                 "task_complete",
                 %{"task_id" => fx.task.id, "base_updated_at" => stale},
                 %{agent_id: agent.id}
               )

      assert message =~ "the task is still 'in_review'"
      assert Repo.get!(Task, fx.task.id).status == "in_review"
      assert transitions(fx.task.id) == before

      for v <- [fx.pending, fx.failed] do
        fresh = reload(v)
        assert fresh.status == v.status
        refute Map.has_key?(fresh.evidence, "left")
      end
    end

    test "a task done is not reachable from keeps the invalid_transition arm", %{
      project: project,
      agent: agent
    } do
      {:ok, task} = Tasks.create_task(%{project_id: project.id, title: "Backlog"})

      assert {:error, %{error: message, recoverable: false, suggestion: suggestion}} =
               ToolSurface.execute("task_complete", %{"task_id" => task.id}, %{
                 agent_id: agent.id
               })

      assert message == "Cannot transition task from 'backlog' to 'done'"
      assert suggestion =~ "Do NOT reach for 'cancelled' here"
      assert Repo.get!(Task, task.id).status == "backlog"
    end
  end

  describe "agent release" do
    setup %{project: project} do
      Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})
      fx = in_review_task(project)

      on_exit(fn ->
        _ = TaskRouterSupervisor.stop_assignment(fx.task.id)

        case :ets.info(:orchestration_lease_manager) do
          :undefined -> :ok
          _ -> LeaseManager.clear(fx.task.id)
        end
      end)

      %{fx: fx}
    end

    test "abandons the review lease and stops the router", %{fx: fx, agent: agent} do
      assignee = %{type: :federated, id: "runtime-tc-#{System.unique_integer([:positive])}"}
      {:ok, router} = TaskRouterSupervisor.start_assignment(fx.task.id, assignee)
      _ = :sys.get_state(router)

      now = DateTime.utc_now()

      lease =
        Repo.insert!(%ExecutionLease{
          task_id: fx.task.id,
          phase: "review",
          runtime_id: "runtime-review-#{System.unique_integer([:positive])}",
          status: "active",
          started_at: now,
          expires_at: DateTime.add(now, 3600, :second)
        })

      assert {:ok, %{leases_released: released}} =
               ToolSurface.execute("task_complete", %{"task_id" => fx.task.id}, %{
                 agent_id: agent.id
               })

      assert released >= 1
      assert Repo.get!(ExecutionLease, lease.id).status == "abandoned"
      refute Process.alive?(router)
    end
  end

  describe "left gates do not bring a router back" do
    # The unmet-validation readers (`HeartbeatScheduler`'s
    # `pending_validations_for_stage/1`, `DispatchPhase.unmet_validations/1`)
    # do not look at task status; they are reached only through a running
    # router. What keeps a done task with left gates from being re-dispatched
    # is the watcher's status filter, pinned here.
    test "the router watcher will not run a done task that still carries left gates", %{
      project: project,
      agent: agent
    } do
      fx = in_review_task(project)
      assigned = fx.task |> Ecto.Changeset.change(assignee_type: "agent", assignee_id: agent.id)
      assigned = Repo.update!(assigned) |> Repo.preload(:project)

      # Positive control: the same task, assigned and in review, would run.
      assert TaskRouterWatcher.should_run?(assigned)
      assert fx.task.id in Enum.map(TaskRouterWatcher.list_should_run_tasks(), & &1.id)

      assert {:ok, %{left: [_ | _]}} =
               ToolSurface.execute("task_complete", %{"task_id" => fx.task.id}, %{
                 agent_id: agent.id
               })

      # Re-assign the done row, so the refusal below can only come from the
      # status filter and not from the done transition clearing the assignee.
      done =
        Task
        |> Repo.get!(fx.task.id)
        |> Ecto.Changeset.change(assignee_type: "agent", assignee_id: agent.id)
        |> Repo.update!()
        |> Repo.preload(:project)

      assert done.status == "done"
      assert reload(fx.pending).status == "pending"

      refute TaskRouterWatcher.should_run?(done)
      refute fx.task.id in Enum.map(TaskRouterWatcher.list_should_run_tasks(), & &1.id)
    end
  end

  describe "a left gate cannot be re-ruled" do
    test "validation_evaluate returns the recoverable refusal and changes nothing", %{
      project: project,
      agent: agent
    } do
      fx = in_review_task(project)

      assert {:ok, _} =
               ToolSurface.execute("task_complete", %{"task_id" => fx.task.id}, %{
                 agent_id: agent.id
               })

      before = reload(fx.pending)

      assert {:error, %{error: message, recoverable: true, code: "left_when_marked_done"}} =
               ToolSurface.execute(
                 "validation_evaluate",
                 %{"validation_id" => fx.pending.id, "status" => "passed"},
                 %{agent_id: Ecto.UUID.generate()}
               )

      assert message =~ agent.name
      assert message =~ "mcp_task_complete"

      after_v = reload(fx.pending)
      assert after_v.status == "pending"
      assert after_v.evidence == before.evidence
    end
  end
end

