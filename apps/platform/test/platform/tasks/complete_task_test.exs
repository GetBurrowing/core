defmodule Platform.Tasks.CompleteTaskTest do
  @moduledoc """
  `Platform.Tasks.complete_task/3` (task 01a23eab stage 1): marking a task
  `done` while checks are still unpassed.

  What is pinned here:

    * the transition row carries the caller's actor and `via`;
    * an unpassed gate KEEPS its status (pending / running / failed) and gains
      `evidence["left"]`; it is never `passed` and never `skipped`;
    * a refused call (wrong status, stale base) writes nothing at all;
    * the task's router is stopped and its execution and review leases are
      abandoned;
    * a left gate cannot be re-ruled through `PlanEngine.evaluate_validation/2`
      or the MCP `validation_pass` tool.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.Federation.ToolSurface
  alias Platform.Orchestration.{ExecutionLease, LeaseManager, TaskRouterSupervisor}
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{PhaseTransition, PhaseTransitions, PlanEngine, Task, Validation}

  @e2e_payload %{
    "setup" => "seed a task",
    "actions" => "open it",
    "expected" => "it renders"
  }

  setup do
    {:ok, project} = Tasks.create_project(%{name: "Complete Task #{System.unique_integer()}"})
    %{project: project, user_id: Ecto.UUID.generate()}
  end

  # A task walked to `in_review`, with a current plan carrying one gate in
  # each status that matters.
  defp in_review_task(project) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Complete Task #{System.unique_integer([:positive])}",
        deploy_target: "production"
      })

    {:ok, task} = Tasks.transition_task_status(task, "in_progress")
    {:ok, task} = Tasks.transition_task_status(task, "in_review")

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

    {:ok, s1} =
      Tasks.create_stage(%{plan_id: plan.id, name: "Build", position: 1, status: "passed"})

    {:ok, s2} =
      Tasks.create_stage(%{plan_id: plan.id, name: "Review", position: 2, status: "running"})

    passed = validation!(s1, "test_pass", "passed", %{"result" => "ok"})
    pending = validation!(s1, "pr_merged", "pending", %{"pr_url" => "prior-evidence"})
    failed = validation!(s2, "ci_passed", "failed", %{"run" => "red"})

    running =
      validation!(s2, "e2e_behavior", "running", %{}, evaluation_payload: @e2e_payload)

    %{
      task: Repo.get!(Task, task.id),
      passed: passed,
      pending: pending,
      failed: failed,
      running: running
    }
  end

  defp validation!(stage, kind, status, evidence, extra \\ []) do
    attrs =
      Map.merge(
        %{stage_id: stage.id, kind: kind, status: status, evidence: evidence},
        Map.new(extra)
      )

    {:ok, v} = Tasks.create_validation(attrs)
    v
  end

  defp reload(%Validation{id: id}), do: Repo.get!(Validation, id)

  defp transitions(task_id) do
    Repo.all(from(t in PhaseTransition, where: t.task_id == ^task_id, select: t.id))
  end

  defp agent!(name) do
    n = System.unique_integer([:positive])
    Repo.insert!(%Agent{slug: "complete-#{n}", name: "#{name} #{n}", status: "active"})
  end

  describe "in_review -> done" do
    test "writes one transition row carrying via, actor_kind and actor_id", %{
      project: project,
      user_id: user_id
    } do
      %{task: task} = in_review_task(project)
      before = transitions(task.id)

      assert {:ok, %Task{status: "done"}, %{left: left}} =
               Tasks.complete_task(task, {:user, user_id},
                 via: "task_panel",
                 from_statuses: ["in_review"]
               )

      assert length(left) == 3

      new_rows = transitions(task.id) -- before
      assert [_one] = new_rows

      row = task.id |> PhaseTransitions.list_for_task() |> Enum.find(&(&1.to_status == "done"))
      assert row.from_status == "in_review"
      assert row.via == "task_panel"
      assert row.actor_kind == "user"
      assert row.actor_id == user_id
      assert Repo.get!(Task, task.id).status == "done"
    end

    test "an unpassed gate keeps its status and gains evidence.left; a passed gate is untouched",
         %{project: project, user_id: user_id} do
      fx = in_review_task(project)

      assert {:ok, _task, %{left: left}} =
               Tasks.complete_task(fx.task, {:user, user_id}, via: "task_panel")

      pending = reload(fx.pending)
      failed = reload(fx.failed)
      running = reload(fx.running)
      passed = reload(fx.passed)

      # Status columns: never passed, never skipped.
      assert pending.status == "pending"
      assert failed.status == "failed"
      assert running.status == "running"

      assert %{
               "as" => "pending",
               "actor_kind" => "user",
               "actor_id" => ^user_id,
               "via" => "task_panel",
               "at" => at
             } = pending.evidence["left"]

      assert {:ok, _, _} = DateTime.from_iso8601(at)
      assert failed.evidence["left"]["as"] == "failed"
      # Running is left as pending.
      assert running.evidence["left"]["as"] == "pending"

      # Untouched.
      assert passed.status == "passed"
      assert passed.evidence == fx.passed.evidence
      refute Map.has_key?(passed.evidence, "left")

      assert Enum.sort(Enum.map(left, &{&1.validation_id, &1.as})) ==
               Enum.sort([
                 {fx.pending.id, "pending"},
                 {fx.failed.id, "failed"},
                 {fx.running.id, "pending"}
               ])

      # No validation on the plan reads as met unless it passed before.
      statuses = Enum.map([pending, failed, running], & &1.status)
      refute "passed" in statuses
      refute "skipped" in statuses
    end

    test "prior evidence keys survive the merge", %{project: project, user_id: user_id} do
      fx = in_review_task(project)

      assert {:ok, _, _} = Tasks.complete_task(fx.task, {:user, user_id}, via: "task_panel")

      assert reload(fx.pending).evidence["pr_url"] == "prior-evidence"
      assert reload(fx.failed).evidence["run"] == "red"
    end
  end

  describe "refusals write nothing" do
    test "from_statuses [in_review] against a deploying task returns status_changed", %{
      project: project,
      user_id: user_id
    } do
      fx = in_review_task(project)
      {:ok, deploying} = Tasks.transition_task_status(fx.task, "deploying")
      before = transitions(deploying.id)
      deploying = Repo.get!(Task, deploying.id)

      assert {:error, {:status_changed, "deploying"}} =
               Tasks.complete_task(deploying, {:user, user_id},
                 via: "task_panel",
                 from_statuses: ["in_review"]
               )

      after_task = Repo.get!(Task, deploying.id)
      assert after_task.status == "deploying"
      assert after_task.updated_at == deploying.updated_at
      assert transitions(deploying.id) == before

      for v <- [fx.pending, fx.failed, fx.running, fx.passed] do
        fresh = reload(v)
        assert fresh.status == v.status
        assert fresh.evidence == v.evidence
      end
    end

    test "a stale in_review struct cannot reach a task that moved to deploying", %{
      project: project,
      user_id: user_id
    } do
      # The caller still holds the in_review struct it rendered; the row moved
      # underneath it. The re-read under FOR UPDATE is what decides.
      fx = in_review_task(project)
      {:ok, _} = Tasks.transition_task_status(fx.task, "deploying")

      assert {:error, {:status_changed, "deploying"}} =
               Tasks.complete_task(fx.task, {:user, user_id},
                 via: "task_panel",
                 from_statuses: ["in_review"]
               )

      assert Repo.get!(Task, fx.task.id).status == "deploying"
      refute Map.has_key?(reload(fx.pending).evidence, "left")
    end

    test "a stale base writes no stamp and no transition", %{project: project, user_id: user_id} do
      fx = in_review_task(project)
      stale_base = DateTime.add(fx.task.updated_at, -60, :second)
      before = transitions(fx.task.id)

      assert {:error, {:stale_base, %{base_updated_at: ^stale_base}}} =
               Tasks.complete_task(fx.task, {:agent, Ecto.UUID.generate()},
                 via: "mcp_task_complete",
                 base_updated_at: stale_base
               )

      assert Repo.get!(Task, fx.task.id).status == "in_review"
      assert transitions(fx.task.id) == before

      for v <- [fx.pending, fx.failed, fx.running] do
        fresh = reload(v)
        assert fresh.status == v.status
        refute Map.has_key?(fresh.evidence, "left")
      end
    end

    test "a matching base completes", %{project: project} do
      fx = in_review_task(project)

      assert {:ok, %Task{status: "done"}, _} =
               Tasks.complete_task(fx.task, {:agent, Ecto.UUID.generate()},
                 via: "mcp_task_complete",
                 base_updated_at: fx.task.updated_at
               )
    end
  end

  describe "agent release" do
    setup %{project: project} do
      Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})

      {:ok, task} =
        Tasks.create_task(%{project_id: project.id, title: "Release #{System.unique_integer()}"})

      {:ok, task} = Tasks.transition_task_status(task, "in_progress")
      {:ok, task} = Tasks.transition_task_status(task, "in_review")

      on_exit(fn ->
        _ = TaskRouterSupervisor.stop_assignment(task.id)

        case :ets.info(:orchestration_lease_manager) do
          :undefined -> :ok
          _ -> LeaseManager.clear(task.id)
        end
      end)

      %{task: Repo.get!(Task, task.id)}
    end

    test "abandons the review and execution leases and stops the router", %{
      task: task,
      user_id: user_id
    } do
      assignee = %{type: :federated, id: "runtime-complete-#{System.unique_integer([:positive])}"}
      {:ok, router} = TaskRouterSupervisor.start_assignment(task.id, assignee)
      _ = :sys.get_state(router)

      now = DateTime.utc_now()

      leases =
        for phase <- ~w(review execution) do
          Repo.insert!(%ExecutionLease{
            task_id: task.id,
            phase: phase,
            runtime_id: "runtime-#{phase}-#{System.unique_integer([:positive])}",
            status: "active",
            started_at: now,
            expires_at: DateTime.add(now, 3600, :second)
          })
        end

      assert {:ok, _, %{leases_released: released}} =
               Tasks.complete_task(task, {:user, user_id}, via: "task_panel")

      assert released >= 2

      for lease <- leases do
        assert Repo.get!(ExecutionLease, lease.id).status == "abandoned"
      end

      refute Process.alive?(router)
      assert Registry.lookup(Platform.Orchestration.Registry, task.id) == []
    end
  end

  describe "a left gate cannot be re-ruled" do
    test "evaluate_validation refuses it and changes nothing", %{project: project} do
      fx = in_review_task(project)
      assert {:ok, _, _} = Tasks.complete_task(fx.task, {:user, Ecto.UUID.generate()}, via: "x")

      before = reload(fx.pending)

      for status <- ~w(passed failed) do
        assert {:error, :left_when_marked_done} =
                 PlanEngine.evaluate_validation(fx.pending.id, %{
                   status: status,
                   evidence: %{"by" => "leftover agent"}
                 })
      end

      after_v = reload(fx.pending)
      assert after_v.status == "pending"
      assert after_v.evidence == before.evidence
      assert after_v.evaluated_at == before.evaluated_at
    end

    test "a gate without a left stamp still evaluates (positive control)", %{project: project} do
      fx = in_review_task(project)

      assert {:ok, %Validation{status: "passed"}} =
               PlanEngine.evaluate_validation(fx.pending.id, %{status: "passed", evidence: %{}})
    end

    test "the MCP validation_pass path is refused, recoverable, naming the agent and via", %{
      project: project
    } do
      fx = in_review_task(project)
      agent = agent!("Closer")

      assert {:ok, _, _} =
               Tasks.complete_task(fx.task, {:agent, agent.id}, via: "mcp_task_complete")

      assert {:error, %{error: message, recoverable: true, code: "left_when_marked_done"}} =
               ToolSurface.execute(
                 "validation_pass",
                 %{"validation_id" => fx.pending.id},
                 %{agent_id: Ecto.UUID.generate()}
               )

      assert message =~ agent.name
      assert message =~ agent.id
      assert message =~ "mcp_task_complete"
      assert reload(fx.pending).status == "pending"
    end
  end

  describe "unpassed_checks/1" do
    test "lists pending, running and failed checks in stage order with e2e numbering", %{
      project: project
    } do
      fx = in_review_task(project)

      checks = Tasks.unpassed_checks(fx.task.id)

      assert Enum.map(checks, &{&1.validation_id, &1.status, &1.stage_position}) == [
               {fx.pending.id, "pending", 1},
               {fx.failed.id, "failed", 2},
               {fx.running.id, "running", 2}
             ]

      assert Enum.map(checks, & &1.e2e_index) == [nil, nil, 1]
      assert Enum.map(checks, & &1.kind) == ~w(pr_merged ci_passed e2e_behavior)
    end

    test "is empty without a current plan", %{project: project} do
      {:ok, task} = Tasks.create_task(%{project_id: project.id, title: "No plan"})
      assert Tasks.unpassed_checks(task.id) == []
    end
  end
end
