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
  nothing; a process exit or the end of a turn says nothing about it. Why is
  read at that moment (`Platform.AgentJobs.Cause`): it is the `cause` of a
  missed run, and `core_check["reason"]` of a run without a result.

  ## Several jobs of one agent at once

  An agent does one run after the other, so a run is not missed because
  another timed job of the same agent is `running`. Only that counts: not one
  that is due, and not a conversation.

    * A `due` run whose start window ends in that time goes on waiting. Its
      `start_by` becomes the latest time it may start: 6 hours after its due
      time, or the job's next due time if that comes first, so the runs of an
      hourly job don't pile up. If the other job still runs then, the run is
      missed (`agent_busy`).
    * When a running run ends, however it ends, every due run of the agent's
      other jobs gets a whole new start window, up to that latest time, and
      its sends start again (`free_waiting/2`).

  Both are written to `start_by`, and everything that asks how long a run may
  start reads it there. So a restart of core changes nothing.

  ## Which run has a report

  Every run is recorded, but a job that misses every run raises one alert,
  not one per run:

    * a missed run is `held` (recorded, its report waits) when the job's
      LATEST report is itself about a missed run and less than 20 hours old.
      Once a run has ended any other way, the next missed one reports at once;
    * a run missed because the one before it was still going is held within 20
      hours of ANY report about a missed run: the agent is working, and the
      report of the run in progress comes anyway;
    * the next run that has a report takes over every held run (`carried`,
      with its message id) and `missed_before` says how many. 20 hours and not
      24, so that a daily job reports every missed run, also on a 23-hour day;
    * a missed run that pauses the job, or makes it wait, is never held:
      `agent_paused`, `space_unavailable`, `unknown_time_zone`,
      `bad_schedule`. It takes the held runs with it before the pause;
    * when somebody pauses the job, what is held is dropped.

  The state is written by the same update that ends the run, with the job row
  locked. The reporter posts ended runs whose report is `due`, so a mark
  written a moment later would let a tick or a restart in between post it.

  ## Pausing

  Five started runs in a row that end `failed` or `empty` pause the job
  (`five_failures`). `missed` runs neither count nor break the row: a night
  offline must not switch a job off. Runs from before the last pause don't
  count.

  Two more pauses record the due time that came up as a missed run, which
  tells the space: the agent can no longer post there (`give_up/3`), and a
  schedule or time zone that is no longer valid.
  """

  import Ecto.Query

  require Logger

  alias Platform.Agents.Agent
  alias Platform.AgentJobs.{Cause, Job, Run, Schedule}
  alias Platform.Repo
  alias Platform.Types.UUIDv7

  @open Run.open_statuses()
  @ended Run.ended_statuses()
  @results ~w(passed failed empty)

  @kept_missed 50
  @kept_runs 200
  @late_after_s 90
  @report_again_after_s 20 * 60 * 60
  @wait_for_others_s 6 * 60 * 60
  @failures_to_pause 5
  @page 100
  @never_held ~w(agent_paused space_unavailable unknown_time_zone bad_schedule)

  # ── What a tick reads ─────────────────────────────────────────────────

  @doc """
  Ids of the jobs whose next due time has come, longest waiting first.
  `except`: jobs that failed a moment ago and must not hold up the others.
  """
  @spec due_job_ids(DateTime.t(), pos_integer(), [binary()]) :: [binary()]
  def due_job_ids(%DateTime{} = now, limit, except \\ []) do
    from(j in Job,
      where: j.status == "on" and j.next_due_at <= ^now and j.id not in ^except,
      order_by: [asc: j.next_due_at, asc: j.id],
      limit: ^limit,
      select: j.id
    )
    |> Repo.all()
  end

  @doc """
  Runs nobody has started yet, whose start window is open, of jobs that are
  on. By id, at most `limit` after `after_id`: many of them can wait for an
  agent that is away, so a caller pages on instead of taking the first ones
  again.
  """
  @spec waiting(DateTime.t(), binary() | nil, pos_integer()) :: [Run.t()]
  def waiting(%DateTime{} = now, after_id, limit) do
    from(r in Run,
      join: j in Job,
      on: j.id == r.job_id and j.status == "on",
      where: r.status == "due" and r.start_by > ^now
    )
    |> page(after_id, limit)
  end

  @doc """
  Ended runs whose own report is still to be posted, paged like `waiting/3`.
  A held run is not one.
  """
  @spec unreported(binary() | nil, pos_integer()) :: [Run.t()]
  def unreported(after_id, limit),
    do: page(from(r in Run, where: r.report_state == "due"), after_id, limit)

  defp page(query, nil, limit),
    do: Repo.all(from(r in query, order_by: [asc: r.id], limit: ^limit))

  defp page(query, after_id, limit),
    do: page(from(r in query, where: r.id > ^after_id), nil, limit)

  @doc "The newest runs of a job."
  @spec list(binary(), pos_integer()) :: [Run.t()]
  def list(job_id, limit) do
    from(r in Run, where: r.job_id == ^job_id, order_by: [desc: r.due_at], limit: ^limit)
    |> Repo.all()
  end

  @doc "The newest ended run of each of `job_ids`, by job id."
  @spec last_ended([binary()]) :: %{binary() => Run.t()}
  def last_ended(job_ids) do
    from(r in Run,
      where: r.job_id in ^job_ids and r.status in ^@ended,
      distinct: r.job_id,
      order_by: [asc: r.job_id, desc: r.due_at]
    )
    |> Repo.all()
    |> Map.new(&{&1.job_id, &1})
  end

  # ── Claiming a due time ───────────────────────────────────────────────

  @doc """
  Records the due time of job `job_id` that has come, and moves the job on.
  Returns the run it wrote for the newest due time, or `:none` when there was
  nothing to do or another caller was first.
  """
  @spec claim(binary(), DateTime.t()) :: {:ok, Run.t()} | :none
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
      {:error, :unknown_time_zone} -> invalid(job, "unknown_time_zone", now)
      {:error, _reason} -> invalid(job, "bad_schedule", now)
    end
  end

  # The due time that came up is the last one this job can name.
  defp invalid(job, cause, now) do
    result = insert(job, job.next_due_at, "missed", cause, now)
    pause(job, cause, now)
    result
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
    report = if status in @ended, do: report(job, status, cause, now), else: %{}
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
      late: late?(now, due_at),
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

  # A run that waited for another job is late as well, when it starts.
  defp late?(now, due_at), do: DateTime.diff(now, due_at) > @late_after_s

  defp start_by(job, due_at), do: DateTime.add(due_at, job.start_within_min * 60, :second)

  # ── A run's way to its end ────────────────────────────────────────────

  @doc """
  Takes the next send of a run that is still `due`: true for the one caller
  whose `run` holds the current `send_count`.
  """
  @spec sent(Run.t(), DateTime.t()) :: boolean()
  def sent(%Run{} = run, %DateTime{} = now) do
    {n, _} =
      from(r in Run,
        where: r.id == ^run.id and r.status == "due" and r.send_count == ^run.send_count
      )
      |> Repo.update_all(set: [sent_at: now, updated_at: now], inc: [send_count: 1])

    n == 1
  end

  @doc """
  Notes on the open runs of `agent_id` how a model call of the agent ended, so
  that a run it leads nowhere can say so (`Platform.AgentJobs.Cause`):

    * `:refused`: the gateway or core refused it, for example for want of
      credits;
    * `:no_answer`: the AI service failed, broke off or could not be reached;
    * `:answered`: it worked, which takes back what was noted before.

  The last call counts, except that a refusal stays when a later call gets no
  answer: it says more. Only calls in a run's own time are noted. That is its
  start window while it is `due`, and from its start (`start/2` clears the
  note) to `finish_by`. A row changes only when the note does, however many
  calls there are. Never raises: a call must be answered whether or not this is
  noted.
  """
  @spec model_call(binary(), :refused | :no_answer | :answered, DateTime.t()) :: :ok
  def model_call(agent_id, ended, %DateTime{} = now) do
    open =
      from(r in Run,
        where:
          r.agent_id == ^agent_id and
            ((r.status == "due" and r.start_by > ^now) or
               (r.status == "running" and r.finish_by > ^now))
      )

    # One at a time: a statement that held one run's row and waited for
    # another's could block a run that is just ending, and be blocked by it.
    for id <- Repo.all(from(r in open, select: r.id)) do
      note(from(r in open, where: r.id == ^id), ended)
    end

    :ok
  rescue
    error ->
      Logger.warning("[AgentJobs] model_call #{agent_id}: " <> Exception.message(error))
      :ok
  end

  defp note(open, :answered) do
    from(r in open, where: not is_nil(r.core_check)) |> Repo.update_all(set: [core_check: nil])
  end

  defp note(open, :no_answer) do
    from(r in open, where: is_nil(r.core_check))
    |> Repo.update_all(set: [core_check: %{"model" => "no_answer"}])
  end

  defp note(open, :refused) do
    from(r in open,
      where: is_nil(r.core_check) or fragment("?->>'model'", r.core_check) == "no_answer"
    )
    |> Repo.update_all(set: [core_check: %{"model" => "refused"}])
  end

  @doc "Moves the open run of a job to `space_id`, when the job moves there."
  @spec move_open(binary(), binary()) :: :ok
  def move_open(job_id, space_id) do
    from(r in Run, where: r.job_id == ^job_id and r.status in ^@open)
    |> Repo.update_all(set: [space_id: space_id])

    :ok
  end

  @doc """
  The agent can't work in the space any more (`space_unavailable`): a run that
  is still `due` ends as missed, which is always reported, and the job pauses.
  """
  @spec give_up(binary(), String.t(), DateTime.t()) :: {:ok, Run.t()} | {:error, atom()}
  def give_up(run_id, cause, %DateTime{} = now) when cause in @never_held do
    with_run(run_id, fn job, run ->
      with "due" <- run.status,
           "on" <- job.status,
           {:ok, ended} <- end_run(job, run, "missed", [cause: cause], now) do
        pause(job, cause, now)
        {:ok, ended}
      else
        _ -> {:error, :ended}
      end
    end)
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
      run = wait_for_others(job, run, now)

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
            core_check: nil,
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
          attrs =
            Map.merge(
              %{cause: nil, core_check: nil},
              Map.take(attrs, [:cause, :summary, :artifacts, :agent_check, :core_check])
            )

          end_run(job, run, status, Map.to_list(attrs), now)
      end
    end)
  end

  @doc """
  Ends every run past its deadline and returns them. One that can't be ended
  is logged and doesn't stop the others.
  """
  @spec expire(DateTime.t()) :: [Run.t()]
  def expire(%DateTime{} = now), do: expire(now, nil)

  defp expire(now, after_id) do
    case page(overdue(now), after_id, @page) do
      [] ->
        []

      runs ->
        ended =
          Enum.flat_map(runs, fn run ->
            case expire_one(run.id, now) do
              {:ok, ended} -> [ended]
              _ -> []
            end
          end)

        ended ++ expire(now, List.last(runs).id)
    end
  end

  defp expire_one(run_id, now) do
    with_run(run_id, &expire_run(&1, &2, now))
  rescue
    error ->
      Logger.warning("[AgentJobs] ending run #{run_id}: " <> Exception.message(error))
      :error
  end

  defp close_overdue(job, now) do
    from(r in overdue(now),
      where: r.job_id == ^job.id,
      order_by: [asc: r.due_at],
      lock: "FOR UPDATE"
    )
    |> Repo.all()
    |> Enum.each(&expire_run(read_job(job.id), &1, now))
  end

  defp overdue(now) do
    from(r in Run,
      where:
        (r.status == "due" and r.start_by <= ^now) or
          (r.status == "running" and r.finish_by <= ^now)
    )
  end

  defp expire_run(job, %Run{status: "due"} = run, now) do
    run = wait_for_others(job, run, now)

    cond do
      DateTime.compare(now, run.start_by) == :lt -> {:error, :not_overdue}
      job.status == "paused" -> end_run(job, run, "missed", [cause: "job_paused"], now)
      true -> end_run(job, run, "missed", [cause: missed_cause(run), core_check: nil], now)
    end
  end

  defp expire_run(job, %Run{status: "running"} = run, now) do
    if DateTime.compare(now, run.finish_by) == :lt do
      {:error, :not_overdue}
    else
      core_check = %{"passed" => false, "reason" => Cause.of(run)}
      end_run(job, run, "failed", [cause: "no_result", core_check: core_check], now)
    end
  end

  defp expire_run(_job, _run, _now), do: {:error, :ended}

  # That the agent was busy is said when core knows nothing worse.
  defp missed_cause(run) do
    case Cause.of(run) do
      "not_known" -> if agent_busy?(run), do: "agent_busy", else: "not_known"
      cause -> cause
    end
  end

  # ── Several jobs of one agent ─────────────────────────────────────────

  @doc """
  Whether another timed job of the agent runs, and has since before the time
  until which `run` may start.
  """
  @spec agent_busy?(Run.t()) :: boolean()
  def agent_busy?(%Run{} = run) do
    Repo.exists?(
      from(r in Run,
        where:
          r.agent_id == ^run.agent_id and r.job_id != ^run.job_id and r.status == "running" and
            r.started_at < ^run.start_by
      )
    )
  end

  # A due run whose start window is over goes on waiting while the agent does
  # another one. Both rows are locked.
  defp wait_for_others(%Job{status: "on"} = job, %Run{status: "due"} = run, now) do
    latest = latest_start(job, run)

    if DateTime.compare(now, run.start_by) != :lt and DateTime.compare(now, latest) == :lt and
         agent_busy?(run) do
      {:ok, run} = change(run, "due", start_by: latest, late: true, updated_at: now)
      run
    else
      run
    end
  end

  defp wait_for_others(_job, run, _now), do: run

  defp latest_start(job, run) do
    latest = DateTime.add(run.due_at, @wait_for_others_s, :second)
    if job.next_due_at, do: Enum.min([latest, job.next_due_at], DateTime), else: latest
  end

  @doc """
  A run that was `running` has ended, or is gone with its job: the due runs of
  the agent's other jobs get a whole new start window and new sends. Not one
  whose window was over before that run started.
  """
  @spec free_waiting(Run.t(), DateTime.t()) :: :ok
  def free_waiting(%Run{} = gone, %DateTime{} = now) do
    # Locked in one order, so two runs that end at once don't block each other.
    from(r in Run,
      join: j in Job,
      on: j.id == r.job_id,
      where:
        r.agent_id == ^gone.agent_id and r.job_id != ^gone.job_id and r.status == "due" and
          r.start_by > ^gone.started_at,
      order_by: [asc: r.id],
      lock: fragment("FOR UPDATE OF ?", r),
      select: {r, j}
    )
    |> Repo.all()
    |> Enum.each(fn {run, job} ->
      again = Enum.min([start_by(job, now), latest_start(job, run)], DateTime)
      # Never less than the window it had at its due time.
      until = Enum.max([again, start_by(job, run.due_at)], DateTime)

      {:ok, _} =
        change(run, "due",
          start_by: until,
          late: late?(now, run.due_at),
          sent_at: nil,
          send_count: 0,
          updated_at: now
        )
    end)
  end

  # The one way a stored run ends. The job row is locked.
  defp end_run(job, run, status, attrs, now) do
    report = report(job, status, attrs[:cause], now)
    set = attrs ++ Map.to_list(report) ++ [status: status, finished_at: now, updated_at: now]

    with {:ok, ended} <- change(run, run.status, set) do
      carry_held(ended)
      if run.status == "running", do: free_waiting(run, now)
      ended = pause_after_failures(job, ended, now)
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

  defp report(%Job{status: "paused"}, "missed", _cause, _now), do: %{report_state: "dropped"}

  defp report(job, status, cause, now) do
    if status == "missed" and cause not in @never_held and held_back?(job.id, cause, now) do
      %{report_state: "held"}
    else
      %{
        report_state: "due",
        report_message_id: UUIDv7.generate(),
        missed_before: held_count(job.id)
      }
    end
  end

  defp held_back?(job_id, cause, now) do
    reports =
      from(r in Run,
        where: r.job_id == ^job_id and r.report_state in ["due", "posted"],
        order_by: [desc: r.finished_at, desc: r.due_at],
        limit: 1,
        select: {r.status, r.finished_at}
      )

    reports =
      if cause == "previous_run_going",
        do: from(r in reports, where: r.status == "missed"),
        else: reports

    case Repo.one(reports) do
      {"missed", at} -> DateTime.diff(now, at) < @report_again_after_s
      _ -> false
    end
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

  # The run that pauses its job says so, for as long as it is kept.
  defp pause_after_failures(%Job{status: "on"} = job, %Run{status: status} = run, now)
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

    if length(last) == @failures_to_pause and Enum.all?(last, &(&1 in ["failed", "empty"])) do
      pause(job, "five_failures", now)
      core_check = Map.put(run.core_check || %{}, "paused_job", "five_failures")
      {:ok, run} = change(run, status, core_check: core_check)
      run
    else
      run
    end
  end

  defp pause_after_failures(_job, run, _now), do: run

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
  # others' reports. The run is locked for the runs of the agent's other jobs,
  # which change its `start_by` when they end.
  defp with_run(run_id, fun) do
    in_transaction(fn ->
      with true <- Platform.UUID.valid?(run_id),
           job_id when is_binary(job_id) <-
             Repo.one(from(r in Run, where: r.id == ^run_id, select: r.job_id)),
           %Job{} = job <- lock_job(job_id),
           %Run{} = run <-
             Repo.one(from(r in Run, where: r.id == ^run_id, lock: "FOR UPDATE")) do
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
