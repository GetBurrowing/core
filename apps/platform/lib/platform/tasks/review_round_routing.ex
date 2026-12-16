defmodule Platform.Tasks.ReviewRoundRouting do
  @moduledoc """
  The ONE place the review-round bound is applied (task 01a19f54 stage 1).

  A behavioural gate returned a genuine verdict. `spend_and_route/3` spends
  one review round and then either:

    * re-plans, when the post-increment count reaches
      `Tasks.max_review_rounds/0`: the plan is superseded and the task goes
      to `planning`, with NO fix stage; or
    * bounces: the task is moved to `in_progress` by the caller's
      `:to_in_progress` function and the fix stage is opened in front of the
      gate with `PlanEngine.open_remediation_stage/2`.

  It has two callers, and they must not drift:

    * `Platform.Orchestration.TaskRouter`, for a gate that fails while the
      task is `in_review` (the sequence lived there until this task); and
    * `Platform.Tasks.ReviewFailureSettlement`, for a gate that fails while
      the task is `in_progress` or safety-net-blocked.

  The callers differ only in how the task reaches `in_progress`, which is
  why that step is a function argument and nothing else is.

  A by-hand `PlanEngine.open_remediation_stage/2` call does not come through
  here and spends no round.
  """

  require Logger

  alias Platform.Tasks
  alias Platform.Tasks.{PlanEngine, Stage, Task}

  @type opened :: {:ok, Stage.t()} | {:error, term()} | :not_requested
  @type outcome ::
          {:replanned, pos_integer()}
          | {:bounced, Task.t(), opened()}
          | {:bounce_failed, term()}

  @doc """
  Spend one review round for `task` and route it.

  Options:

    * `:to_in_progress` (required) - `(Task.t() -> {:ok, Task.t()} | {:error, term()})`,
      the caller's move to `in_progress`. Called with the post-spend task.
    * `:by` - actor label recorded on a superseded plan. Default `"task_router"`.
    * `:log_tag` - prefix for log lines. Default `"TaskRouter"`.
  """
  @spec spend_and_route(Task.t(), Ecto.UUID.t(), keyword()) :: outcome()
  def spend_and_route(%Task{} = task, gate_stage_id, opts) when is_list(opts) do
    case Tasks.spend_review_round(task) do
      {:ok, updated, count} ->
        if count >= Tasks.max_review_rounds() do
          # `gate_stage_id` is deliberately NOT forwarded: neither re-plan arm
          # opens a fix stage (see `replan/3`).
          replan(updated, count, opts)
        else
          # The normal bounce DOES open a fix stage: a genuine behavioural
          # verdict, a round spent, and an executor expected to land a fix.
          bounce(
            updated,
            "review round #{count}/#{Tasks.max_review_rounds()}",
            gate_stage_id,
            opts
          )
        end

      {:error, reason} ->
        # The counter is bookkeeping; failing to write it must never strand a
        # failed review. Bounce anyway and say so.
        Logger.warning(
          "[#{tag(opts)}] could not spend a review round for task #{task.id}: #{inspect(reason)}"
        )

        bounce(task, "review round counter unwritten", gate_stage_id, opts)
    end
  end

  @doc """
  Move `task` to `in_progress` with the caller's `:to_in_progress` function
  and, when `gate_stage_id` is a stage id, open the fix stage in front of
  that gate. `nil` opens none (the arms that deliberately leave the plan
  alone: a gate that could not be run, a failed re-plan).

  The stage is opened AFTER the move, so a refused move never leaves a
  synthesized stage on a task that did not bounce.
  """
  @spec bounce(Task.t(), String.t(), Ecto.UUID.t() | nil, keyword()) ::
          {:bounced, Task.t(), opened()} | {:bounce_failed, term()}
  def bounce(%Task{} = task, why, gate_stage_id, opts) when is_list(opts) do
    to_in_progress = Keyword.fetch!(opts, :to_in_progress)

    case to_in_progress.(task) do
      {:ok, %Task{} = moved} ->
        Logger.info(
          "[#{tag(opts)}] review stage failed — bounced task #{task.id} back to in_progress (#{why})"
        )

        {:bounced, moved, open_fix_stage(task.id, gate_stage_id, opts)}

      {:error, reason} ->
        Logger.warning(
          "[#{tag(opts)}] failed to bounce task #{task.id} to in_progress: #{inspect(reason)}"
        )

        {:bounce_failed, reason}
    end
  end

  # Neither arm opens a fix stage. On success the task goes to `planning` and
  # a planner is dispatched, so the "must have an open stage" invariant does
  # not apply. On failure the plan is already dying, and stacking a
  # synthesized stage onto it would hand the next planner an executable stage
  # it never wrote.
  defp replan(%Task{} = task, count, opts) do
    reason =
      "Behavioural review failed #{count} times (bound: #{Tasks.max_review_rounds()}). " <>
        "Returning the task to planning rather than bouncing it to implementation again."

    case Tasks.supersede_current_plan(task.id, reason, Keyword.get(opts, :by, "task_router")) do
      {:ok, _replanning_task} ->
        Logger.warning(
          "[#{tag(opts)}] review-round bound exhausted for task #{task.id} " <>
            "(#{count}/#{Tasks.max_review_rounds()}) — plan superseded, task returned to planning"
        )

        {:replanned, count}

      {:error, err} ->
        Logger.warning(
          "[#{tag(opts)}] review-round bound exhausted for task #{task.id} but " <>
            "re-planning failed (#{inspect(err)}) — falling back to in_progress"
        )

        bounce(task, "re-plan failed", nil, opts)
    end
  end

  defp open_fix_stage(_task_id, nil, _opts), do: :not_requested

  defp open_fix_stage(task_id, gate_stage_id, opts) when is_binary(gate_stage_id) do
    case PlanEngine.open_remediation_stage(gate_stage_id) do
      {:ok, stage} = ok ->
        Logger.info(
          "[#{tag(opts)}] opened remediation stage #{stage.id} (position #{stage.position}) " <>
            "for bounced task #{task_id}"
        )

        ok

      {:error, reason} = error ->
        # Never crash the caller on the failure path. The router's
        # `stage_needs_opening?/1` and its suppressed-dispatch guard remain
        # the backstop.
        Logger.warning(
          "[#{tag(opts)}] could not open a remediation stage for task #{task_id}: " <>
            inspect(reason)
        )

        error
    end
  end

  defp tag(opts), do: Keyword.get(opts, :log_tag, "TaskRouter")
end
