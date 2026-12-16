defmodule Platform.Meetings.Readiness.Cache do
  @moduledoc """
  The 60 s cache behind `Platform.Meetings.Readiness.summary/0`, and the
  one-shot boot log (task 01a223a2 stage 1).

  An ETS-lifecycle owner: the table holds one row, written by whichever
  caller computed a fresh summary. It has no sweep; a stale row is simply
  recomputed on the next read.

  Boot log: once, `:meetings_readiness_boot_log_delay_ms` after start
  (default 10 s, so the Repo and a reconnecting voice runtime have a moment),
  it computes a fresh summary and logs one `[meetings] <piece> <state>
  <reason>` line per piece that is not ok. Codes only. It reads, never
  writes, and is off in the test env (`:meetings_readiness_boot_log`).
  """

  use GenServer

  alias Platform.Meetings.Readiness

  @table :meetings_readiness_cache

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The cached summary when younger than `ttl_ms`, else `:miss`."
  @spec fetch(non_neg_integer()) :: {:ok, Readiness.summary()} | :miss
  def fetch(ttl_ms) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, :summary) do
      [{:summary, at, value}] when now - at < ttl_ms -> {:ok, value}
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Store a freshly computed summary."
  @spec put(Readiness.summary()) :: :ok
  def put(summary) do
    :ets.insert(@table, {:summary, System.monotonic_time(:millisecond), summary})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Drop the cached summary (tests, and after a config change)."
  @spec clear() :: :ok
  def clear do
    :ets.delete(@table, :summary)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    if Application.get_env(:platform, :meetings_readiness_boot_log, true) do
      delay = Application.get_env(:platform, :meetings_readiness_boot_log_delay_ms, 10_000)
      Process.send_after(self(), :boot_log, delay)
    end

    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:boot_log, state) do
    clear()
    Readiness.log_not_ok(Readiness.summary())
    {:noreply, state}
  rescue
    _ -> {:noreply, state}
  end
end
