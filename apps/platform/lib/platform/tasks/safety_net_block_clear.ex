defmodule Platform.Tasks.SafetyNetBlockClear do
  @moduledoc """
  Clears a safety-net block when the stage it named passes
  (task 01a19f54 stage 2).

  ## Why this exists

  The stage safety net moves a task to `blocked` when a stage runs past its
  deadline, and `TaskRouterWatcher` keeps no router for a `blocked` task. If
  the executor then finishes the stage, the engine passes it and starts the
  next one, but nothing reacted to the pass: the task stayed `blocked` until
  a person moved it, and the next stage was never dispatched.

  ## Where it runs

  `PlanEngine` calls `maybe_clear/1` for every stage it moves to `passed`,
  after the transaction that passed it has committed and after the engine's
  own `{:stage_transitioned, _}` broadcasts have gone out. No router is
  involved, which is the point: there is none for a blocked task.

  ## What it covers, and nothing else

  It acts when ALL of these hold:

    * the stage is `passed`;
    * its task is `blocked`;
    * the block's cause kind is `execution.safety_net_fired`
      (`Platform.Tasks.BlockKind`). A no-ack block, a dead-letter block, a
      block set by a person or an agent, a dependency block and any block
      with no cause are never cleared here;
    * the cause's `stage_id` is the stage that passed. The safety net accused
      that stage of not finishing; only that stage finishing answers it;
    * there is no open `needs_human` hold on that stage.

  Every other state writes nothing.

  The task then returns to the cause's `prior_status` (fallback `in_progress`
  when that is nil or not a valid edge out of `blocked`), as a `:system` actor
  with the via `safety_net_block_cleared`. A `:system` move never releases a
  `needs_human` hold.

  The write is a compare-and-set on the `updated_at` just read: a person who
  moves or re-blocks the task in between wins, and the result is
  `{:skip, :stale_base}`.

  A behavioural gate that passes on a blocked task is lifted to `in_review`
  by the engine inside the pass transaction
  (`PlanEngine.maybe_lift_to_in_review_for_deploy/2`). By the time this runs
  that task is no longer `blocked`, so this is a no-op for it.

  ## Resume

  `{:task_updated, _}` is broadcast unconditionally after the write (the
  compare-and-set transition alone broadcasts only when the phase pointer
  moves). The watcher starts a router off it, and that router's boot
  dispatches the stage the engine already started.

  The shape follows `Platform.Orchestration.LateAckReconcile`, which clears
  a no-ack block on a late ack. The two rules are separate on purpose: each
  clears only the cause kind it names.
  """

  require Logger

  alias Platform.Orchestration.ExecutionSpace
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{BlockKind, PlanEngine, Stage, Task, TransitionActor}

  @via "safety_net_block_cleared"
  @fallback_status "in_progress"

  @type skip_reason ::
          :stage_not_found
          | :stage_not_passed
          | :task_not_found
          | :not_blocked
          | :no_cause
          | :other_cause
          | :stage_mismatch
          | :needs_human_hold
          | :stale_base
          | :transition_refused

  @doc "The `via` label on the move out of `blocked` this module makes."
  @spec via() :: String.t()
  def via, do: @via

  @doc """
  Re-read the stage and its task, and clear the task's safety-net block if
  the pass of `stage_id` qualifies (see the moduledoc). Never raises for a
  bad id.
  """
  @spec maybe_clear(String.t() | nil) :: {:cleared, Task.t()} | {:skip, skip_reason()}
  def maybe_clear(stage_id) when is_binary(stage_id) do
    with {:ok, stage} <- fetch_stage(stage_id),
         {:ok, task} <- fetch_task(stage) do
      clear(task, stage)
    end
  end

  def maybe_clear(_stage_id), do: {:skip, :stage_not_found}

  @doc """
  The checks and the compare-and-set write against a task and a stage the
  caller has ALREADY read. The write is guarded on `task.updated_at`, so a
  task that moved after `task` was read is left alone (`{:skip, :stale_base}`).
  `maybe_clear/1` is the entry point; this is public so the guard can be
  exercised with a stale read.
  """
  @spec clear(Task.t(), Stage.t()) :: {:cleared, Task.t()} | {:skip, skip_reason()}
  def clear(%Task{} = task, %Stage{} = stage) do
    with :ok <- check_passed(stage),
         {:ok, cause} <- check_cause(task),
         :ok <- check_stage(cause, stage),
         :ok <- check_no_hold(task, stage) do
      write(task, cause, stage)
    end
  end

  # ── reads ──────────────────────────────────────────────────────────────

  # `PlanEngine.get_stage/1` folds a malformed id into `nil`.
  defp fetch_stage(stage_id) do
    case PlanEngine.get_stage(stage_id) do
      %Stage{} = stage -> {:ok, stage}
      nil -> {:skip, :stage_not_found}
    end
  end

  defp fetch_task(%Stage{plan_id: plan_id}) do
    with task_id when is_binary(task_id) <- Tasks.plan_task_id(plan_id),
         %Task{deleted_at: nil} = task <- Tasks.get_task_record(task_id) do
      {:ok, task}
    else
      _ -> {:skip, :task_not_found}
    end
  end

  # ── checks ─────────────────────────────────────────────────────────────

  defp check_passed(%Stage{status: "passed"}), do: :ok
  defp check_passed(_stage), do: {:skip, :stage_not_passed}

  defp check_cause(%Task{} = task) do
    case BlockKind.safety_net_cause(task) do
      {:ok, cause} -> {:ok, cause}
      {:error, reason} -> {:skip, reason}
    end
  end

  defp check_stage(%{"stage_id" => cause_stage}, %Stage{id: stage_id})
       when is_binary(cause_stage) and cause_stage == stage_id,
       do: :ok

  defp check_stage(_cause, _stage), do: {:skip, :stage_mismatch}

  defp check_no_hold(%Task{id: task_id}, %Stage{id: stage_id}) do
    if BlockKind.needs_human_hold?(task_id, stage_id),
      do: {:skip, :needs_human_hold},
      else: :ok
  end

  # ── write ──────────────────────────────────────────────────────────────

  defp write(%Task{} = task, cause, %Stage{} = stage) do
    target = target_status(cause["prior_status"])

    TransitionActor.with_actor(:system, @via, fn ->
      Tasks.transition_task_status_if_unmodified(task, target, task.updated_at)
    end)
    |> case do
      {:ok, %Task{} = updated} ->
        # `transition_task_status_if_unmodified/3` broadcasts `{:task_updated,
        # _}` only when the phase pointer moves. The watcher restarts the
        # router off this broadcast, so it is sent unconditionally, with the
        # preloads `update_task/3` uses.
        Tasks.broadcast_board(
          {:task_updated, Repo.preload(updated, [:project, :epic, :sponsor, plans: :stages])}
        )

        announce(updated, stage, target, seconds_since(cause["at"]))
        {:cleared, updated}

      {:error, {:stale_base, _}} ->
        {:skip, :stale_base}

      {:error, reason} ->
        Logger.warning(
          "[SafetyNetBlockClear] task #{task.id} stage #{stage.id} — blocked -> #{target} " <>
            "refused: #{inspect(reason)}"
        )

        {:skip, :transition_refused}
    end
  end

  defp target_status(prior) when is_binary(prior) do
    if prior in Map.get(Tasks.valid_task_transitions(), "blocked", []),
      do: prior,
      else: @fallback_status
  end

  defp target_status(_prior), do: @fallback_status

  defp seconds_since(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.diff(DateTime.utc_now(), dt, :second)
      _ -> nil
    end
  end

  defp seconds_since(_at), do: nil

  defp announce(%Task{id: task_id}, %Stage{} = stage, target, seconds) do
    gap = if seconds, do: "#{seconds}s after the block", else: "after the block"

    content =
      "Safety-net block cleared: stage #{stage.id} (#{stage.name}) passed #{gap}. " <>
        "The task is back in #{target}."

    Logger.info("[SafetyNetBlockClear] task #{task_id} — #{content}")

    # A log line, not an engagement: the router the watcher starts off the
    # broadcast dispatches the next stage, and an engagement here would be a
    # second prompt to the same executor about work it has already finished.
    case ExecutionSpace.find_by_task_id(task_id) do
      %{id: space_id} ->
        ExecutionSpace.post_log(space_id, content,
          metadata: %{"reason" => @via, "stage_id" => stage.id}
        )

      _ ->
        :ok
    end
  end
end
