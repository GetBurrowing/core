defmodule Platform.AgentJobs.Ticker do
  @moduledoc """
  Looks at the timed jobs of agents every 30 seconds (task 01a2a5fc). On the
  full role only.

  A tick ends runs past their deadline, claims the due times that have come
  (at most 100 jobs, the longest waiting first), hands every run that waits
  for its agent to the dispatcher, and every ended run whose report is due to
  the reporter. It holds no schedule: all of it is read from the database on
  every tick, so a restart loses nothing. It never raises; each step that
  fails is logged and tried again on the next tick.

  Runs that can't move on must not hold up the others. A tick goes through the
  waiting runs and the due reports page by page, up to 2,000 of each, and
  the next tick goes on where this one stopped. A job that can't be claimed is
  passed over while there are others to claim. Within a page the oldest due
  time comes first.

  Options:

    * `:dispatcher`: `fn run, now -> any end`, wakes the agent. It is called
      on every tick while a run is `due`, and decides itself whether to send.
    * `:reporter`: `fn run, now -> any end`, posts the report and then calls
      `Platform.AgentJobs.Runs.reported/3`.
    * test seams: `:name`, `:clock` and `:tick_ms` (`:manual` for no timer;
      then only `tick/2` ticks).

  Without them nobody is woken and nothing is posted.
  """

  use GenServer

  require Logger

  alias Platform.AgentJobs.Runs

  @tick_ms 30_000
  @batch 100
  @pages 20

  @doc false
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Ticks now and returns the runs this tick ended and claimed. `now:` stands in
  for the clock.
  """
  @spec tick(GenServer.server(), keyword()) :: %{
          expired: [Platform.AgentJobs.Run.t()],
          claimed: [Platform.AgentJobs.Run.t()]
        }
  def tick(server \\ __MODULE__, opts \\ []), do: GenServer.call(server, {:tick, opts}, :infinity)

  @impl true
  def init(opts) do
    state = %{
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
      dispatcher: Keyword.get(opts, :dispatcher, &nothing/2),
      reporter: Keyword.get(opts, :reporter, &nothing/2),
      # Where the last tick stopped, and the jobs it could not claim.
      waiting_after: nil,
      report_after: nil,
      failing: []
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:tick, opts}, _from, state) do
    {result, state} = run_tick(Keyword.get_lazy(opts, :now, state.clock), state)
    {:reply, result, state}
  end

  @impl true
  def handle_info(:tick, state) do
    {_result, state} = run_tick(state.clock.(), state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule(%{tick_ms: ms}) when is_integer(ms), do: Process.send_after(self(), :tick, ms)
  defp schedule(_state), do: :ok

  defp nothing(_run, _now), do: :ok

  defp run_tick(now, state) do
    expired = guard("ending overdue runs", [], fn -> Runs.expire(now) end)
    {claimed, state} = claim(now, state)

    waiting_after =
      each(
        "waking the agent",
        &Runs.waiting(now, &1, @batch),
        state.dispatcher,
        now,
        state.waiting_after
      )

    report_after =
      each("reporting", &Runs.unreported(&1, @batch), state.reporter, now, state.report_after)

    {%{expired: expired, claimed: claimed},
     %{state | waiting_after: waiting_after, report_after: report_after}}
  end

  defp claim(now, state) do
    job_ids =
      guard("reading due jobs", [], fn -> Runs.due_job_ids(now, @batch, state.failing) end)

    results =
      Enum.map(job_ids, fn job_id ->
        {job_id, guard("job #{job_id}", :failed, fn -> Runs.claim(job_id, now) end)}
      end)

    failed = for {job_id, :failed} <- results, do: job_id
    # A full pass: others may wait behind it. Else every job gets its next try.
    failing = if length(job_ids) == @batch, do: state.failing ++ failed, else: []

    {for({_job_id, {:ok, run}} <- results, do: run), %{state | failing: failing}}
  end

  # Handles the pages after `after_id`. Returns where to go on: nil once the
  # last page is done, so the next tick starts from the beginning.
  defp each(what, read, handle, now, after_id, pages \\ @pages)
  defp each(_what, _read, _handle, _now, after_id, 0), do: after_id

  defp each(what, read, handle, now, after_id, pages) do
    runs = guard(what, [], fn -> read.(after_id) end)

    for run <- Enum.sort_by(runs, & &1.due_at, DateTime) do
      guard("#{what}, run #{run.id}", :error, fn -> handle.(run, now) end)
    end

    if length(runs) < @batch,
      do: nil,
      else: each(what, read, handle, now, List.last(runs).id, pages - 1)
  end

  defp guard(what, otherwise, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("[AgentJobs] #{what}: " <> Exception.message(error))
      otherwise
  catch
    kind, reason ->
      Logger.warning("[AgentJobs] #{what}: #{kind} #{inspect(reason, limit: 5)}")
      otherwise
  end
end
