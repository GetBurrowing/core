defmodule Platform.Updates.HoldWatcher do
  @moduledoc """
  Periodic driver for `Platform.Updates.Holds.observe/2` (task 01a24683
  stage 1): the single writer of `update_holds`.

  The first sweep runs 30 seconds after boot, then one every 5 minutes. Each
  sweep reads the updater's status.json through `Platform.Updates.status/0`
  and records what it says about a held release. An install with no updater
  (`:not_installed`) or an unreadable status writes nothing.

  Started from `Platform.Application` behind `:start_update_hold_watcher`
  (default true, false in test; runtime env `BURROW_UPDATE_HOLD_NOTICES=off`
  sets it false). Options: `:first_sweep_ms`, `:interval_ms`, `:name`;
  `config :platform, Platform.Updates.HoldWatcher` supplies the first two.
  """

  use GenServer

  require Logger

  alias Platform.BackgroundSweep
  alias Platform.Updates
  alias Platform.Updates.HoldNotices
  alias Platform.Updates.Holds

  @default_first_sweep_ms 30_000
  @default_interval_ms 300_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Run one sweep now. `:status` replaces the status.json read and `:now` the
  clock, so a test never touches the file. Records the observation, then
  hands it to `Platform.Updates.HoldNotices.deliver/2` (task 01a24683 stage
  2), which sends or rewrites the admins' notices. Returns `Holds.observe/2`'s
  result.
  """
  @spec sweep(keyword()) :: Holds.result()
  def sweep(opts \\ []) do
    status = Keyword.get_lazy(opts, :status, &Updates.status/0)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    result = Holds.observe(status, now)
    HoldNotices.deliver(result, now)
    result
  end

  @impl GenServer
  def init(opts) do
    config = Application.get_env(:platform, __MODULE__, [])

    state = %{
      interval_ms:
        Keyword.get(opts, :interval_ms) ||
          Keyword.get(config, :interval_ms, @default_interval_ms)
    }

    first =
      Keyword.get(opts, :first_sweep_ms) ||
        Keyword.get(config, :first_sweep_ms, @default_first_sweep_ms)

    Process.send_after(self(), :sweep, first)
    {:ok, state}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    # A failed sweep (a database blip) must not stop the next one.
    try do
      BackgroundSweep.turn(__MODULE__, &sweep/0)
    rescue
      error ->
        Logger.error("[Updates.HoldWatcher] sweep raised error=#{inspect(error.__struct__)}")
    end

    Process.send_after(self(), :sweep, state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}
end
