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
      reporter: Keyword.get(opts, :reporter, &nothing/2)
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:tick, opts}, _from, state) do
    {:reply, run_tick(Keyword.get_lazy(opts, :now, state.clock), state), state}
  end

  @impl true
  def handle_info(:tick, state) do
    run_tick(state.clock.(), state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp schedule(%{tick_ms: ms}) when is_integer(ms), do: Process.send_after(self(), :tick, ms)
  defp schedule(_state), do: :ok

  defp nothing(_run, _now), do: :ok

  defp run_tick(now, state) do
    expired = guard("ending overdue runs", [], fn -> Runs.expire(now) end)

    claimed =
      "reading due jobs"
      |> guard([], fn -> Runs.due_job_ids(now, @batch) end)
      |> Enum.flat_map(fn job_id ->
        case guard("job #{job_id}", :none, fn -> Runs.claim(job_id, now) end) do
          {:ok, run} -> [run]
          _ -> []
        end
      end)

    each("waking the agent", fn -> Runs.waiting(now, @batch) end, state.dispatcher, now)
    each("reporting", fn -> Runs.unreported(@batch) end, state.reporter, now)

    %{expired: expired, claimed: claimed}
  end

  defp each(what, read, handle, now) do
    for run <- guard(what, [], read) do
      guard("#{what}, run #{run.id}", :error, fn -> handle.(run, now) end)
    end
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
