defmodule Platform.Federation.Peers.MentionLimit do
  @moduledoc """
  How many local participants a peer install's messages may notify (task
  01a2b37e, ADR 0054 "Mentions between installs").

  Fixed 10-minute windows, counted in notified targets:

    * `author_limit/0` per (peer, remote author key);
    * `peer_limit/0` per peer.

  The author key is chosen by the peer, so a peer can rotate it: the per-peer
  limit is the real bound. It is checked first, so a peer over it adds no
  further author counters. A message that does not fit is refused whole and
  counts nothing.

  Agent wakes have a bucket of their own (`take_wakes/3`): `wake_limit/0` per
  shared channel, all agents and senders together. It is what bounds a peer
  that lies about who wrote a message. Only agents are held back by it; the
  people in the same message are notified all the same.

  One ETS counter per bucket, owned by this GenServer for the table's
  lifecycle (the `Platform.SupportAccess.JunkLimit` shape). Per node, lost on
  restart.
  """
  use GenServer

  @table :federation_mention_limit
  @window_ms 600_000
  @sweep_interval_ms 300_000
  @author_limit 10
  @peer_limit 60
  @wake_limit 6

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Notified targets allowed per (peer, remote author) and window."
  def author_limit, do: @author_limit

  @doc "Notified targets allowed per peer and window."
  def peer_limit, do: @peer_limit

  @doc "Agent wakes allowed per shared channel and window."
  def wake_limit, do: @wake_limit

  @doc "Reserves `count` agent wakes in `space_id`, or refuses them all."
  @spec take_wakes(String.t(), pos_integer(), integer()) :: :ok | {:error, :wake_limit}
  def take_wakes(space_id, count, now_ms \\ System.system_time(:millisecond)) do
    if reserve(wakes(space_id, now_ms), count, @wake_limit),
      do: :ok,
      else: {:error, :wake_limit}
  end

  @doc "Gives back wakes of a message that notified nobody after all (same `now_ms`)."
  @spec return_wakes(String.t(), pos_integer(), integer()) :: :ok
  def return_wakes(space_id, count, now_ms) do
    give_back(wakes(space_id, now_ms), count)
    :ok
  end

  defp wakes(space_id, now_ms), do: {{:wakes, space_id}, div(now_ms, @window_ms)}

  @doc """
  Reserves `count` notifications for one message, or refuses the whole
  message, naming the limit it would exceed.
  """
  @spec take(String.t(), String.t(), pos_integer(), integer()) ::
          :ok | {:error, :peer_limit | :author_limit}
  def take(peer_id, author_key, count, now_ms \\ System.system_time(:millisecond)) do
    window = div(now_ms, @window_ms)
    peer = {{:peer, peer_id}, window}
    author = {{:author, peer_id, author_key}, window}

    cond do
      not reserve(peer, count, @peer_limit) ->
        {:error, :peer_limit}

      not reserve(author, count, @author_limit) ->
        give_back(peer, count)
        {:error, :author_limit}

      true ->
        :ok
    end
  end

  # Add first, then look: two concurrent callers can never both fit into the
  # last place.
  defp reserve(bucket, count, limit) do
    if :ets.update_counter(@table, bucket, {2, count}, {bucket, 0}) <= limit do
      true
    else
      give_back(bucket, count)
      false
    end
  end

  defp give_back(bucket, count), do: :ets.update_counter(@table, bucket, {2, -count}, {bucket, 0})

  @doc false
  def reset, do: :ets.delete_all_objects(@table)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    current = div(System.system_time(:millisecond), @window_ms)
    :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", current}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end
