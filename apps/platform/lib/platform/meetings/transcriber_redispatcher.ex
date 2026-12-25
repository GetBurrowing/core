defmodule Platform.Meetings.TranscriberRedispatcher do
  @moduledoc """
  Sends the meeting transcriber back into a still-live room after its job
  ended (task 01a2865d stage 2).

  Core dispatches the transcriber once, when the room is created (the
  CreateRoom `agents` list and the join token's `roomConfig`). A
  self-hosted LiveKit runs a room dispatch once: `JobRestartPolicy` is
  marked "cloud only" in LiveKit's protocol. The worker's own recovery
  (`redispatch.py`) runs only when the worker PROCESS starts. So a job that
  dies while its worker stays registered was never sent back, and the
  meeting went on with no transcript.

  This module is ONLY the retry loop. On `transcriber_left/1` for a live
  room with a human in it, it calls
  `Meetings.create_livekit_agent_dispatch/3` with the transcriber's agent
  name, backing off per `config :platform, :transcriber_redispatch_backoff_ms`
  (default `#{inspect([2_000, 5_000, 10_000, 20_000, 30_000])}`, then the
  last step forever). A 200 is not success: only the transcriber's own
  `participant_joined` (`transcriber_joined/1`) stops the loop, as do
  `room_closed/1`, the room going idle and the last human leaving. One loop
  per room.

  ## What it does not own

  Whether the transcriber is present is read from the room's existing
  participant roster (`Meetings.active_participants/1` +
  `Meetings.transcriber_participant?/1`, the rows the webhook writes), and
  the in-meeting notice stays with `Platform.Meetings.ServiceState`: this
  module never calls into that process, and only shares its plain
  `humans_present?/1` read so both decide "a human is here" the same way. The ETS table holds loop status only, for
  `status/0`.

  ## Duplicate dispatch

  Each `CreateDispatch` makes a NEW dispatch (LiveKit derives the dispatch
  id from the request id; it does not dedupe by agent name per room), so a
  second dispatch into a room that already has a transcriber starts a
  second job. The worker accepts every job as `transcriber:<room name>`, so
  the second job's join evicts the first with `DUPLICATE_IDENTITY`. That
  eviction's `participant_left` never reaches here:
  `Meetings.mark_live_participant_left/2` answers `{:error, :superseded}`
  for a `DUPLICATE_IDENTITY` reason or a stale sid, and the webhook only
  notes presence on `{:ok, _}`. As a second guard, every attempt first
  checks the roster and stops if a transcriber row is active, so a leave
  that does slip through while another transcriber is seated cannot
  dispatch. Together they break the eviction ping-pong after a worker
  restart, when the worker's `redispatch.py` and this loop can both
  dispatch into one room.

  Every client call is a cast, so a webhook never waits on LiveKit.
  """

  use GenServer

  require Logger

  alias Platform.BackgroundSweep
  alias Platform.Meetings
  alias Platform.Meetings.Room
  alias Platform.Meetings.ServiceState

  @table :meeting_transcriber_redispatch
  @default_backoff_ms [2_000, 5_000, 10_000, 20_000, 30_000]
  @live_statuses ["active", "recording"]

  @type status_row :: %{
          room_id: String.t(),
          waiting_since: DateTime.t(),
          attempts: non_neg_integer(),
          last_result: String.t() | nil
        }

  # ── Client API ────────────────────────────────────────────────────────

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The transcriber left `room`: start the loop if the room needs it."
  def transcriber_left(%Room{id: room_id}), do: cast({:left, room_id})

  @doc "The transcriber joined `room`: stop its loop."
  def transcriber_joined(%Room{id: room_id}), do: cast({:stop, room_id})

  @doc "LiveKit finished the room: stop its loop."
  def room_closed(room_id) when is_binary(room_id), do: cast({:stop, room_id})

  @doc "Every room currently waiting on a transcriber."
  @spec status() :: [status_row()]
  def status do
    @table |> :ets.tab2list() |> Enum.map(fn {_room_id, row} -> row end)
  rescue
    ArgumentError -> []
  end

  @doc "The backoff steps in milliseconds; the last one repeats."
  def backoff_ms do
    case Application.get_env(:platform, :transcriber_redispatch_backoff_ms) do
      [_ | _] = steps -> steps
      _ -> @default_backoff_ms
    end
  end

  defp cast(message) do
    GenServer.cast(__MODULE__, message)
  end

  # ── Server ────────────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    # room_id => the loop's ref; a tick carrying any other ref is stale.
    {:ok, %{}}
  end

  @impl GenServer
  def handle_cast({:left, room_id}, loops) do
    cond do
      Map.has_key?(loops, room_id) ->
        {:noreply, loops}

      needs_transcriber?(room_id) ->
        ref = make_ref()

        :ets.insert(
          @table,
          {room_id,
           %{room_id: room_id, waiting_since: DateTime.utc_now(), attempts: 0, last_result: nil}}
        )

        schedule(room_id, ref, 0)
        {:noreply, Map.put(loops, room_id, ref)}

      true ->
        {:noreply, loops}
    end
  rescue
    error ->
      Logger.warning("[TranscriberRedispatcher] start failed: #{Exception.message(error)}")
      {:noreply, loops}
  end

  def handle_cast({:stop, room_id}, loops), do: {:noreply, stop_loop(loops, room_id)}

  @impl GenServer
  def handle_info({:attempt, room_id, ref}, loops) do
    case Map.fetch(loops, room_id) do
      {:ok, ^ref} ->
        case BackgroundSweep.turn(__MODULE__, fn -> attempt(loops, room_id, ref) end) do
          {:ok, loops} ->
            {:noreply, loops}

          # The loop goes on: the room may still need its transcriber.
          :database_away ->
            schedule(room_id, ref, current_attempts(room_id))
            {:noreply, loops}
        end

      _ ->
        {:noreply, loops}
    end
  end

  def handle_info(_message, loops), do: {:noreply, loops}

  defp attempt(loops, room_id, ref) do
    case needs_transcriber_room(room_id) do
      %Room{} = room ->
        result =
          Meetings.create_livekit_agent_dispatch(
            room.livekit_room_name,
            Meetings.transcriber_agent_name()
          )

        [{^room_id, row}] = :ets.lookup(@table, room_id)
        attempts = row.attempts + 1

        :ets.insert(
          @table,
          {room_id, %{row | attempts: attempts, last_result: result_label(result)}}
        )

        if result != :ok do
          Logger.warning(
            "[TranscriberRedispatcher] dispatch failed room=#{room.livekit_room_name} " <>
              "attempt=#{attempts}: #{inspect(result, limit: 5)}"
          )
        end

        schedule(room_id, ref, attempts)
        loops

      nil ->
        stop_loop(loops, room_id)
    end
  rescue
    error ->
      BackgroundSweep.pass_on_away(error, __STACKTRACE__)
      Logger.warning("[TranscriberRedispatcher] attempt failed: #{Exception.message(error)}")
      schedule(room_id, ref, current_attempts(room_id))
      loops
  end

  defp stop_loop(loops, room_id) do
    :ets.delete(@table, room_id)
    Map.delete(loops, room_id)
  end

  defp schedule(room_id, ref, attempts) do
    steps = backoff_ms()
    delay = Enum.at(steps, attempts, List.last(steps))
    Process.send_after(self(), {:attempt, room_id, ref}, delay)
  end

  defp current_attempts(room_id) do
    case :ets.lookup(@table, room_id) do
      [{_, row}] -> row.attempts
      _ -> 0
    end
  end

  defp result_label(:ok), do: "dispatched"
  defp result_label({:error, :livekit_not_configured}), do: "not_configured"
  defp result_label(_error), do: "http_error"

  defp transcriber?(participant), do: Meetings.transcriber_participant?(participant)

  defp needs_transcriber?(room_id), do: not is_nil(needs_transcriber_room(room_id))

  # The room, re-read, when it is live, has a human in it and has no
  # transcriber seated; nil otherwise.
  defp needs_transcriber_room(room_id) do
    with %Room{status: status} = room when status in @live_statuses <- Meetings.get_room(room_id),
         true <- ServiceState.humans_present?(room),
         false <- room.id |> Meetings.active_participants() |> Enum.any?(&transcriber?/1) do
      room
    else
      _ -> nil
    end
  end
end
