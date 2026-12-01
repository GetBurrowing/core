defmodule Platform.Tasks.ReviewFailureSettlement do
  @moduledoc """
  Settle a failed behavioural gate OUTSIDE the router's `in_review` arm
  (task 01a19f54 stage 1).

  ## Why this exists

  The fix stage ("Address the failed behavioural gate") was only ever opened
  by `TaskRouter`, and only when the gate failed while the task was
  `in_review`. Two shapes fell outside that:

    * the task is `blocked` by the stage safety net. A blocked task has no
      router (`TaskRouterWatcher.should_run?/1`), so nothing received the
      failure, and a later unblock found no pending stage to start;
    * the task is plain `in_progress` (a person moved it back from `blocked`
      while the gate was still running). The router's failure cond fell
      through `true -> :bounced`, which opens nothing.

  Both ended as a plan whose last stage is a failed gate with nothing pending.

  ## What `settle/2` covers, and nothing else

  It acts on a gate stage that is `failed`, has at least one failed
  `e2e_behavior` validation, sits on the task's CURRENT plan
  (`Tasks.current_plan/1`), and whose plan has no pending or running stage,
  when the task is `in_progress` or `blocked` with
  `metadata["blocked_cause"]["kind"] == "execution.safety_net_fired"` and no
  `needs_human` hold is open on the gate stage. Every other state is a no-op
  that writes nothing. `in_review` is a no-op on purpose: the router's
  existing arm owns it.

  ## What it does

    * every failed case is `could_not_evaluate`: no round, no fix stage, the
      status is left alone, and (for the `:gate_failure` trigger only) one
      `needs_human` `execution.blocked` event is raised for the gate stage;
    * otherwise a safety-net-blocked task is moved to `in_progress` as a
      `:system` actor (via `review_failure_settled`), and
      `Platform.Tasks.ReviewRoundRouting.spend_and_route/3` spends ONE review
      round and either opens the fix stage or, at the bound, re-plans. That
      function is shared with the router's `in_review` arm.

  ## Idempotence

  Everything is decided inside one transaction that holds the task row
  `FOR UPDATE` and RE-READS the gate under that lock. Two triggers for one
  failure (the engine's stage-failed seam and the router's fallthrough arm)
  serialise on the row; the second finds a gate that is no longer failed, or
  a hold that is now open, and writes nothing.

  ## After commit

  The opened fix stage is started (`PlanEngine.start_stage/1`): a router
  booted by the watcher only opens a pending stage off an event it never
  receives. Then `{:task_updated, _}` is broadcast unconditionally, because
  the watcher starts the router for a task that just left `blocked` off that
  broadcast (see `Platform.Orchestration.LateAckReconcile`).
  """

  import Ecto.Query

  require Logger

  alias Platform.Orchestration
  alias Platform.Orchestration.{ExecutionSpace, RuntimeSupervision}
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{Plan, PlanEngine, PostCommit, ReviewDisposition, ReviewRoundRouting}
  alias Platform.Tasks.{Stage, Task, TransitionActor, Validation}

  @via "review_failure_settled"
  @safety_net_kind "execution.safety_net_fired"
  @open_stage_statuses ~w(pending running)

  @type noop_reason ::
          :stage_not_found
          | :gate_not_failed
          | :no_failed_gate_validations
          | :task_not_found
          | :not_current_plan
          | :open_stage
          | :needs_human_hold
          | {:held, String.t()}

  @type snapshot :: %{
          task: Task.t(),
          gate: Stage.t(),
          failed: [Validation.t()]
        }

  @type result ::
          {:noop, noop_reason()}
          | {:unrunnable, String.t()}
          | {:remediated, Stage.t(), pos_integer()}
          | {:replanned, pos_integer()}
          | {:error, term()}

  @doc "The `via` label on the `blocked -> in_progress` move this module makes."
  @spec via() :: String.t()
  def via, do: @via

  @doc """
  Settle the failed gate `gate_stage_id`.

  Options:

    * `:trigger` - `:gate_failure` (default; the gate just failed) or
      `:catch_up` (a later sweep or status exit). A catch-up never raises the
      could-not-evaluate blocker.
  """
  @spec settle(Ecto.UUID.t(), keyword()) :: result()
  def settle(gate_stage_id, opts \\ []) when is_binary(gate_stage_id) and is_list(opts) do
    # Read once WITHOUT the lock: most failed stages are not owed anything
    # (not a gate, task `in_review`, a stage already open), and those must
    # not queue on the task row.
    case read(gate_stage_id) do
      {:owed, snapshot} -> settle_snapshot(snapshot, opts)
      {:noop, _reason} = noop -> noop
    end
  end

  @doc """
  The locked half of `settle/2`, against a snapshot the caller ALREADY read.

  The snapshot only names the task row to lock. The decision is made on a
  re-read taken under that lock, so a snapshot that went stale between the
  read and the lock settles nothing. `settle/2` is the entry point; this is
  public so that guard can be exercised with a stale read.
  """
  @spec settle_snapshot(snapshot(), keyword()) :: result()
  def settle_snapshot(%{task: %Task{id: task_id}, gate: %Stage{id: gate_id}}, opts \\ [])
      when is_list(opts) do
    trigger = Keyword.get(opts, :trigger, :gate_failure)

    PlanEngine.deferring_stage_broadcasts(fn ->
      Repo.transaction(fn ->
        lock_task(task_id)

        case read(gate_id) do
          {:owed, fresh} -> decide(fresh, trigger)
          {:noop, _reason} = noop -> noop
        end
      end)
    end)
    |> after_commit(task_id, gate_id)
  end

  @doc """
  Read-only: is `gate_stage_id` a failed gate this module would settle right
  now? Returns `{:owed, snapshot}` or `{:noop, reason}`.
  """
  @spec read(Ecto.UUID.t()) :: {:owed, snapshot()} | {:noop, noop_reason()}
  def read(gate_stage_id) when is_binary(gate_stage_id) do
    with {:ok, gate} <- fetch_gate(gate_stage_id),
         :ok <- check_failed(gate),
         {:ok, failed} <- failed_gate_validations(gate),
         {:ok, task} <- fetch_task(gate),
         :ok <- check_current_plan(task, gate),
         :ok <- check_status(task),
         :ok <- check_no_hold(task, gate) do
      {:owed, %{task: task, gate: gate, failed: failed}}
    end
  end

  # ── checks ─────────────────────────────────────────────────────────────

  # `PlanEngine.get_stage/1` folds a malformed id into `nil`.
  defp fetch_gate(gate_stage_id) do
    case PlanEngine.get_stage(gate_stage_id) do
      %Stage{} = gate -> {:ok, gate}
      nil -> {:noop, :stage_not_found}
    end
  end

  defp check_failed(%Stage{status: "failed"}), do: :ok
  defp check_failed(_gate), do: {:noop, :gate_not_failed}

  defp failed_gate_validations(%Stage{id: gate_id}) do
    Repo.all(
      from(v in Validation,
        where: v.stage_id == ^gate_id and v.kind == "e2e_behavior" and v.status == "failed",
        order_by: [asc: v.inserted_at]
      )
    )
    |> case do
      [] -> {:noop, :no_failed_gate_validations}
      failed -> {:ok, failed}
    end
  end

  defp fetch_task(%Stage{plan_id: plan_id}) do
    with task_id when is_binary(task_id) <- Tasks.plan_task_id(plan_id),
         %Task{deleted_at: nil} = task <- Tasks.get_task_record(task_id) do
      {:ok, task}
    else
      %Task{} -> {:noop, {:held, "deleted"}}
      _ -> {:noop, :task_not_found}
    end
  end

  # The gate must sit on the plan the task is executing, and that plan must
  # have nothing left to dispatch. A pending or running stage means the task
  # already has a nameable unit of work (a fix stage included).
  defp check_current_plan(%Task{id: task_id}, %Stage{plan_id: plan_id}) do
    case Tasks.current_plan(task_id) do
      %Plan{id: ^plan_id, stages: stages} ->
        if Enum.any?(stages, &(&1.status in @open_stage_statuses)),
          do: {:noop, :open_stage},
          else: :ok

      _ ->
        {:noop, :not_current_plan}
    end
  end

  defp check_status(%Task{status: "in_progress"}), do: :ok

  defp check_status(%Task{
         status: "blocked",
         metadata: %{"blocked_cause" => %{"kind" => @safety_net_kind}}
       }),
       do: :ok

  defp check_status(%Task{status: status}), do: {:noop, {:held, status}}

  defp check_no_hold(%Task{id: task_id}, %Stage{id: gate_id}) do
    lease = RuntimeSupervision.current_lease_for_stage(task_id, gate_id)

    if RuntimeSupervision.needs_human_hold?(lease),
      do: {:noop, :needs_human_hold},
      else: :ok
  end

  # `task_id` is read off the plan row, never supplied by a caller.
  defp lock_task(task_id) do
    Repo.all(from(t in Task, where: t.id == ^task_id, select: t.id, lock: "FOR UPDATE"))
  end

  # ── decision (inside the transaction, under the task row lock) ─────────

  defp decide(%{task: task, gate: gate, failed: failed}, trigger) do
    case ReviewDisposition.classify_all(failed) do
      {:could_not_evaluate, reason} ->
        # The gate could not be RUN. Nothing was shown to be wrong with the
        # code: no round, no fix stage, status untouched.
        if trigger == :gate_failure, do: raise_unrunnable_blocker(task, gate, reason)
        {:unrunnable, reason}

      classification ->
        if classification == :malformed do
          Logger.warning(
            "[ReviewFailureSettlement] review evidence for task #{task.id} claimed " <>
              "#{ReviewDisposition.marker()} without a #{ReviewDisposition.reason_key()} — " <>
              "counted as a genuine failure"
          )
        end

        route_genuine(task, gate)
    end
  end

  defp route_genuine(task, gate) do
    with {:ok, unblocked} <- leave_safety_net_block(task) do
      ReviewRoundRouting.spend_and_route(unblocked, gate.id,
        to_in_progress: &{:ok, &1},
        by: "review_failure_settlement",
        log_tag: "ReviewFailureSettlement"
      )
    end
    |> case do
      {:replanned, count} ->
        {:replanned, count}

      {:bounced, %Task{} = bounced, {:ok, %Stage{} = stage}} ->
        {:remediated, stage.id, bounced.review_round_count || 0}

      other ->
        # A refused unblock, a failed re-plan or a fix stage that would not
        # open: undo the round rather than commit half a settlement.
        Repo.rollback({:not_settled, other})
    end
  end

  # A `:system` move never releases a `needs_human` hold, and `read/1` has
  # already refused a gate with one open. Compare-and-set on the row this
  # transaction locked and re-read.
  defp leave_safety_net_block(%Task{status: "blocked"} = task) do
    TransitionActor.with_actor(:system, @via, fn ->
      Tasks.transition_task_status_if_unmodified(task, "in_progress", task.updated_at)
    end)
  end

  defp leave_safety_net_block(%Task{} = task), do: {:ok, task}

  defp raise_unrunnable_blocker(task, gate, reason) do
    space_id =
      case ExecutionSpace.find_by_task_id(task.id) do
        %{id: id} -> id
        _ -> nil
      end

    attrs = %{
      "task_id" => task.id,
      "phase" => "review",
      "runtime_id" => RuntimeSupervision.self_filed_runtime_id(),
      "event_type" => "execution.blocked",
      "execution_space_id" => space_id,
      "payload" => %{
        "stage_id" => gate.id,
        "description" =>
          "Behavioural review could not be evaluated: #{reason}. No review round was " <>
            "spent — fix the environment and re-run the gate.",
        "needs_human" => true,
        "reported_by" => "review_failure_settlement"
      }
    }

    case Orchestration.record_runtime_event(attrs) do
      {:ok, _event} ->
        :ok

      {:error, err} ->
        Logger.error(
          "[ReviewFailureSettlement] failed to record un-runnable-review blocker for " <>
            "task #{task.id}: #{inspect(err)}"
        )

        :error
    end
  end

  # ── after commit ───────────────────────────────────────────────────────

  defp after_commit({:ok, {:remediated, stage_id, count}}, task_id, gate_id) do
    stage =
      case PlanEngine.start_stage(stage_id) do
        {:ok, started} ->
          started

        other ->
          # A router that was alive may have started it first. Whatever is in
          # the row now is the answer.
          Logger.info(
            "[ReviewFailureSettlement] fix stage #{stage_id} for task #{task_id} was not " <>
              "started here: #{inspect(other)}"
          )

          PlanEngine.get_stage(stage_id)
      end

    Logger.info(
      "[ReviewFailureSettlement] task #{task_id} gate #{gate_id} — fix stage #{stage_id} " <>
        "opened, review round #{count}/#{Tasks.max_review_rounds()}"
    )

    broadcast_task(task_id)
    {:remediated, stage, count}
  end

  defp after_commit({:ok, {:replanned, count}}, task_id, gate_id) do
    Logger.info(
      "[ReviewFailureSettlement] task #{task_id} gate #{gate_id} — review-round bound " <>
        "reached (#{count}/#{Tasks.max_review_rounds()}), task returned to planning"
    )

    broadcast_task(task_id)
    {:replanned, count}
  end

  defp after_commit({:ok, other}, _task_id, _gate_id), do: other

  defp after_commit({:error, reason}, task_id, gate_id) do
    Logger.warning(
      "[ReviewFailureSettlement] task #{task_id} gate #{gate_id} — not settled, nothing " <>
        "written: #{inspect(reason)}"
    )

    {:error, reason}
  end

  # Sent unconditionally and LAST: after the engine's own stage broadcasts
  # when this runs inside one of its commit scopes, so a router the watcher
  # starts off this message boots onto the finished state and dispatches the
  # fix stage once.
  defp broadcast_task(task_id) do
    PostCommit.run_after_commit(fn ->
      case Tasks.get_task_record(task_id) do
        %Task{} = task ->
          Tasks.broadcast_board(
            {:task_updated, Repo.preload(task, [:project, :epic, :sponsor, plans: :stages])}
          )

        nil ->
          :ok
      end
    end)

    :ok
  end
end
