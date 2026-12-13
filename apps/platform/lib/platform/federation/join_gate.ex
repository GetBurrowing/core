defmodule Platform.Federation.JoinGate do
  @max_hold_ms 30_000

  @moduledoc """
  Single-flight gate for `PlatformWeb.RuntimeChannel` joins, one slot per
  `runtime_id` (task 01a2522c).

  A runtime in a tight rejoin loop used to run its join's database section
  once per attempt, concurrently. While the database stalled on writes, each
  of those attempts held a pool connection waiting on the same row lock, and
  a single runtime could empty the pool. The gate bounds exactly that
  quantity: at most one join per runtime is inside the database section at a
  time; a second one is refused before it touches the Repo.

  A time-window rate limit would bound joins per minute, not concurrency, so
  it would either still overlap during a stall or refuse healthy reconnects.

  The slot is an ETS row `{runtime_id, holder_pid, acquired_at_ms}` in a
  public table owned by this process. A slot whose holder is dead, or that
  is older than #{@max_hold_ms} ms, is taken over atomically, so a crashed or
  wedged join cannot lock its runtime out for good.

  Per node by design: each node bounds its own pool. A runtime that rejoins
  through different nodes holds at most one connection on each.
  """
  use GenServer

  @table __MODULE__

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Take the slot for `runtime_id` for the calling process. Returns `:ok`, or
  `{:error, :in_flight}` when a live process acquired it less than
  #{@max_hold_ms} ms ago.
  """
  @spec acquire(String.t(), integer()) :: :ok | {:error, :in_flight}
  def acquire(runtime_id, now_ms \\ System.monotonic_time(:millisecond)) do
    if :ets.insert_new(@table, {runtime_id, self(), now_ms}) do
      :ok
    else
      case :ets.lookup(@table, runtime_id) do
        [{^runtime_id, pid, at} = held] ->
          if Process.alive?(pid) and now_ms - at < @max_hold_ms,
            do: {:error, :in_flight},
            else: take_over(held, now_ms)

        # Released between the insert and the lookup.
        [] ->
          acquire(runtime_id, now_ms)
      end
    end
  end

  @doc "Release the slot for `runtime_id` if, and only if, the caller holds it."
  @spec release(String.t()) :: :ok
  def release(runtime_id) do
    :ets.match_delete(@table, {runtime_id, self(), :_})
    :ok
  end

  # Replace exactly the stale row we read; if another process got there
  # first, it holds the slot now.
  defp take_over({runtime_id, _pid, _at} = held, now_ms) do
    case :ets.select_replace(@table, [{held, [], [{:const, {runtime_id, self(), now_ms}}]}]) do
      1 -> :ok
      0 -> {:error, :in_flight}
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])
    {:ok, %{}}
  end
end
