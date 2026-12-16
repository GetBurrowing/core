defmodule Platform.Plugins.Jobs do
  @moduledoc """
  Scheduled jobs of runtime plugins (task 01a25b38 stage 2, plugin API 1;
  `0065-runtime-plugins.md § 15. Scheduled jobs`).
  A plugin declares them with `jobs/0` (`t:Platform.Extension.job/0`);
  `Platform.Plugins.Jobs.Ticker`, one on every node, asks this module what is
  due and runs it. Every database call for jobs is here.

  ## Once per install per scheduled time

  A job is due at the latest time its cron schedule names at or before now
  (`Platform.Responsibilities.Cron.previous_fire_at_or_before/3`). A node
  runs it only if its insert of the run row wins: `claim/3` is
  `INSERT ... ON CONFLICT (plugin, job, scheduled_for) DO NOTHING
  RETURNING id`, and only the node that gets a row back runs. There is no
  leader and no node-local clock: the schedule is read from the database on
  every tick, so it survives a restart and a node joining or leaving.

  ## What runs, and what does not

    * After a restart only the MOST RECENT missed time runs, once, marked
      late. Older missed times are neither run nor written.
    * While a plugin is off its times are not run, and they are not replayed
      when it comes back on: no time before the plugin's `:on_since`
      (`Platform.Plugins.Registry`) runs. `summary/2` derives
      `missed_while_off` from the gap instead.
    * No retry within a time: the next try is the next scheduled time.
    * A run that returns `{:error, message}`, raises, throws or exits is
      recorded `failed`; one past its `timeout_ms` is killed and recorded
      `timed_out` with `Stopped after <limit> without finishing`. Nothing
      propagates: the plugin stays on and the node keeps serving.
    * A `running` row older than its timeout plus 60 seconds (its node died
      mid-run) is marked `timed_out` by the next tick on any node.
    * The latest 50 runs per job are kept; older rows are pruned after each
      run.

  After each run `{:plugin_changed, name, :job_ran}` is broadcast on core's
  own plugins topic (`Platform.Plugins.Loader.topic/0`), which core's admin
  page subscribes to. Plugins are never pointed at that topic.

  ## Timezone

  Schedules are read in the install's timezone: the IANA zone in
  `config :platform, :plugins_jobs_timezone`. Core has no install-wide zone
  setting today, so when that is unset or not a zone the database knows,
  schedules are read in `Etc/UTC`.

  ## Durable events (later)

  `claim/3` is public so a later event runner can claim through the same
  table instead of a second runner. Today it takes a scheduled time only.
  """

  import Ecto.Query

  require Logger

  alias Platform.Plugins.{JobRun, Registry}
  alias Platform.Repo
  alias Platform.Responsibilities.Cron

  @default_timeout 300_000
  @max_timeout 1_800_000
  @stale_grace_ms 60_000
  @keep 50
  @missed_cap 99
  @failed ~w(failed timed_out)

  @doc "The default `timeout_ms` of a job that does not set one."
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_timeout

  @doc "The IANA zone schedules are read in (see the moduledoc)."
  @spec timezone() :: String.t()
  def timezone do
    case Application.get_env(:platform, :plugins_jobs_timezone) do
      zone when is_binary(zone) and zone != "" ->
        case DateTime.shift_zone(DateTime.utc_now(), zone) do
          {:ok, _} -> zone
          _ -> "Etc/UTC"
        end

      _ ->
        "Etc/UTC"
    end
  end

  @doc """
  The jobs `module` declares, or `[]` when it declares none or `jobs/0`
  raises. The loader has already refused a plugin with a bad declaration.
  """
  @spec declared(module() | nil) :: [map()]
  def declared(nil), do: []

  def declared(module) do
    if function_exported?(module, :jobs, 0) do
      case module.jobs() do
        jobs when is_list(jobs) -> Enum.filter(jobs, &is_map/1)
        _ -> []
      end
    else
      []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Whether `job` of plugin `name` is due at `now`: `{:due, scheduled_for,
  late?}` for the latest scheduled time at or before `now` that is not
  before the plugin's `:on_since`, else `:not_due`. Whether it already ran
  is the claim's to decide. `late?` is true when that time is more than
  `late_after_ms` (default 90 seconds) old.
  """
  @spec due(String.t(), map(), DateTime.t(), keyword()) ::
          {:due, DateTime.t(), boolean()} | :not_due
  def due(name, job, %DateTime{} = now, opts \\ []) do
    late_after = Keyword.get(opts, :late_after_ms, 90_000)

    with {:ok, spec} <- Cron.parse(job.schedule),
         {:ok, at} <- Cron.previous_fire_at_or_before(now, spec, timezone: timezone()),
         %DateTime{} = on_since <- on_since(name),
         true <- DateTime.compare(at, on_since) != :lt do
      {:due, at, DateTime.diff(now, at, :millisecond) > late_after}
    else
      _ -> :not_due
    end
  end

  defp on_since(name) do
    case Registry.status(name) do
      %{on_since: %DateTime{} = at} -> at
      %{loaded_at: %DateTime{} = at} -> at
      _ -> nil
    end
  end

  @doc """
  Claims the run of `job` of plugin `plugin` at `scheduled_for`: inserts its
  `running` row unless one exists. `{:ok, run_id}` for the one caller that
  inserted it, `:taken` for every other. `opts`: `:late` (boolean),
  `:now` (the start time, default now).
  """
  @spec claim(String.t(), String.t(), DateTime.t(), keyword()) :: {:ok, binary()} | :taken
  def claim(plugin, job, %DateTime{} = scheduled_for, opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    row = %{
      id: Platform.Types.UUIDv7.generate(),
      plugin: plugin,
      job: job,
      scheduled_for: scheduled_for,
      status: "running",
      node: Atom.to_string(node()),
      started_at: now,
      late: Keyword.get(opts, :late, false) == true,
      inserted_at: now
    }

    case Repo.insert_all(JobRun, [row],
           on_conflict: :nothing,
           conflict_target: [:plugin, :job, :scheduled_for],
           returning: [:id]
         ) do
      {1, [%{id: id}]} -> {:ok, id}
      _ -> :taken
    end
  end

  @doc """
  Runs `job` for the claimed run `run_id`, bounded by its `timeout_ms`,
  records the result, prunes old runs and broadcasts `:job_ran`. The run
  happens in a task under `task_supervisor`, linked to nothing of the
  plugin's or the ticker's. Returns the recorded status.
  """
  @spec execute(binary(), String.t(), map(), map(), atom() | pid()) :: String.t()
  def execute(run_id, plugin, job, ctx, task_supervisor) do
    timeout = timeout_of(job)

    task =
      Task.Supervisor.async_nolink(task_supervisor, fn -> guarded_run(job, ctx) end,
        shutdown: :brutal_kill
      )

    {status, error} =
      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, :ok} ->
          {"ok", nil}

        {:ok, {:error, message}} when is_binary(message) ->
          {"failed", one_line(message)}

        {:ok, {:__raised__, text}} ->
          {"failed", text}

        {:ok, other} ->
          {"failed", "Returned #{inspect(other, limit: 5)}, not :ok or {:error, message}"}

        {:exit, reason} ->
          {"failed", one_line("Exited: " <> inspect(reason, limit: 5))}

        nil ->
          {"timed_out", stopped_after(timeout)}
      end

    finish(run_id, status, error)
    prune(plugin, job.name)
    broadcast(plugin)
    status
  end

  defp guarded_run(job, ctx) do
    job.run.(ctx)
  rescue
    error -> {:__raised__, failure_text(:error, error, __STACKTRACE__)}
  catch
    kind, reason -> {:__raised__, failure_text(kind, reason, __STACKTRACE__)}
  end

  # The one-line message, then the first three stack lines for the
  # expandable block.
  defp failure_text(kind, reason, stacktrace) do
    banner =
      kind
      |> Exception.format_banner(reason, stacktrace)
      |> String.replace_prefix("** ", "")
      |> one_line()

    lines = stacktrace |> Enum.take(3) |> Enum.map(&Exception.format_stacktrace_entry/1)
    Enum.join([banner | lines], "\n")
  end

  defp one_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.trim()

  @doc false
  def timeout_of(job) do
    case job[:timeout_ms] do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @default_timeout
    end
  end

  @doc "`Stopped after <limit> without finishing`, the limit in plain words."
  @spec stopped_after(pos_integer()) :: String.t()
  def stopped_after(ms), do: "Stopped after #{duration(ms)} without finishing"

  defp duration(ms) when rem(ms, 60_000) == 0, do: plural(div(ms, 60_000), "minute")
  defp duration(ms), do: plural(max(div(ms, 1000), 1), "second")

  defp plural(1, unit), do: "1 #{unit}"
  defp plural(n, unit), do: "#{n} #{unit}s"

  @doc false
  # Records a run's result; a row a stale sweep already closed keeps that.
  def finish(run_id, status, error) do
    from(r in JobRun, where: r.id == ^run_id and r.status == "running")
    |> Repo.update_all(set: [status: status, error: error, finished_at: DateTime.utc_now()])

    :ok
  end

  @doc """
  Marks every `running` row whose start is older than its job's timeout plus
  60 seconds as `timed_out` (its node died mid-run). `timeout_for` maps
  `{plugin, job}` to a timeout in ms, `nil` for a job no longer declared,
  which gets the longest timeout a job may have. Returns how many it closed.
  """
  @spec expire_stale(DateTime.t(), ({String.t(), String.t()} -> pos_integer() | nil)) ::
          non_neg_integer()
  def expire_stale(%DateTime{} = now, timeout_for) do
    cutoff = DateTime.add(now, -@stale_grace_ms, :millisecond)

    from(r in JobRun,
      where: r.status == "running" and r.started_at < ^cutoff,
      select: {r.id, r.plugin, r.job, r.started_at}
    )
    |> Repo.all()
    |> Enum.count(fn {id, plugin, job, started_at} ->
      timeout = timeout_for.({plugin, job}) || @max_timeout

      if DateTime.diff(now, started_at, :millisecond) > timeout + @stale_grace_ms do
        {n, _} =
          from(r in JobRun, where: r.id == ^id and r.status == "running")
          |> Repo.update_all(
            set: [status: "timed_out", error: stopped_after(timeout), finished_at: now]
          )

        n == 1
      else
        false
      end
    end)
  end

  @doc false
  # Keeps the latest #{@keep} runs of one job.
  def prune(plugin, job) do
    Repo.query!(
      """
      DELETE FROM plugin_job_runs WHERE id IN (
        SELECT id FROM (
          SELECT id, row_number() OVER (ORDER BY scheduled_for DESC) AS n
          FROM plugin_job_runs WHERE plugin = $1 AND job = $2
        ) ranked WHERE n > $3
      )
      """,
      [plugin, job, @keep]
    )

    :ok
  rescue
    error ->
      Logger.warning(
        "[Plugins.Jobs] pruning #{plugin}/#{job} failed: #{Exception.message(error)}"
      )

      :ok
  end

  defp broadcast(plugin) do
    Phoenix.PubSub.broadcast(
      Platform.PubSub,
      Platform.Plugins.Loader.topic(),
      {:plugin_changed, plugin, :job_ran}
    )
  rescue
    _ -> :ok
  end

  # ── Readers ──────────────────────────────────────────────────────────

  @doc """
  The runs of `job` of plugin `plugin`, newest scheduled time first (at most
  the #{@keep} kept).
  """
  @spec runs(String.t(), String.t()) :: [JobRun.t()]
  def runs(plugin, job) do
    from(r in JobRun,
      where: r.plugin == ^plugin and r.job == ^job,
      order_by: [desc: r.scheduled_for]
    )
    |> Repo.all()
  end

  @doc """
  One map per job plugin `plugin` declares while on, failed jobs first:

    * `:name`, `:label`;
    * `:state` — `:scheduled` (never run), `:ok`, `:running` or `:failed`
      (the last run failed or timed out);
    * `:last_run` — `%{scheduled_for, started_at, finished_at, status}` or nil;
    * `:next_run` — the next scheduled time after `now` (UTC), or nil;
    * `:failed_in_a_row` and `:failing_since` (the scheduled time of the
      first failure of the current streak, or nil);
    * `:error` (the last failure's one line) and `:error_lines` (up to three
      stack lines);
    * `:late?` — the last run caught up a time missed during a restart;
    * `:missed_while_off` — the scheduled times between the last run and
      the time the plugin came back on: an integer up to #{@missed_cap}, or
      `"99+"` beyond.
  """
  @spec summary(String.t(), DateTime.t()) :: [map()]
  def summary(plugin, now \\ DateTime.utc_now()) do
    plugin
    |> Registry.active_module()
    |> declared()
    |> Enum.map(&job_summary(plugin, &1, now))
    |> Enum.sort_by(&if(&1.state == :failed, do: 0, else: 1))
  end

  defp job_summary(plugin, job, now) do
    rows = runs(plugin, job.name)
    last = List.first(rows)
    streak = Enum.take_while(rows, &(&1.status in @failed))
    spec = parsed(job.schedule)
    {error, error_lines} = error_parts(last)

    %{
      name: job.name,
      label: job.label,
      state: state(last),
      last_run:
        last &&
          Map.take(last, [:scheduled_for, :started_at, :finished_at, :status]),
      next_run: next_run(spec, now),
      failed_in_a_row: length(streak),
      failing_since: if(streak != [], do: List.last(streak).scheduled_for),
      error: error,
      error_lines: error_lines,
      late?: (last && last.late) == true,
      missed_while_off: missed_while_off(plugin, spec, last)
    }
  end

  defp parsed(schedule) do
    case Cron.parse(schedule) do
      {:ok, spec} -> spec
      _ -> nil
    end
  end

  defp state(nil), do: :scheduled
  defp state(%{status: "running"}), do: :running
  defp state(%{status: "ok"}), do: :ok
  defp state(_), do: :failed

  defp error_parts(%{status: status, error: error}) when status in @failed and is_binary(error) do
    [first | rest] = String.split(error, "\n")
    {first, rest}
  end

  defp error_parts(_), do: {nil, []}

  defp next_run(nil, _now), do: nil

  defp next_run(spec, now) do
    case Cron.next_fire_after(now, spec, timezone: timezone()) do
      {:ok, at} -> at
      _ -> nil
    end
  end

  defp missed_while_off(_plugin, nil, _last), do: 0
  defp missed_while_off(_plugin, _spec, nil), do: 0

  defp missed_while_off(plugin, spec, last) do
    case on_since(plugin) do
      %DateTime{} = on_since ->
        if DateTime.compare(on_since, last.scheduled_for) == :gt,
          do: count_between(spec, last.scheduled_for, on_since, 0),
          else: 0

      _ ->
        0
    end
  end

  # Scheduled times strictly after `from` and strictly before `until`.
  defp count_between(_spec, _from, _until, n) when n > @missed_cap, do: "99+"

  defp count_between(spec, from, until, n) do
    case Cron.next_fire_after(from, spec, timezone: timezone()) do
      {:ok, at} ->
        if DateTime.compare(at, until) == :lt,
          do: count_between(spec, at, until, n + 1),
          else: n

      _ ->
        n
    end
  end

  @doc """
  How many distinct jobs of plugin `plugin` have a recorded run. What an Off
  plugin's row counts as the jobs that will not run while it is off: its
  code, and so its `jobs/0`, is not loaded then.
  """
  @spec recorded_job_count(String.t()) :: non_neg_integer()
  def recorded_job_count(plugin) do
    from(r in JobRun, where: r.plugin == ^plugin, select: count(r.job, :distinct))
    |> Repo.one()
  end

  @doc """
  How many jobs' LAST run failed or timed out, on the plugins this boot's
  loader has seen (`Platform.Plugins.statuses/0`): a removed plugin's jobs
  drop out.
  """
  @spec failed_count() :: non_neg_integer()
  def failed_count do
    names = Enum.map(Platform.Plugins.statuses(), & &1.name)

    latest =
      from(r in JobRun,
        where: r.plugin in ^names,
        distinct: [r.plugin, r.job],
        order_by: [asc: r.plugin, asc: r.job, desc: r.scheduled_for],
        select: %{status: r.status}
      )

    from(l in subquery(latest), where: l.status in ^@failed, select: count())
    |> Repo.one()
  end
end
