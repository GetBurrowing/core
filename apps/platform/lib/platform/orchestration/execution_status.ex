defmodule Platform.Orchestration.ExecutionStatus do
  @moduledoc """
  Server projection of measured execution, independent of workflow status.

  Two halves. `read/2` reads the database and returns, for each task in
  progress, the rows its status rests on. `calculate/2` turns those rows and a
  clock into the statuses and reads nothing, so an open page can call it every
  second: some states change with time alone (nothing recorded for two minutes,
  a lease that ran out). `load/3` is one after the other.
  """
  import Ecto.Query
  alias Platform.{Repo, Tasks}
  alias Platform.Tasks.{Plan, Stage, Task}
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Orchestration.{ExecutionLease, RuntimeEvent, RuntimeSupervision}

  @recent_seconds 120
  @open_lease ~w(active blocked)
  @terminal ~w(execution.finished execution.failed execution.abandoned execution.turn_ended)

  @typedoc "What `read/2` found, by task id. Only tasks in progress have an entry."
  @type snapshot :: %{optional(binary()) => map()}

  def load(tasks, now \\ DateTime.utc_now(), scope \\ nil),
    do: tasks |> read(scope) |> calculate(now)

  @doc """
  The rows behind each status, for the tasks in progress. Dependencies are
  narrowed to what `scope` may read, so the scope is asked at every read.
  """
  @spec read([Task.t()], Platform.Access.Scope.t() | nil) :: snapshot()
  def read(tasks, scope \\ nil) do
    tasks = Enum.filter(tasks, &(&1.status == "in_progress")) |> Enum.uniq_by(& &1.id)
    ids = Enum.map(tasks, & &1.id)
    if ids == [], do: %{}, else: read_batch(tasks, ids, scope)
  end

  @doc "The statuses at `now`, from the rows alone. Reads nothing."
  @spec calculate(snapshot(), DateTime.t()) :: %{optional(binary()) => map()}
  def calculate(snapshot, now) do
    Map.new(snapshot, fn {id, s} ->
      {id, project(s.task, s.stage, s.lease, s.event, s.dependencies, now)}
    end)
  end

  @doc """
  The tasks in `snapshot` whose status rests on `id`: the task itself, or one
  that waits for it.
  """
  @spec resting_on(snapshot(), binary()) :: [binary()]
  def resting_on(snapshot, id) do
    for {task_id, s} <- snapshot, task_id == id or id in dependency_ids(s.lease), do: task_id
  end

  defp read_batch(tasks, ids, scope) do
    plans =
      Repo.all(
        from(p in Plan,
          where: p.task_id in ^ids and p.status in ["approved", "completed"],
          distinct: p.task_id,
          order_by: [p.task_id, desc: p.version]
        )
      )

    plan_ids = Enum.map(plans, & &1.id)

    stages =
      Repo.all(from(s in Stage, where: s.plan_id in ^plan_ids and s.status == "running"))
      |> Map.new(&{&1.plan_id, &1})

    plans = Map.new(plans, &{&1.task_id, &1})

    leases =
      Repo.all(
        from(l in ExecutionLease,
          where: l.task_id in ^ids,
          order_by: [desc: l.updated_at, desc: l.id]
        )
      )
      |> Enum.group_by(& &1.task_id)

    events =
      Repo.all(
        from(e in RuntimeEvent,
          where:
            e.task_id in ^ids and
              e.event_type in ^(@terminal ++
                                  ~w(execution.started execution.progress execution.heartbeat execution.acked execution.blocked execution.unblocked)),
          where: fragment("COALESCE(?->>'worker_event_applied', 'true') <> 'false'", e.payload),
          distinct: [e.task_id, e.runtime_id, fragment("?->>'stage_id'", e.payload)],
          order_by: [
            e.task_id,
            e.runtime_id,
            fragment("?->>'stage_id'", e.payload),
            desc: e.occurred_at,
            desc: e.id
          ]
        )
      )
      |> Enum.group_by(& &1.task_id)

    agent_ids =
      tasks
      |> Enum.map(&Tasks.assignee_for_phase(&1, "execution"))
      |> Enum.flat_map(fn {id, type} ->
        if type == "agent" and Platform.UUID.valid?(id), do: [id], else: []
      end)

    owners =
      Repo.all(
        from(a in Agent,
          join: r in AgentRuntime,
          on: r.id == a.runtime_id,
          where: a.id in ^agent_ids,
          select: {a.id, r.runtime_id}
        )
      )
      |> Map.new()

    dep_ids =
      leases
      |> Map.values()
      |> List.flatten()
      |> Enum.flat_map(&dependency_ids/1)
      |> Enum.filter(&Platform.UUID.valid?/1)
      |> Enum.uniq()

    deps =
      Repo.all(
        from(t in Task,
          where: t.id in ^dep_ids and is_nil(t.deleted_at),
          select: {t.id, %{id: t.id, title: t.title, status: t.status, project_id: t.project_id}}
        )
        |> Tasks.maybe_scope_by(scope, :task)
      )
      |> Map.new()

    Map.new(tasks, fn task ->
      plan = plans[task.id]
      stage = plan && stages[plan.id]
      {owner_id, owner_type} = Tasks.assignee_for_phase(task, "execution")
      owner = owners[owner_id]

      current =
        Enum.find(leases[task.id] || [], fn l ->
          stage && l.stage_id == stage.id &&
            ((owner && l.runtime_id == owner) ||
               (is_nil(owner_id) && owner_type != "user" &&
                  RuntimeSupervision.needs_human_hold?(l)))
        end)

      latest =
        Enum.find(events[task.id] || [], fn e ->
          current && e.runtime_id == current.runtime_id &&
            e.payload["stage_id"] == current.stage_id &&
            (is_nil(e.payload["runtime_worker_ref"]) ||
               e.payload["runtime_worker_ref"] == current.runtime_worker_ref)
        end)

      {task.id,
       %{
         task: task,
         plan_id: plan && plan.id,
         stage: stage,
         lease: current,
         event: latest,
         dependencies: Map.take(deps, dependency_ids(current))
       }}
    end)
  end

  defp dependency_ids(nil), do: []

  defp dependency_ids(lease) do
    case ExecutionLease.dependency_wait(lease) do
      nil -> []
      wait -> Enum.map(wait["dependencies"] || [], & &1["task_id"])
    end
  end

  def attach(tasks, statuses),
    do: Enum.map(tasks, &Map.put(&1, :execution_activity, statuses[&1.id]))

  def for_task(task, scope \\ nil),
    do: load([task], DateTime.utc_now(), scope)[task.id] || unknown()

  def unknown,
    do: %{
      request_state: nil,
      state: :unknown,
      label: "No activity",
      reason: "Execution ownership or progress is unknown",
      activity_at: nil,
      blocked_at: nil,
      stage: nil,
      stage_id: nil,
      runtime_id: nil,
      lease_id: nil,
      hold_revision: nil,
      dependencies: [],
      can_recheck?: false,
      pulse?: false,
      elapsed: "unknown"
    }

  def project(_task, stage, lease, event, deps, now) do
    base =
      unknown()
      |> Map.merge(%{
        stage: stage && stage.name,
        stage_id: stage && stage.id,
        runtime_id: lease && lease.runtime_id,
        lease_id: lease && lease.id,
        activity_at: lease && lease.last_progress_at
      })

    cond do
      is_nil(stage) or is_nil(lease) ->
        base

      RuntimeSupervision.needs_human_hold?(lease) ->
        held(base, lease, deps, now)

      # Before "blocked": the sweep that writes "expired" also takes a blocked
      # lease that is nobody's hold, and it writes on no page's behalf.
      expired?(lease, now) ->
        ended(base, lease, now)

      lease.status == "blocked" ->
        %{
          base
          | reason: lease.block_reason || "Waiting for execution evidence",
            elapsed: elapsed(lease.last_progress_at, now)
        }

      lease.status != "active" or (event && event.event_type in @terminal) ->
        ended(base, lease, now)

      is_binary(lease.runtime_worker_ref) and recent?(lease.last_progress_at, now) ->
        %{
          base
          | state: :running,
            label: "Running",
            reason: nil,
            pulse?: true,
            elapsed: elapsed(lease.last_progress_at, now)
        }

      true ->
        %{base | elapsed: elapsed(lease.last_progress_at, now)}
    end
  end

  # The clock's half of `RuntimeSupervision`'s sweep: past `expires_at` an open
  # lease has ended, whether or not anything has written that down yet.
  defp expired?(%{status: status, expires_at: %DateTime{} = at}, now) when status in @open_lease,
    do: DateTime.compare(at, now) != :gt

  defp expired?(_lease, _now), do: false

  defp ended(base, lease, now) do
    %{
      base
      | reason: "Worker ended; awaiting current execution evidence",
        elapsed: elapsed(lease.last_progress_at, now)
    }
  end

  defp held(base, lease, deps, now) do
    wait = ExecutionLease.dependency_wait(lease)
    refs = if wait, do: wait["dependencies"] || [], else: []

    dependencies =
      Enum.map(refs, fn r ->
        deps[r["task_id"]] || %{id: r["task_id"], title: "Unknown dependency", status: "unknown"}
      end)

    kind = if wait, do: :waiting, else: :human
    at = RuntimeSupervision.blocked_at(lease)
    reason = lease.block_reason || "Recorded human action required"
    wait_reason = if wait, do: wait["last_error"] || wait["reason"] || wait["state"], else: nil

    label =
      if wait,
        do: "Waiting on: " <> Enum.map_join(dependencies, ", ", & &1.title),
        else: "Needs you: " <> reason

    %{
      base
      | request_state: wait && wait["state"],
        state: kind,
        label: label,
        reason: wait_reason || reason,
        blocked_at: at,
        hold_revision: RuntimeSupervision.hold_revision(lease),
        dependencies: dependencies,
        can_recheck?:
          is_map(wait) and dependencies != [] and Enum.all?(dependencies, &(&1.status == "done")),
        elapsed: elapsed(at, now)
    }
  end

  def recent?(%DateTime{} = at, now), do: DateTime.diff(now, at, :second) in 0..@recent_seconds
  def recent?(_, _), do: false
  def elapsed(nil, _), do: "unknown"

  def elapsed(at, now) do
    s = max(DateTime.diff(now, at, :second), 0)

    cond do
      s < 60 -> "#{s}s"
      s < 3600 -> "#{div(s, 60)}m"
      true -> "#{div(s, 3600)}h"
    end
  end
end
