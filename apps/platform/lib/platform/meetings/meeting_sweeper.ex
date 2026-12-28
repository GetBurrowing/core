defmodule Platform.Meetings.MeetingSweeper do
  @moduledoc """
  The meeting sweep tick (every 30 s): retries persisted meeting completion
  runs after missing/offline roles or reconnects (`Completion.sweep/1`: at every
  tick the meetings of the last two days, at the first tick and then once an hour
  the older ones too), and ends live DM calls whose
  room has sat empty past `Platform.Meetings.DmCall.stale_grace_seconds/0`
  (task 01a2391c stage 2).
  """
  use GenServer

  @older_every_ms 3_600_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  @impl true
  def init(_opts) do
    Process.send_after(self(), :tick, 30_000)
    # When the older meetings had their turn, in monotonic ms. Nil: never.
    {:ok, nil}
  end

  @impl true
  def handle_info(:tick, older_at) do
    now = System.monotonic_time(:millisecond)
    older? = is_nil(older_at) or now - older_at >= @older_every_ms

    try do
      Platform.Meetings.Completion.sweep(older?: older?)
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
    {:noreply, if(older?, do: now, else: older_at)}
  end
end
