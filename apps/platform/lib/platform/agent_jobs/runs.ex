defmodule Platform.AgentJobs.Runs do
  @moduledoc """
  The runs of timed jobs (task 01a2a5fc), and the only writer of their
  status. The clock is always an argument.

  ## One row per due time

  `claim/2` locks the job, inserts the run of its due time and moves
  `next_due_at` on, in one transaction. The unique index on
  `(job_id, due_at)` decides when two callers hold the same due time: the
  insert that loses does nothing. Every later change is an update that names
  the status it expects, so no run leaves an end state.

  ## After core was down

  The newest due time runs late, once, if its start window is still open;
  otherwise it is `missed` (`core_down`). Older due times never run. The
  newest 50 of them get a `missed` row, and the oldest of those carries in
  `missed_before` how many more there were.

  ## Deadlines

  A `due` run past `start_by` is `missed`. A `running` run past `finish_by`
  is `failed` (`no_result`). The deadline is what notices a run that produced
  nothing; a process exit or the end of a turn says nothing about it.

  ## Which run has a report

  Every run is recorded, but a job that misses every run raises one alert,
  not one per run:

    * a missed run less than 20 hours after the job's last missed report is
      `held`: recorded, its report waits;
    * the next run that ends passed, failed or empty, or the first missed run
      at least 20 hours after that report, has a report again. It takes over
      every held run (`carried`, with its message id) and `missed_before`
      says how many. 20 hours and not 24, so that a daily job reports every
      missed run, also on a 23-hour day;
    * pausing the job drops what is held.

  The state is written by the same update that ends the run, with the job row
  locked. The reporter posts ended runs whose report is `due`, so a mark
  written a moment later would let a tick or a restart in between post it.

  ## Pausing

  Five started runs in a row that end `failed` or `empty` pause the job
  (`five_failures`). `missed` runs neither count nor break the row: a night
  offline must not switch a job off. Runs from before the last pause don't
  count.

  Causes written here: `core_down`, `previous_run_going`, `agent_paused`,
  `no_result`, `job_paused`, and `not_known` for a run nobody started, unless
  the caller of `expire/2` knows better.
  """

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.AgentJobs.{Job, Run, Schedule}
  alias Platform.Repo
  alias Platform.Types.UUIDv7

  @open Run.open_statuses()
  @ended Run.ended_statuses()
  @results ~w(passed failed empty)

  @kept_missed 50
  @kept_runs 200
  @late_after_s 90
  @report_again_after_s 20 * 60 * 60
  @failures_to_pause 5

  # ── What a tick reads ─────────────────────────────────────────────────

  @doc "Ids of the jobs whose next due time has come, longest waiting first."
  @spec due_job_ids(DateTime.t(), pos_integer()) :: [binary()]
  def due_job_ids(%DateTime{} = now, limit) do
    from(j in Job,
      where: j.status == "on" and j.next_due_at <= ^now,
      order_by: [asc: j.next_due_at, asc: j.id],
      limit: ^limit,
      select: j.id
    )
    |> Repo.all()
  end

  @doc "Runs nobody has started yet, whose start window is open."
  @spec waiting(DateTime.t(), pos_integer()) :: [Run.t()]
  def waiting(%DateTime{} = now, limit) do
    from(r in Run,
      where: r.status == "due" and r.start_by > ^now,
      order_by: [asc: r.due_at, asc: r.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc "Ended runs whose own report is still to be posted. A held run is not one."
  @spec unreported(pos_integer()) :: [Run.t()]
  def unreported(limit) do
    from(r in Run,
      where: r.report_state == "due",
      order_by: [asc: r.finished_at, asc: r.id],
      limit: ^limit
    )
    |> Repo.all()
  end

  @doc "The newest runs of a job."
  @spec list(binary(), pos_integer()) :: [Run.t()]
  def list(job_id, limit) do
    from(r in Run, where: r.job_id == ^job_id, order_by: [desc: r.due_at], limit: ^limit)
    |> Repo.all()
  end

  # ── Claiming a due time ───────────────────────────────────────────────

  @doc """
  Records the due time of job `job_id` that has come, and moves the job on.
  Returns the run it wrote for the newest due time, or `:none` when there was
  nothing to do or another caller was first.
  """
  @spec claim(binary(), DateTime.t()) :: {:ok, Run.t()} | :none | {:paused, String.t()}
  def claim(job_id, %DateTime{} = now) do
    in_transaction(fn ->
      with %Job{} = job <- due_job(lock_job(job_id), now),
           :ok <- close_overdue(job, now),
           # Closing a run can pause the job.
           %Job{} = job <- due_job(read_job(job_id), now) do
        claim_due(job, now)
      else
        _ -> :none
      end
    end)
  end

  defp due_job(%Job{status: "on", next_due_at: %DateTime{} = at} = job, now) do
    if DateTime.compare(at, now) == :gt, do: nil, else: job
  end

  defp due_job(_job, _now), do: nil

  defp claim_due(job, now) do
    with {:ok, schedule} <- Schedule.parse(job.schedule, job.time_zone),
         {:ok, next} <- Schedule.next_after(schedule, now) do
      [newest | older] =
        Enum.reverse([job.next_due_at | Schedule.times(schedule, job.next_due_at, now)])

      active? = agent_active?(job.agent_id)

      held_since = if active?, do: nil, else: job.held_since || newest
      set_job(job, next_due_at: next, held_since: held_since, updated_at: now)

      result =
        cond do
          not active? and job.held_since != nil ->
            :none

          not active? ->
            record_older(job, older, now)
            insert(job, newest, "missed", "agent_paused", now)

          true ->
            # Times that passed while the agent was paused were not missed.
            if is_nil(job.held_since), do: record_older(job, older, now)
            insert_newest(job, newest, now)
        end

      prune(job.id)
      result
    else
      {:error, :unknown_time_zone} -> pause_for(job, "unknown_time_zone", now)
      {:error, _reason} -> pause_for(job, "bad_schedule", now)
    end
  end

  defp insert_newest(job, due_at, now) do
    cond do
      DateTime.compare(now, start_by(job, due_at)) != :lt ->
        insert(job, due_at, "missed", "core_down", now)

      open_run?(job.id) ->
        insert(job, due_at, "missed", "previous_run_going", now)

      true ->
        insert(job, due_at, "due", nil, now)
    end
  end

  # Newest first. All of them are held: the newest due time, written next,
  # has the report or waits with them.
  defp record_older(_job, [], _now), do: :ok

  defp record_older(job, older, now) do
    {kept, rest} = Enum.split(older, @kept_missed)
    oldest = List.last(kept)

    rows =
      Enum.map(kept, fn due_at ->
        job
        |> row(due_at, "missed", "core_down", now)
        |> Map.merge(%{
          report_state: "held",
          missed_before: if(due_at == oldest, do: length(rest), else: 0)
        })
      end)

    Repo.insert_all(Run, rows, on_conflict: :nothing, conflict_target: [:job_id, :due_at])
    :ok
  end

  defp insert(job, due_at, status, cause, now) do
    report = if status in @ended, do: report(job, status, now), else: %{}
    row = job |> row(due_at, status, cause, now) |> Map.merge(report)

    case Repo.insert_all(Run, [row],
           on_conflict: :nothing,
           conflict_target: [:job_id, :due_at],
           returning: true
         ) do
      {1, [run]} ->
        carry_held(run)
        {:ok, run}

      _ ->
        :none
    end
  end

  defp row(job, due_at, status, cause, now) do
    %{
      id: UUIDv7.generate(),
      job_id: job.id,
      agent_id: job.agent_id,
      space_id: job.space_id,
      job_name: job.name,
      due_at: due_at,
      start_by: start_by(job, due_at),
      late: DateTime.diff(now, due_at) > @late_after_s,
      status: status,
      cause: cause,
      finished_at: if(status in @ended, do: now),
      report_state: nil,
      report_message_id: nil,
      missed_before: 0,
      inserted_at: now,
      updated_at: now
    }
  end

  defp start_by(job, due_at), do: DateTime.add(due_at, job.start_within_min * 60, :second)

  # ── A run's way to its end ────────────────────────────────────────────

  @doc "Notes that the agent was told about a run that is still `due`."
  @spec sent(binary(), DateTime.t()) :: :ok | {:error, :not_due}
  def sent(run_id, %DateTime{} = now) do
    from(r in Run, where: r.id == ^run_id and r.status == "due")
    |> Repo.update_all(set: [sent_at: now, updated_at: now], inc: [send_count: 1])
    |> case do
      {1, _} -> :ok
      _ -> {:error, :not_due}
    end
  end

  @doc """
  `due` to `running`. Whose run it is, the caller checks. Refused after
  `start_by`, because the run is missed then, and for a paused job.
  """
  @spec start(binary(), DateTime.t()) ::
          {:ok, Run.t()}
          | {:error, :not_found | :already_started | :ended | :too_late | :job_paused}
  def start(run_id, %DateTime{} = now) do
    with_run(run_id, fn job, run ->
      cond do
        run.status == "running" ->
          {:error, :already_started}

        run.status in @ended ->
          {:error, :ended}

        DateTime.compare(now, run.start_by) != :lt ->
          {:error, :too_late}

        job.status == "paused" ->
          {:error, :job_paused}

        true ->
          finish_by = DateTime.add(now, job.finish_within_min * 60, :second)

          change(run, "due",
            status: "running",
            started_at: now,
            finish_by: finish_by,
            updated_at: now
          )
      end
    end)
  end

  @doc """
  `running` to `passed`, `failed` or `empty`. `attrs` may hold `:cause`,
  `:summary`, `:artifacts`, `:agent_check` and `:core_check`. Refused after
  `finish_by`: that run has failed.
  """
  @spec finish(binary(), String.t(), map(), DateTime.t()) ::
          {:ok, Run.t()} | {:error, :not_found | :not_started | :ended | :too_late}
  def finish(run_id, status, attrs, %DateTime{} = now) when status in @results do
    with_run(run_id, fn job, run ->
      cond do
        run.status == "due" ->
          {:error, :not_started}

        run.status in @ended ->
          {:error, :ended}

        DateTime.compare(now, run.finish_by) != :lt ->
          {:error, :too_late}

        true ->
          attrs = Map.take(attrs, [:cause, :summary, :artifacts, :agent_check, :core_check])
          end_run(job, run, status, Map.to_list(attrs), now)
      end
    end)
  end

  @doc """
  Ends every run past its deadline and returns them. Option `:cause`: a
  function from a run nobody started to why it was missed.
  """
  @spec expire(DateTime.t(), keyword()) :: [Run.t()]
  def expire(%DateTime{} = now, opts \\ []) do
    from(r in overdue(now), order_by: [asc: r.due_at, asc: r.id], limit: 500, select: r.id)
    |> Repo.all()
    |> Enum.flat_map(fn run_id ->
      case with_run(run_id, &expire_run(&1, &2, now, opts)) do
        {:ok, run} -> [run]
        _ -> []
      end
    end)
  end

  defp close_overdue(job, now) do
    from(r in overdue(now), where: r.job_id == ^job.id, order_by: [asc: r.due_at])
    |> Repo.all()
    |> Enum.each(&expire_run(read_job(job.id), &1, now, []))
  end

  defp overdue(now) do
    from(r in Run,
      where:
        (r.status == "due" and r.start_by <= ^now) or
          (r.status == "running" and r.finish_by <= ^now)
    )
  end

  defp expire_run(job, %Run{status: "due"} = run, now, opts) do
    cause = Keyword.get(opts, :cause, fn _run -> "not_known" end)

    cond do
      DateTime.compare(now, run.start_by) == :lt -> {:error, :not_overdue}
      job.status == "paused" -> end_run(job, run, "missed", [cause: "job_paused"], now)
      true -> end_run(job, run, "missed", [cause: cause.(run)], now)
    end
  end

  defp expire_run(job, %Run{status: "running"} = run, now, _opts) do
    if DateTime.compare(now, run.finish_by) == :lt,
      do: {:error, :not_overdue},
      else: end_run(job, run, "failed", [cause: "no_result"], now)
  end

  defp expire_run(_job, _run, _now, _opts), do: {:error, :ended}

  # The one way a stored run ends. The job row is locked.
  defp end_run(job, run, status, attrs, now) do
    report = report(job, status, now)
    set = attrs ++ Map.to_list(report) ++ [status: status, finished_at: now, updated_at: now]

    with {:ok, ended} <- change(run, run.status, set) do
      carry_held(ended)
      pause_after_failures(job, ended, now)
      prune(job.id)
      {:ok, ended}
    end
  end

  defp change(run, from_status, set) do
    from(r in Run, where: r.id == ^run.id and r.status == ^from_status, select: r)
    |> Repo.update_all(set: set)
    |> case do
      {1, [changed]} -> {:ok, changed}
      _ -> {:error, :ended}
    end
  end

  # ── Reports ───────────────────────────────────────────────────────────

  defp report(%Job{status: "paused"}, "missed", _now), do: %{report_state: "dropped"}

  defp report(job, status, now) do
    if status == "missed" and missed_reported_recently?(job.id, now) do
      %{report_state: "held"}
    else
      %{
        report_state: "due",
        report_message_id: UUIDv7.generate(),
        missed_before: held_count(job.id)
      }
    end
  end

  defp missed_reported_recently?(job_id, now) do
    since = DateTime.add(now, -@report_again_after_s, :second)

    from(r in Run,
      where:
        r.job_id == ^job_id and r.status == "missed" and r.report_state in ["due", "posted"] and
          r.finished_at > ^since
    )
    |> Repo.exists?()
  end

  defp held(job_id), do: from(r in Run, where: r.job_id == ^job_id and r.report_state == "held")

  defp held_count(job_id) do
    from(r in held(job_id), select: type(coalesce(sum(r.missed_before + 1), 0), :integer))
    |> Repo.one()
  end

  defp carry_held(%Run{report_state: "due"} = run) do
    held(run.job_id)
    |> Repo.update_all(
      set: [
        report_state: "carried",
        report_message_id: run.report_message_id,
        updated_at: run.updated_at
      ]
    )

    :ok
  end

  defp carry_held(_run), do: :ok

  @doc "Notes that the report of a run is in `space_id`. False if it already was."
  @spec reported(binary(), binary() | nil, DateTime.t()) :: boolean()
  def reported(run_id, space_id, %DateTime{} = now) do
    set = [report_space_id: space_id, reported_at: now, updated_at: now]

    in_transaction(fn ->
      from(r in Run,
        where: r.id == ^run_id and r.report_state == "due",
        select: {r.job_id, r.report_message_id}
      )
      |> Repo.update_all(set: [report_state: "posted"] ++ set)
      |> case do
        {1, [{job_id, message_id}]} ->
          from(r in Run,
            where:
              r.job_id == ^job_id and r.report_state == "carried" and
                r.report_message_id == ^message_id
          )
          |> Repo.update_all(set: set)

          true

        _ ->
          false
      end
    end)
  end

  # ── Pausing ───────────────────────────────────────────────────────────

  @doc """
  Pauses `job` and drops the reports it held. The caller has the job row
  locked.
  """
  @spec pause(Job.t(), String.t(), DateTime.t()) :: :ok
  def pause(%Job{} = job, reason, %DateTime{} = now) do
    set_job(job,
      status: "paused",
      paused_reason: reason,
      paused_at: now,
      next_due_at: nil,
      held_since: nil,
      updated_at: now
    )

    Repo.update_all(held(job.id), set: [report_state: "dropped", updated_at: now])
    :ok
  end

  defp pause_for(job, reason, now) do
    pause(job, reason, now)
    {:paused, reason}
  end

  defp pause_after_failures(%Job{status: "on"} = job, %Run{status: status}, now)
       when status in ["failed", "empty"] do
    started = from(r in Run, where: r.job_id == ^job.id and not is_nil(r.started_at))

    since_pause =
      if job.paused_at, do: from(r in started, where: r.due_at > ^job.paused_at), else: started

    last =
      from(r in since_pause,
        where: r.status in ^@ended,
        order_by: [desc: r.due_at],
        limit: @failures_to_pause,
        select: r.status
      )
      |> Repo.all()

    if length(last) == @failures_to_pause and Enum.all?(last, &(&1 in ["failed", "empty"])),
      do: pause(job, "five_failures", now),
      else: :ok
  end

  defp pause_after_failures(_job, _run, _now), do: :ok

  # ── Shared ────────────────────────────────────────────────────────────

  # Keeps the newest runs of a job. A run that has not ended stays, and so
  # does one whose report, its own or the one that carries it, is not posted.
  defp prune(job_id) do
    kept =
      from(r in Run,
        where: r.job_id == ^job_id,
        order_by: [desc: r.due_at],
        limit: @kept_runs,
        select: r.id
      )

    from(r in Run,
      where:
        r.job_id == ^job_id and r.id not in subquery(kept) and
          (r.report_state == "dropped" or not is_nil(r.reported_at))
    )
    |> Repo.delete_all()

    :ok
  end

  defp open_run?(job_id),
    do: Repo.exists?(from(r in Run, where: r.job_id == ^job_id and r.status in ^@open))

  defp agent_active?(agent_id),
    do: Repo.exists?(from(a in Agent, where: a.id == ^agent_id and a.status == "active"))

  defp set_job(job, set),
    do: Repo.update_all(from(j in Job, where: j.id == ^job.id), set: set)

  defp lock_job(job_id),
    do: Repo.one(from(j in Job, where: j.id == ^job_id, lock: "FOR UPDATE"))

  defp read_job(job_id), do: Repo.one(from(j in Job, where: j.id == ^job_id))

  # Locks the job before the run is read, so every change of a run sees the
  # others' reports.
  defp with_run(run_id, fun) do
    in_transaction(fn ->
      with true <- Platform.UUID.valid?(run_id),
           job_id when is_binary(job_id) <-
             Repo.one(from(r in Run, where: r.id == ^run_id, select: r.job_id)),
           %Job{} = job <- lock_job(job_id),
           %Run{} = run <- Repo.one(from(r in Run, where: r.id == ^run_id)) do
        fun.(job, run)
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp in_transaction(fun) do
    {:ok, result} = Repo.transaction(fun)
    result
  end
end
