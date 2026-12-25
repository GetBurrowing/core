defmodule Platform.Tasks.OwedFixStages do
  @moduledoc """
  Catch up fix stages that are OWED but were never opened (task 01a19f54
  stage 3).

  ## The shape

  A task's current plan ends in a behavioural gate that is `failed`, with at
  least one failed `e2e_behavior` case, and nothing on the plan is pending or
  running. `Platform.Tasks.ReviewFailureSettlement.settle/2` opens the fix
  stage for that shape when the gate FAILS, but it deliberately does nothing
  while the block was raised by a person or a `needs_human` hold is open, and
  it never ran at all for rows stranded before it shipped. Nothing else
  reacts later: a router only starts a stage that is already pending.

  ## Three triggers, one settlement

  Every trigger here calls `ReviewFailureSettlement.settle/2` with
  `trigger: :catch_up`. That function decides under a lock on the task row,
  so two triggers for one task open one fix stage and spend one round. Round
  accounting is its accounting: a catch-up that opens a fix stage spends
  exactly one review round, and at the bound it re-plans instead. A gate
  whose every failed case is `could_not_evaluate` writes nothing in catch-up
  mode.

    * `catch_up_task/1` on a status EXIT from `blocked` to `in_progress` or
      `in_review` (`Platform.Tasks`: the status choke point and the board
      drag);
    * `catch_up_task/1` when a PERSON releases a `needs_human` hold
      (`Platform.Tasks`);
    * `sweep/0` once when `Platform.Orchestration.TaskRouterWatcher` boots.

  ## An exit to `in_review` is called and settles nothing

  `settle/2` holds an `in_review` task on purpose: the router's `in_review`
  arm owns that status. So the exit hook's call for `blocked -> in_review` is
  a no-op, and the owed stage is opened only once the task reaches
  `in_progress` through a later exit from `blocked`, or at the next boot
  sweep. Bouncing the task from inside the status write would run before the
  writer's own `{:task_updated, _}` broadcast and `in_review` finalizer, both
  of which would then describe a status the task no longer has.

  ## The sweep's selection covers this and nothing else

  `selection_query/0` is the one read-only query. `list/0` runs it and drops
  the rows whose every failed case is `could_not_evaluate`
  (`Platform.Tasks.ReviewDisposition`, a read), because a catch-up writes
  nothing for those. `sweep/0` acts only on the rows `list/0` returns. The
  query lists a task only when ALL of these hold:

    * status is `in_progress`, or `blocked` with
      `metadata["blocked_cause"]["kind"]` equal to
      `Platform.Tasks.BlockKind.safety_net_kind/0`;
    * not soft-deleted, not quarantined, assigned to an agent, and its
      project is not `dispatch_paused` (the filters
      `TaskRouterWatcher.list_should_run_tasks/0` applies);
    * NO `needs_human` hold is open on the task, on any stage;
    * its CURRENT plan (highest-version `approved` or `completed` plan, as
      `Platform.Tasks.current_plan/1`) has a `failed` stage with a failed
      `e2e_behavior` validation, no pending or running stage, and no fix
      stage positioned after that gate.

  So `done`, `cancelled`, closed-as-delivered, soft-deleted, person-blocked
  and held tasks, and a failed gate on a superseded plan, are never listed.

  The hold filter is deliberately WIDER than the one `settle/2` applies
  (`BlockKind.needs_human_hold?/2`, which reads only the NEWEST live lease
  on the gate stage and expires stale leases as a side effect): the sweep
  skips a task with any open hold row, and its query writes nothing.

  ## Residual window

  The exit hook is queued with `Platform.Tasks.PostCommit.run_after_commit/2`.
  A caller that moves a task out of `blocked` inside a bare `Repo.transaction`
  with no `PostCommit` scope open gets no deferral, as that module documents:
  the catch-up then runs inside the caller's transaction.
  """

  import Ecto.Query

  require Logger

  alias Platform.Orchestration.{ExecutionLease, RuntimeSupervision}
  alias Platform.Repo
  alias Platform.Tasks.{BlockKind, Plan, PlanEngine, ReviewDisposition, ReviewFailureSettlement}
  alias Platform.Tasks.{Stage, Task, Validation}

  @type row :: %{
          task_id: Ecto.UUID.t(),
          title: String.t() | nil,
          status: String.t(),
          blocked_cause_kind: String.t() | nil,
          gate_stage_id: Ecto.UUID.t(),
          review_round_count: non_neg_integer() | nil,
          plan_id: Ecto.UUID.t(),
          plan_version: integer() | nil
        }

  @type sweep_result :: %{
          listed: non_neg_integer(),
          acted: non_neg_integer(),
          task_ids: [Ecto.UUID.t()]
        }

  # ── selection (read-only) ──────────────────────────────────────────────

  @doc """
  The read-only query for the tasks `sweep/0` would act on: one row per
  owed gate. A `SELECT`; it writes nothing. See the moduledoc for what it
  covers.
  """
  @spec selection_query() :: Ecto.Query.t()
  def selection_query do
    safety_net_kind = BlockKind.safety_net_kind()

    open_hold =
      from(l in ExecutionLease,
        where: l.task_id == parent_as(:task).id,
        where: ^RuntimeSupervision.needs_human_hold_condition(),
        select: 1
      )

    from([task: t, plan: p, gate: g] in owed_gates_query(),
      join: pr in assoc(t, :project),
      as: :project,
      where:
        t.status == "in_progress" or
          (t.status == "blocked" and
             fragment("? -> 'blocked_cause' ->> 'kind' = ?", t.metadata, ^safety_net_kind)),
      where:
        is_nil(t.deleted_at) and t.trust != "quarantined" and t.assignee_type == "agent" and
          not is_nil(t.assignee_id) and pr.dispatch_paused == false,
      where: not exists(subquery(open_hold)),
      order_by: [asc: t.inserted_at, asc: t.id, asc: g.position],
      select: %{
        task_id: t.id,
        title: t.title,
        status: t.status,
        blocked_cause_kind: fragment("? -> 'blocked_cause' ->> 'kind'", t.metadata),
        gate_stage_id: g.id,
        review_round_count: t.review_round_count,
        plan_id: p.id,
        plan_version: p.version
      }
    )
  end

  @doc """
  The tasks `sweep/0` would act on: `selection_query/0`, minus the gates
  whose every failed case is `could_not_evaluate`. Read-only.
  """
  @spec list() :: [row()]
  def list do
    selection_query()
    |> Repo.all()
    |> Enum.reject(&could_not_evaluate?/1)
  end

  # A gate that could not be RUN is owed nothing: a catch-up spends no round
  # and opens no stage for it, so the sweep does not list it.
  defp could_not_evaluate?(%{gate_stage_id: gate_id}) do
    failed =
      Repo.all(
        from(v in Validation,
          where: v.stage_id == ^gate_id and v.kind == "e2e_behavior" and v.status == "failed",
          order_by: [asc: v.inserted_at]
        )
      )

    match?({:could_not_evaluate, _reason}, ReviewDisposition.classify_all(failed))
  end

  # The plan half of the shape, with no opinion about the task's status: a
  # failed gate with a failed behavioural case on the task's current plan,
  # nothing pending or running, no fix stage after the gate. The sweep's
  # selection and the per-task triggers are both built on it.
  defp owed_gates_query do
    fix_stage_name = PlanEngine.remediation_stage_name()

    newer_plan =
      from(p2 in Plan,
        where:
          p2.task_id == parent_as(:task).id and p2.status in ["approved", "completed"] and
            p2.version > parent_as(:plan).version,
        select: 1
      )

    failed_case =
      from(v in Validation,
        where:
          v.stage_id == parent_as(:gate).id and v.kind == "e2e_behavior" and
            v.status == "failed",
        select: 1
      )

    open_stage =
      from(s in Stage,
        where: s.plan_id == parent_as(:plan).id and s.status in ["pending", "running"],
        select: 1
      )

    later_fix_stage =
      from(s in Stage,
        where:
          s.plan_id == parent_as(:plan).id and s.name == ^fix_stage_name and
            s.position > parent_as(:gate).position,
        select: 1
      )

    from(t in Task,
      as: :task,
      join: p in Plan,
      as: :plan,
      on: p.task_id == t.id and p.status in ["approved", "completed"],
      join: g in Stage,
      as: :gate,
      on: g.plan_id == p.id and g.status == "failed",
      where: not exists(subquery(newer_plan)),
      where: exists(subquery(failed_case)),
      where: not exists(subquery(open_stage)),
      where: not exists(subquery(later_fix_stage))
    )
  end

  # ── per-task triggers ──────────────────────────────────────────────────

  @doc """
  Settle whatever fix stage `task_id` is owed, in catch-up mode. For a task
  that just left `blocked` or whose `needs_human` hold a person just
  released. Never raises: the status write that called it has committed.

  Returns the settlement results, one per owed gate (normally zero or one).
  """
  @spec catch_up_task(Ecto.UUID.t()) :: [ReviewFailureSettlement.result()]
  def catch_up_task(task_id) when is_binary(task_id) do
    gate_ids =
      Repo.all(
        from([task: t, gate: g] in owed_gates_query(),
          where: t.id == ^task_id,
          order_by: [asc: g.position],
          select: g.id
        )
      )

    Enum.map(gate_ids, fn gate_id ->
      result = ReviewFailureSettlement.settle(gate_id, trigger: :catch_up)

      Logger.info(
        "[OwedFixStages] catch-up for task #{task_id} gate #{gate_id}: #{describe(result)}"
      )

      result
    end)
  rescue
    e ->
      Logger.error(
        "[OwedFixStages] catch-up for task #{task_id} raised: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      []
  catch
    :exit, reason ->
      Logger.error("[OwedFixStages] catch-up for task #{task_id} exited: #{inspect(reason)}")
      []
  end

  # ── boot sweep ─────────────────────────────────────────────────────────

  @doc """
  Settle every row `list/0` returns, once. Logs one line per task acted on
  (task id, gate stage id, review_round_count before and after) and one
  summary line with the count acted on, zero included.

  Idempotent: a settled row no longer has a failed gate with nothing
  pending, so a second sweep does not list it.
  """
  @spec sweep() :: sweep_result()
  def sweep do
    rows = list()

    acted =
      rows
      |> Enum.filter(&settle_row/1)
      |> Enum.map(& &1.task_id)
      |> Enum.uniq()

    Logger.info(
      "[OwedFixStages] boot sweep: acted on #{length(acted)} task(s), #{length(rows)} listed"
    )

    %{listed: length(rows), acted: length(acted), task_ids: acted}
  end

  # One row's failure must not stop the rest of the sweep.
  defp settle_row(%{task_id: task_id, gate_stage_id: gate_id, review_round_count: before}) do
    case ReviewFailureSettlement.settle(gate_id, trigger: :catch_up) do
      {:remediated, _stage, count} ->
        log_acted(task_id, gate_id, before, count, "fix stage opened")
        true

      {:replanned, count} ->
        log_acted(task_id, gate_id, before, count, "review-round bound reached, re-planned")
        true

      other ->
        Logger.info(
          "[OwedFixStages] boot sweep: task #{task_id} gate #{gate_id} listed, nothing " <>
            "written: #{describe(other)}"
        )

        false
    end
  rescue
    e ->
      # With the database away the sweep is run again as a whole.
      Platform.BackgroundSweep.pass_on_away(e, __STACKTRACE__)

      Logger.error(
        "[OwedFixStages] boot sweep: task #{task_id} gate #{gate_id} raised: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      false
  end

  defp log_acted(task_id, gate_id, before, count, what) do
    Logger.info(
      "[OwedFixStages] boot sweep: task #{task_id} gate #{gate_id} " <>
        "review_round_count #{before || 0} -> #{count} (#{what})"
    )
  end

  defp describe({:remediated, _stage, count}), do: "fix stage opened, review round #{count}"
  defp describe({:replanned, count}), do: "re-planned at review round #{count}"
  defp describe({:unrunnable, reason}), do: "could not be evaluated (#{reason}), nothing written"
  defp describe(other), do: inspect(other)
end
