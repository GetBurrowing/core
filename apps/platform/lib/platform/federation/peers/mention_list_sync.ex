defmodule Platform.Federation.Peers.MentionListSync do
  @moduledoc """
  Tells every active peer which members of each shared channel it may mention
  (task 01a2b37e stage 4): a `space.mentionables` envelope per channel, built by
  `Platform.Federation.Peers.MentionList`.

  A round runs every 60 s, and for one peer at once after this install's setting
  for a channel with it changed (`peer_changed/1`). A list is sent only when it
  differs from the last one that peer acknowledged. That memory is this
  process's own, so a restart sends every list once more.

  ## Never through the message queue

  An install older than this answers `unsupported_type` with a 400. In
  `Platform.Federation.Peers.PeerConnection` a refusal is retried and opens the
  peer's circuit breaker, which would hold back every message to it. So the
  envelope goes straight out through `Client.send_envelope/3`, and nothing here
  touches the connection. After `unsupported_type` the peer is left alone for an
  hour.

  ## One slow peer delays nobody

  Each peer has its own task under `Platform.TaskSupervisor`, never two at once,
  so its lists arrive in the order they were built. A change that arrives while
  the task runs starts one more when it is done. After a failure the last
  acknowledged list is forgotten: a send that timed out may have been stored.

  Federation off: `start_link/1` answers `:ignore`, as `Peers.Boot` does.
  """

  use GenServer

  require Logger

  alias Platform.Federation.Peers
  alias Platform.Federation.Peers.Client
  alias Platform.Federation.Peers.Config
  alias Platform.Federation.Peers.Envelope
  alias Platform.Federation.Peers.MentionList
  alias Platform.Federation.Peers.Peer
  alias Platform.Federation.Peers.PeerConnection
  alias Platform.Federation.Peers.SharedSpaces

  @interval_ms 60_000
  @unsupported_hold_ms 3_600_000

  @doc """
  Options: `:name` (default this module), `:interval` (ms between rounds) and
  `:unsupported_hold` (ms to leave a peer alone after `unsupported_type`).
  """
  def start_link(opts \\ []) do
    if Config.enabled?() do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @doc "Sends the peer's changed lists now, if this node runs the sync. Always `:ok`."
  @spec peer_changed(String.t(), GenServer.server()) :: :ok
  def peer_changed(peer_id, server \\ __MODULE__) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:peer_changed, peer_id})
    :ok
  end

  @doc "Runs a round now and returns once no task is running (tests)."
  @spec sync(GenServer.server()) :: :ok
  def sync(server \\ __MODULE__), do: GenServer.call(server, :sync, 30_000)

  @impl true
  def init(opts) do
    send(self(), :round)

    {:ok,
     %{
       interval: Keyword.get(opts, :interval, @interval_ms),
       unsupported_hold: Keyword.get(opts, :unsupported_hold, @unsupported_hold_ms),
       # peer id => %{shared space id => digest of the last acknowledged list}
       acked: %{},
       # task ref => peer id
       running: %{},
       again: MapSet.new(),
       # peer id => monotonic ms until which it is left alone
       held: %{},
       # peer id => the last error logged, so a lasting one is one line
       errors: %{},
       waiting: []
     }}
  end

  @impl true
  def handle_info(:round, state) do
    Process.send_after(self(), :round, state.interval)
    {:noreply, run_round(state)}
  end

  def handle_info({ref, {acked, error}}, state) when is_map_key(state.running, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(ref, acked, error, state)}
  end

  # The task died: what the peer holds is unknown, so everything is sent again.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.running, ref),
      do: {:noreply, finished(ref, %{}, :task_died, state)}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_cast({:peer_changed, peer_id}, state) do
    cond do
      peer_id in Map.values(state.running) ->
        {:noreply, %{state | again: MapSet.put(state.again, peer_id)}}

      peer = active_peer(peer_id) ->
        {:noreply, start(peer, state)}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(:sync, from, state) do
    state = run_round(state)
    {:noreply, answer_waiting(%{state | waiting: [from | state.waiting]})}
  end

  # ── rounds ────────────────────────────────────────────────────────────

  defp run_round(state) do
    case active_peers() do
      {:ok, peers} ->
        ids = Enum.map(peers, & &1.id)

        state = %{
          state
          | acked: Map.take(state.acked, ids),
            held: Map.take(state.held, ids),
            errors: Map.take(state.errors, ids)
        }

        Enum.reduce(peers, state, &start/2)

      :error ->
        state
    end
  end

  defp active_peers do
    {:ok, Peers.list_peers(status: "active")}
  rescue
    error ->
      Logger.warning("[federation] mention list round failed: #{Exception.message(error)}")
      :error
  end

  defp active_peer(peer_id) do
    case active_peers() do
      {:ok, peers} -> Enum.find(peers, &(&1.id == peer_id))
      :error -> nil
    end
  end

  defp start(%Peer{id: id} = peer, state) do
    if id in Map.values(state.running) or held?(state, id) do
      state
    else
      acked = Map.get(state.acked, id, %{})

      task =
        Task.Supervisor.async_nolink(Platform.TaskSupervisor, fn -> send_lists(peer, acked) end)

      %{state | running: Map.put(state.running, task.ref, id)}
    end
  end

  defp held?(%{held: held}, id) when is_map_key(held, id),
    do: System.monotonic_time(:millisecond) < Map.fetch!(held, id)

  defp held?(_state, _id), do: false

  defp finished(ref, acked, error, state) do
    {id, running} = Map.pop(state.running, ref)
    state = %{state | running: running, acked: Map.put(state.acked, id, acked)}
    state = state |> note_error(id, error) |> hold(id, error)

    state =
      if MapSet.member?(state.again, id) do
        state = %{state | again: MapSet.delete(state.again, id)}
        peer = active_peer(id)
        if peer, do: start(peer, state), else: state
      else
        state
      end

    answer_waiting(state)
  end

  defp hold(state, id, :unsupported_type) do
    until = System.monotonic_time(:millisecond) + state.unsupported_hold
    %{state | held: Map.put(state.held, id, until)}
  end

  defp hold(state, id, _error), do: %{state | held: Map.delete(state.held, id)}

  defp note_error(state, id, nil), do: %{state | errors: Map.delete(state.errors, id)}

  defp note_error(state, id, error) do
    if state.errors[id] != error do
      Logger.info("[federation] mention list not taken peer_id=#{id} reason=#{inspect(error)}")
    end

    %{state | errors: Map.put(state.errors, id, error)}
  end

  defp answer_waiting(%{running: running, waiting: [_ | _] = waiting} = state)
       when map_size(running) == 0 do
    Enum.each(waiting, &GenServer.reply(&1, :ok))
    %{state | waiting: []}
  end

  defp answer_waiting(state), do: state

  # ── one peer, in its own task ─────────────────────────────────────────

  # `{acknowledged, error}`: the digests the peer has now acknowledged, and the
  # last refusal, if any. A channel the peer does not know is skipped; any other
  # failure ends the round for this peer, so an unreachable one costs one wait.
  defp send_lists(peer, acked) do
    shares = SharedSpaces.list_active(peer.id)
    acked = Map.take(acked, Enum.map(shares, & &1.id))

    Enum.reduce_while(shares, {acked, nil}, fn shared, {acked, error} ->
      payload = MentionList.payload(shared)
      digest = :erlang.md5(:erlang.term_to_binary(payload, [:deterministic]))

      if acked[shared.id] == digest do
        {:cont, {acked, error}}
      else
        case deliver(peer, payload) do
          :ok -> {:cont, {Map.put(acked, shared.id, digest), error}}
          {:error, reason} -> {next(reason), {Map.delete(acked, shared.id), reason}}
        end
      end
    end)
  end

  defp next(:unknown_shared_space), do: :cont
  defp next(_reason), do: :halt

  defp deliver(peer, payload) do
    with {:ok, {raw, headers}} <- Envelope.build("space.mentionables", payload, peer, []),
         {:ok, _response} <- Client.send_envelope(peer, raw, headers) do
      :ok
    else
      {:error, {:http_status, 400, "unsupported_type"}} -> {:error, :unsupported_type}
      {:error, {:http_status, 404, "unknown_shared_space"}} -> {:error, :unknown_shared_space}
      {:error, reason} -> {:error, PeerConnection.error_class(reason)}
    end
  end
end
