defmodule Platform.Tasks.SafetyNetBlockClearTest do
  @moduledoc """
  Task 01a19f54 stage 2: `SafetyNetBlockClear` called directly.

  The driven cases (a stage passed through `PlanEngine.evaluate_validation/2`)
  live in `test/platform/orchestration/safety_net_block_clear_trigger_test.exs`.
  This file holds what needs the function itself: the compare-and-set guard
  (S6), the skip table, and the target status.

  ## The fixture is CONSTRUCTED, and why

  A stage passed through the engine has its block cleared by the engine's own
  seam before the test can call anything. To hand `clear/2` a passed stage
  whose task is still blocked, the stage is passed with
  `Tasks.transition_stage/2`, which is not the engine's seam.

  ## S6 and the stale read

  `clear/2` takes a task the caller already read. The S6 cases read it, let
  another writer move the task, and then hand the stale struct in. The stale
  struct still says "safety-net blocked on this stage", so every check
  passes and the only thing that can stop the write is the compare-and-set.
  Each S6 case is preceded by a control showing the same call on a FRESH
  read does clear.
  """

  use Platform.DataCase, async: false

  alias Platform.Orchestration.ExecutionSpace
  alias Platform.Tasks
  alias Platform.Tasks.{BlockKind, PhaseTransitions, SafetyNetBlockClear, Stage, TransitionActor}

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})

    {:ok, project} =
      Tasks.create_project(%{name: "Net Clear Unit #{System.unique_integer([:positive])}"})

    %{project: project}
  end

  # ── S6 ─────────────────────────────────────────────────────────────────

  describe "S6: compare-and-set" do
    test "CONTROL: a fresh read clears", ctx do
      f = build!(ctx)
      fresh = Tasks.get_task_record(f.task.id)

      assert {:cleared, cleared} = SafetyNetBlockClear.clear(fresh, f.build)
      assert cleared.status == "in_progress"
      assert status(f) == "in_progress"
      assert cause(f) == nil
      assert [%{to_status: "in_progress", actor_kind: "system"}] = cleared_moves(f)
    end

    test "the task is unblocked and re-blocked between the read and the write: that block wins",
         ctx do
      f = build!(ctx)
      stale = Tasks.get_task_record(f.task.id)
      assert BlockKind.safety_net_block?(stale)

      {:ok, moved} = elsewhere(fn -> Tasks.transition_task_status(stale, "in_progress") end)
      {:ok, _reblocked} = elsewhere(fn -> Tasks.transition_task_status(moved, "blocked") end)

      # The stale struct still passes every check; only the guard stops it.
      assert {:skip, :stale_base} = SafetyNetBlockClear.clear(stale, f.build)

      assert status(f) == "blocked"
      assert cause(f) == nil, "the new block has no cause, and none may be written"
      assert cleared_moves(f) == []
    end

    test "the task is moved to backlog between the read and the write: backlog stays", ctx do
      f = build!(ctx)
      stale = Tasks.get_task_record(f.task.id)

      {:ok, _moved} = elsewhere(fn -> Tasks.transition_task_status(stale, "backlog") end)

      assert {:skip, :stale_base} = SafetyNetBlockClear.clear(stale, f.build)
      assert status(f) == "backlog"
      assert cleared_moves(f) == []
    end

    test "a second clear on the same stale read writes nothing", ctx do
      f = build!(ctx)
      stale = Tasks.get_task_record(f.task.id)

      assert {:cleared, _} = SafetyNetBlockClear.clear(stale, f.build)
      assert {:skip, :stale_base} = SafetyNetBlockClear.clear(stale, f.build)
      assert {:skip, :not_blocked} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert [_one] = cleared_moves(f)
    end
  end

  # ── skip table ─────────────────────────────────────────────────────────

  describe "maybe_clear/1 writes nothing when" do
    test "CONTROL: none of the conditions below applies, and it clears", ctx do
      f = build!(ctx)
      assert {:cleared, _} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert status(f) == "in_progress"
    end

    test "the id names no stage, or is not an id", ctx do
      f = build!(ctx)
      assert {:skip, :stage_not_found} = SafetyNetBlockClear.maybe_clear(Ecto.UUID.generate())
      assert {:skip, :stage_not_found} = SafetyNetBlockClear.maybe_clear("not-a-uuid")
      assert {:skip, :stage_not_found} = SafetyNetBlockClear.maybe_clear(nil)
      assert status(f) == "blocked"
    end

    test "the stage the cause names has not passed", ctx do
      f = build!(ctx, pass: false)
      assert {:skip, :stage_not_passed} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert status(f) == "blocked"
      assert cause(f)["stage_id"] == f.build.id
    end

    test "the task is not blocked", ctx do
      f = build!(ctx, block: :none)
      assert {:skip, :not_blocked} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert status(f) == "in_progress"
    end

    test "the block has no cause", ctx do
      f = build!(ctx, block: :no_cause)
      assert {:skip, :no_cause} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert status(f) == "blocked"
    end

    test "the cause is a no-ack timeout", ctx do
      f = build!(ctx, block: :no_ack)
      assert {:skip, :other_cause} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert status(f) == "blocked"
      assert cause(f)["kind"] == "execution.no_ack_timeout"
    end

    test "the cause names another stage", ctx do
      f = build!(ctx, names: :next)
      assert {:skip, :stage_mismatch} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert status(f) == "blocked"
      assert cause(f)["stage_id"] == f.next.id
    end
  end

  # ── target status ──────────────────────────────────────────────────────

  describe "the status the task returns to" do
    test "is the cause's prior_status: a task blocked from in_review returns to in_review", ctx do
      f = build!(ctx, from: "in_review")
      assert cause(f)["prior_status"] == "in_review"

      assert {:cleared, cleared} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert cleared.status == "in_review"
      assert [%{to_status: "in_review"}] = cleared_moves(f)
    end

    test "falls back to in_progress when the cause recorded no prior_status", ctx do
      # Stamped on a task that was ALREADY blocked, so the prior status is
      # unknown and recorded as nil.
      f = build!(ctx, block: :no_cause)

      {:ok, _} =
        Tasks.stamp_blocked_reason(f.task.id, "Stage safety-net exceeded (test)",
          cause: %{kind: BlockKind.safety_net_kind(), stage_id: f.build.id, runtime_id: "rt"}
        )

      assert cause(f)["prior_status"] == nil

      assert {:cleared, cleared} = SafetyNetBlockClear.maybe_clear(f.build.id)
      assert cleared.status == "in_progress"
    end
  end

  # ── what a clear emits ─────────────────────────────────────────────────

  describe "a clear" do
    test "broadcasts {:task_updated, _} and posts one log line to the execution space", ctx do
      f = build!(ctx)
      {:ok, space} = ExecutionSpace.find_or_create(f.task.id)
      Tasks.subscribe_board()

      assert {:cleared, _} = SafetyNetBlockClear.maybe_clear(f.build.id)

      task_id = f.task.id
      assert_receive {:task_updated, %{id: ^task_id, status: "in_progress"}}

      assert [line] =
               space.id
               |> ExecutionSpace.list_messages_with_participants()
               |> Enum.map(& &1.content)
               |> Enum.filter(&String.starts_with?(&1, "Safety-net block cleared:"))

      assert String.contains?(line, f.build.id)
      assert String.contains?(line, "back in in_progress")
    end

    test "a skip posts nothing", ctx do
      f = build!(ctx, block: :no_cause)
      {:ok, space} = ExecutionSpace.find_or_create(f.task.id)

      assert {:skip, :no_cause} = SafetyNetBlockClear.maybe_clear(f.build.id)

      assert [] =
               space.id
               |> ExecutionSpace.list_messages_with_participants()
               |> Enum.map(& &1.content)
               |> Enum.filter(&String.starts_with?(&1, "Safety-net block cleared:"))
    end
  end

  # ── fixture ────────────────────────────────────────────────────────────

  # A task with an approved plan: "Build" (passed unless `pass: false`, in
  # which case running) and "Next" (pending), then blocked.
  #
  #   * `:block` - `:safety_net` (default), `:no_cause`, `:no_ack`, `:none`.
  #   * `:names` - the stage the cause names: `:build` (default) or `:next`.
  #   * `:from` - the status the task holds when it is blocked.
  #   * `:pass` - whether Build is passed (default true).
  defp build!(ctx, opts \\ []) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: ctx.project.id,
        title: "Net clear unit #{System.unique_integer([:positive])}",
        status: "in_progress"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})
    {:ok, build} = Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Build"})
    {:ok, next} = Tasks.create_stage(%{plan_id: plan.id, position: 2, name: "Next"})
    {:ok, build} = Tasks.transition_stage(build, "running")

    build =
      if Keyword.get(opts, :pass, true) do
        {:ok, %Stage{status: "passed"} = passed} = Tasks.transition_stage(build, "passed")
        passed
      else
        build
      end

    record =
      case Keyword.get(opts, :from, "in_progress") do
        "in_progress" ->
          Tasks.get_task_record(task.id)

        other ->
          {:ok, moved} = Tasks.transition_task_status(Tasks.get_task_record(task.id), other)
          moved
      end

    named = if Keyword.get(opts, :names, :build) == :next, do: next, else: build

    case Keyword.get(opts, :block, :safety_net) do
      :none ->
        :ok

      :no_cause ->
        {:ok, _} = Tasks.transition_task_status(record, "blocked")

      :safety_net ->
        {:ok, _} =
          Tasks.stamp_blocked_reason(record, "Stage safety-net exceeded (test)",
            cause: %{kind: BlockKind.safety_net_kind(), stage_id: named.id, runtime_id: "rt"}
          )

      :no_ack ->
        {:ok, _} =
          Tasks.stamp_blocked_reason(record, "No ack within 300s (test)",
            cause: %{kind: "execution.no_ack_timeout", stage_id: named.id, runtime_id: "rt"}
          )
    end

    %{task: task, plan: plan, build: build, next: next}
  end

  # Another writer's move. Who makes it does not matter to the guard; what
  # matters is that the row's `updated_at` advanced after the stale read.
  defp elsewhere(fun), do: TransitionActor.with_actor(:system, "test_other_writer", fun)

  defp status(f), do: Tasks.get_task_record(f.task.id).status

  defp cause(f), do: (Tasks.get_task_record(f.task.id).metadata || %{})["blocked_cause"]

  defp cleared_moves(f) do
    f.task.id
    |> PhaseTransitions.list_for_task()
    |> Enum.filter(&(&1.via == SafetyNetBlockClear.via()))
  end
end
