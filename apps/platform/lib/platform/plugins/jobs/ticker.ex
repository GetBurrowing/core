defmodule Platform.Plugins.Jobs.Ticker do
  @moduledoc """
  Runs runtime plugins' scheduled jobs (task 01a25b38 stage 2). One ticker
  runs on every node, beside the loader, only while runtime plugins are on.

  Every `:plugins_jobs_tick_ms` (default 30 seconds) it closes stale
  `running` rows, then, for each plugin that is on
  (`Platform.Plugins.Registry.active_entries/0`) and each job it declares,
  asks `Platform.Plugins.Jobs.due/4` for the job's latest scheduled time and
  tries to claim it (`Platform.Plugins.Jobs.claim/4`). Only a won claim
  runs, in a task under `Platform.Plugins.Jobs.TaskSupervisor`, so the same
  time runs once per install whichever ticker gets there first. A tick
  never raises: a job, a plugin or the database failing is logged and the
  next tick tries again.

  The ticker holds no schedule of its own: a restart loses nothing.

  Options (test seams): `:name` (default `__MODULE__`), `:clock` (a
  zero-arity fun returning the current `DateTime`), `:tick_ms` (`:manual`
  for no timer; then only `tick/2` ticks) and `:task_supervisor`.
  """

  use GenServer

  require Logger

  alias Platform.Plugins.{Jobs, Registry}

  @default_tick_ms 30_000

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Ticks now in the calling ticker and returns the statuses of the runs it
  started, `[{plugin, job, status}]`. With `await: true` (test seam) it
  waits for those runs to finish; otherwise each status is `"running"`.
  `now:` overrides the clock for this tick.
  """
  @spec tick(GenServer.server(), keyword()) :: [{String.t(), String.t(), String.t()}]
  def tick(server \\ __MODULE__, opts \\ []), do: GenServer.call(server, {:tick, opts}, :infinity)

  @impl true
  def init(opts) do
    state = %{
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      tick_ms:
        Keyword.get_lazy(opts, :tick_ms, fn ->
          Application.get_env(:platform, :plugins_jobs_tick_ms, @default_tick_ms)
        end),
      task_supervisor: Keyword.get(opts, :task_supervisor, Platform.Plugins.Jobs.TaskSupervisor)
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:tick, opts}, _from, state) do
    now = Keyword.get_lazy(opts, :now, state.clock)
    {:reply, run_tick(now, state, Keyword.get(opts, :await, false)), state}
  end

  @impl true
  def handle_info(:tick, state) do
    run_tick(state.clock.(), state, false)
    schedule(state)
    {:noreply, state}
  end

  # Replies and exits of the runner tasks: their results are already
  # written by the runner itself.
  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  defp schedule(%{tick_ms: ms}) when is_integer(ms) and ms > 0,
    do: Process.send_after(self(), :tick, ms)

  defp schedule(_state), do: :ok

  defp run_tick(now, state, await?) do
    entries = Registry.active_entries()
    guard("closing stale runs", fn -> Jobs.expire_stale(now, timeout_lookup(entries)) end)

    late_after = max(2 * tick_ms(state), 90_000)

    started =
      for {name, module} <- entries,
          job <- Jobs.declared(module),
          started =
            guard("#{name}/#{job[:name]}", fn -> start_due(name, job, now, late_after, state) end),
          started not in [nil, :error],
          do: started

    if await?,
      do: Enum.map(started, fn {name, job, task} -> {name, job, await(task)} end),
      else: Enum.map(started, fn {name, job, _task} -> {name, job, "running"} end)
  end

  defp start_due(name, job, now, late_after, state) do
    with {:due, at, late?} <- Jobs.due(name, job, now, late_after_ms: late_after),
         {:ok, run_id} <- Jobs.claim(name, job.name, at, late: late?, now: now) do
      ctx = %{plugin: name, job: job.name, scheduled_for: at, late?: late?}
      sup = state.task_supervisor

      task =
        Task.Supervisor.async_nolink(sup, fn -> Jobs.execute(run_id, name, job, ctx, sup) end,
          shutdown: :brutal_kill
        )

      {name, job.name, task}
    else
      _ -> nil
    end
  end

  defp await(task) do
    case Task.yield(task, :infinity) do
      {:ok, status} -> status
      _ -> "failed"
    end
  end

  defp tick_ms(%{tick_ms: ms}) when is_integer(ms) and ms > 0, do: ms
  defp tick_ms(_state), do: @default_tick_ms

  defp timeout_lookup(entries) do
    timeouts =
      for {name, module} <- entries, job <- Jobs.declared(module), into: %{} do
        {{name, job[:name]}, Jobs.timeout_of(job)}
      end

    &Map.get(timeouts, &1)
  end

  defp guard(what, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("[Plugins.Jobs] #{what}: " <> Exception.message(error))
      :error
  catch
    kind, reason ->
      Logger.warning("[Plugins.Jobs] #{what}: #{kind} #{inspect(reason, limit: 5)}")
      :error
  end
end
