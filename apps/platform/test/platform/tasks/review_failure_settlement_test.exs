defmodule Platform.Tasks.ReviewFailureSettlementTest do
  @moduledoc """
  Task 01a19f54 stage 1: `ReviewFailureSettlement.settle/2` called directly.

  The driven cases (a gate failed through `PlanEngine.evaluate_validation/2`)
  live in `test/platform/orchestration/review_failure_settlement_trigger_test.exs`.
  This file holds what needs the function itself: idempotence (T3), the
  no-op table, and the catch-up trigger.

  ## The fixture is CONSTRUCTED, and why

  A gate failed through the engine is settled by the engine's own seam before
  the test can call anything. To hand `settle/2` an unsettled failed gate the
  rows are written directly, the same way `plan_engine_remediation_test.exs`
  builds its failed gate.

  ## T3 and the re-read under the lock

  `settle_snapshot/2` takes a snapshot the caller already read. The stale
  cases read a snapshot, let a first settlement commit, and then hand the
  stale snapshot in: the answer must be a no-op decided on the re-read, not
  a second settlement decided on the snapshot.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Orchestration.RuntimeEvent
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{Plan, PlanEngine, ReviewFailureSettlement, Stage, Validation}

  @payload %{
    "setup" => "A task sits at its behavioural review gate.",
    "actions" => "Fail one behavioural check.",
    "expected" => "A fix stage is opened in front of the gate."
  }

  @genuine %{"observed" => "The button does nothing."}
  @unrunnable %{"disposition" => "could_not_evaluate", "reason" => "dev server would not boot"}

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})
    {:ok, project} = Tasks.create_project(%{name: "Settle #{System.unique_integer([:positive])}"})
    %{project: project}
  end

  # ── T3 ─────────────────────────────────────────────────────────────────

  describe "T3: idempotence" do
    test "twice in sequence: one fix stage, one round", ctx do
      f = build!(ctx)

      assert {:remediated, %Stage{status: "running"} = fix, 1} =
               ReviewFailureSettlement.settle(f.gate.id)

      assert {:noop, :gate_not_failed} = ReviewFailureSettlement.settle(f.gate.id)

      assert [%{id: id}] = remediation_stages(f)
      assert id == fix.id
      assert round_count(f) == 1
    end

    test "twice concurrently: one fix stage, one round", ctx do
      f = build!(ctx)
      parent = self()

      tasks =
        for _ <- 1..2 do
          Task.async(fn ->
            send(parent, {:ready, self()})

            receive do
              :go -> ReviewFailureSettlement.settle(f.gate.id)
            end
          end)
        end

      pids =
        for _ <- 1..2 do
          assert_receive {:ready, pid}
          pid
        end

      Enum.each(pids, &send(&1, :go))
      results = Task.await_many(tasks, 15_000)

      assert Enum.count(results, &match?({:remediated, _, 1}, &1)) == 1,
             "expected exactly one caller to settle, got: #{inspect(results)}"

      assert Enum.count(results, &match?({:noop, _}, &1)) == 1,
             "expected the other caller to be a no-op, got: #{inspect(results)}"

      assert [_one] = remediation_stages(f)
      assert round_count(f) == 1
    end

    test "a snapshot that went stale settles nothing (safety-net block)", ctx do
      f = build!(ctx, block: :safety_net)
      assert {:owed, stale} = ReviewFailureSettlement.read(f.gate.id)
      assert stale.task.status == "blocked"

      assert {:remediated, _fix, 1} = ReviewFailureSettlement.settle(f.gate.id)
      assert Tasks.get_task_record(f.task.id).status == "in_progress"

      assert {:noop, :gate_not_failed} = ReviewFailureSettlement.settle_snapshot(stale)

      assert [_one] = remediation_stages(f)
      assert round_count(f) == 1
    end

    test "a snapshot that went stale settles nothing (in_progress)", ctx do
      f = build!(ctx)
      assert {:owed, stale} = ReviewFailureSettlement.read(f.gate.id)

      assert {:remediated, _fix, 1} = ReviewFailureSettlement.settle(f.gate.id)
      assert {:noop, :gate_not_failed} = ReviewFailureSettlement.settle_snapshot(stale)

      assert [_one] = remediation_stages(f)
      assert round_count(f) == 1
    end

    test "a stale snapshot of an un-runnable gate raises no second blocker", ctx do
      f = build!(ctx, block: :safety_net, evidence: @unrunnable)
      assert {:owed, stale} = ReviewFailureSettlement.read(f.gate.id)

      assert {:unrunnable, "dev server would not boot"} =
               ReviewFailureSettlement.settle(f.gate.id)

      assert [_one] = blocked_events(f)

      assert {:noop, :needs_human_hold} = ReviewFailureSettlement.settle_snapshot(stale)

      assert [event] = blocked_events(f), "a stale caller must not raise a second blocker"
      assert event.payload["needs_human"] == true
      assert event.payload["stage_id"] == f.gate.id
      assert remediation_stages(f) == []
      assert round_count(f) == 0
      assert Tasks.get_task_record(f.task.id).status == "blocked"
    end
  end

  # ── the catch-up trigger ───────────────────────────────────────────────

  describe "trigger: :catch_up" do
    test "an un-runnable gate writes nothing at all", ctx do
      f = build!(ctx, block: :safety_net, evidence: @unrunnable)

      assert {:unrunnable, _reason} =
               ReviewFailureSettlement.settle(f.gate.id, trigger: :catch_up)

      assert blocked_events(f) == []
      assert remediation_stages(f) == []
      assert round_count(f) == 0
      assert Tasks.get_task_record(f.task.id).status == "blocked"
    end

    test "CONTROL: the same gate with the gate_failure trigger raises the blocker", ctx do
      f = build!(ctx, block: :safety_net, evidence: @unrunnable)

      assert {:unrunnable, _reason} = ReviewFailureSettlement.settle(f.gate.id)
      assert [_one] = blocked_events(f)
    end
  end

  # ── the no-op table ────────────────────────────────────────────────────

  describe "states that are not owed or are held write nothing" do
    test "CONTROL: the unmodified fixture is owed", ctx do
      f = build!(ctx)
      assert {:owed, %{failed: [_]}} = ReviewFailureSettlement.read(f.gate.id)
    end

    test "an unknown or malformed stage id", _ctx do
      assert {:noop, :stage_not_found} = ReviewFailureSettlement.settle(Ecto.UUID.generate())
      assert {:noop, :stage_not_found} = ReviewFailureSettlement.settle("not-a-uuid")
    end

    test "a gate that is not failed", ctx do
      f = build!(ctx)
      f.gate |> Stage.changeset(%{status: "running"}) |> Repo.update!()
      assert_noop!(f, :gate_not_failed)
    end

    test "a failed stage with no failed e2e_behavior validation", ctx do
      f = build!(ctx)

      Repo.update_all(from(v in Validation, where: v.stage_id == ^f.gate.id),
        set: [kind: "test_pass"]
      )

      assert_noop!(f, :no_failed_gate_validations)
    end

    test "a failed gate on a superseded plan while a newer plan is current", ctx do
      f = build!(ctx)
      f.plan |> Ecto.Changeset.change(%{status: "superseded"}) |> Repo.update!()
      {:ok, _newer} = Tasks.create_plan(%{task_id: f.task.id, status: "approved", version: 2})
      assert_noop!(f, :not_current_plan)
    end

    test "a plan that still has a pending stage", ctx do
      f = build!(ctx)
      {:ok, _} = Tasks.create_stage(%{plan_id: f.plan.id, position: 3, name: "Follow-up"})
      assert_noop!(f, :open_stage)
    end

    for status <- ~w(in_review done cancelled backlog planning deploying) do
      test "a task at #{status}", ctx do
        f = build!(ctx)

        Repo.update_all(from(t in Platform.Tasks.Task, where: t.id == ^f.task.id),
          set: [status: unquote(status)]
        )

        assert_noop!(f, {:held, unquote(status)})
      end
    end

    test "a task blocked with no cause", ctx do
      f = build!(ctx, block: :no_cause)
      assert_noop!(f, {:held, "blocked"})
    end

    test "a task blocked by the no-ack alarm", ctx do
      f = build!(ctx, block: :no_ack)
      assert_noop!(f, {:held, "blocked"})
    end

    test "a soft-deleted task", ctx do
      f = build!(ctx)

      Repo.update_all(from(t in Platform.Tasks.Task, where: t.id == ^f.task.id),
        set: [deleted_at: DateTime.utc_now()]
      )

      assert_noop!(f, {:held, "deleted"})
    end
  end

  # ── fixture ────────────────────────────────────────────────────────────

  # An `in_progress` task, approved plan, one passed implementation stage and
  # a FAILED gate with one failed e2e_behavior case, written directly.
  defp build!(ctx, opts \\ []) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: ctx.project.id,
        title: "Settle #{System.unique_integer([:positive])}",
        status: "in_progress",
        deploy_strategy: %{"type" => "manual"},
        deploy_target: "production"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})
    {:ok, build} = Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Build"})
    {:ok, running} = Tasks.transition_stage(build, "running")
    {:ok, _passed} = Tasks.transition_stage(running, "passed")

    {:ok, gate} = Tasks.create_stage(%{plan_id: plan.id, position: 2, name: "Task-level review"})

    {:ok, validation} =
      Tasks.create_validation(%{
        stage_id: gate.id,
        kind: "e2e_behavior",
        evaluation_payload: @payload
      })

    validation
    |> Validation.changeset(%{
      status: "failed",
      evidence: Keyword.get(opts, :evidence, @genuine),
      evaluated_by: "review_gate",
      evaluated_at: DateTime.utc_now()
    })
    |> Repo.update!()

    gate =
      gate
      |> Stage.changeset(%{status: "failed", started_at: DateTime.utc_now()})
      |> Repo.update!()

    f = %{task: task, plan: plan, gate: gate, validation: validation}
    block!(f, Keyword.get(opts, :block, :none))
    f
  end

  defp block!(_f, :none), do: :ok

  defp block!(f, :no_cause) do
    {:ok, _} = Tasks.transition_task_status(Tasks.get_task_record(f.task.id), "blocked")
    :ok
  end

  defp block!(f, kind) when kind in [:safety_net, :no_ack] do
    cause_kind =
      case kind do
        :safety_net -> "execution.safety_net_fired"
        :no_ack -> "execution.no_ack_timeout"
      end

    {:ok, _} =
      Tasks.stamp_blocked_reason(Tasks.get_task_record(f.task.id), "blocked (test)",
        cause: %{kind: cause_kind, stage_id: f.gate.id, runtime_id: "runtime-settle-test"}
      )

    :ok
  end

  # ── observations ───────────────────────────────────────────────────────

  defp assert_noop!(f, reason) do
    before = snapshot_rows(f)
    assert {:noop, ^reason} = ReviewFailureSettlement.settle(f.gate.id)
    assert snapshot_rows(f) == before, "a no-op must write nothing"
  end

  defp snapshot_rows(f) do
    task = Tasks.get_task_record(f.task.id)

    %{
      task: {task.status, task.review_round_count, task.updated_at, task.metadata},
      plan: Repo.get!(Plan, f.plan.id).status,
      stages:
        Repo.all(
          from(s in Stage,
            where: s.plan_id == ^f.plan.id,
            order_by: [asc: s.position],
            select: {s.position, s.name, s.status}
          )
        ),
      events: length(blocked_events(f))
    }
  end

  defp remediation_stages(f) do
    name = PlanEngine.remediation_stage_name()
    Repo.all(from(s in Stage, where: s.plan_id == ^f.plan.id and s.name == ^name))
  end

  defp round_count(f), do: Tasks.get_task_record(f.task.id).review_round_count

  defp blocked_events(f) do
    Repo.all(
      from(e in RuntimeEvent,
        where: e.task_id == ^f.task.id and e.event_type == "execution.blocked"
      )
    )
  end
end
