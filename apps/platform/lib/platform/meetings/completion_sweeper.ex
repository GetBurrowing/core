defmodule Platform.Meetings.CompletionSweeper do
  @moduledoc """
  The meeting sweep tick (every 30 s): retries persisted meeting completion
  runs after missing/offline roles or reconnects, and ends live DM calls whose
  room has sat empty past `Platform.Meetings.DmCall.stale_grace_seconds/0`
  (task 01a2391c stage 2).
  """
  use GenServer
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  @impl true
  def init(_opts) do
    Process.send_after(self(), :tick, 30_000)
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, state) do
    try do
      Platform.Meetings.Completion.sweep()
    rescue
      error ->
        require Logger
        Logger.warning("Meeting completion retry failed: #{Exception.message(error)}")
    end

    # A live DM call whose room emptied without a `room_finished` webhook
    # (task 01a2391c stage 2, ADR 0067). Completion skips DM calls, so this
    # is the only thing that ends one nobody calls again.
    try do
      Platform.Meetings.end_stale_dm_calls()
    rescue
      error ->
        require Logger
        Logger.warning("Ending stale DM calls failed: #{Exception.message(error)}")
    end

    Process.send_after(self(), :tick, 30_000)
    {:noreply, state}
  end
end
