defmodule Platform.Meetings.DeviceTranscription do
  @moduledoc """
  On-device transcription intake (task 01a223a2 stage 3): a segment a
  participant's OWN browser transcribed from their OWN microphone, while
  the room's server transcription is not serving normally.

  It persists through the same `Meetings.ensure_transcript/1` +
  `Meetings.append_segment/2` path the transcriber's
  `POST /api/meetings/segments` uses, tagged `metadata.stt_source =
  "device"`, then tells `Platform.Meetings.ServiceState` so the room reads
  the device tier.

  Refusals, each a reason code:

    * `:not_in_meeting` - the socket has no joined call;
    * `:not_your_participant` - the client named a participant that is not
      the socket's own: a client can never post for anyone else, so the
      speaker is always derived from the socket's user;
    * `:server_transcription_normal` - the server is transcribing; device
      segments are refused once it is back;
    * `:rate_limited` - more than `max_per_window/0` segments in
      `window_ms/0` from one participant;
    * `:empty` / `:too_long` - no text, or over `max_chars/0`.

  Never logs the text or a name: ids and reason codes only.
  """

  require Logger

  alias Platform.Meetings
  alias Platform.Meetings.ServiceState

  @table :meeting_device_transcription_rate
  @max_chars 2_000
  @max_per_window 20
  @window_ms 10_000

  def max_chars, do: @max_chars

  def max_per_window,
    do: Application.get_env(:platform, :device_segment_max_per_window, @max_per_window)

  def window_ms, do: Application.get_env(:platform, :device_segment_window_ms, @window_ms)

  @doc """
  Accept one device segment for the caller described by `caller`
  (`%{user_id, space_id, room_name, participant_id, display_name}` from
  the LiveView socket) and the client's `params`.
  """
  @spec accept(map(), map()) :: {:ok, map()} | {:error, atom()}
  def accept(caller, params) when is_map(caller) and is_map(params) do
    with {:ok, caller} <- in_meeting(caller),
         :ok <- own_participant(caller, params),
         {:ok, text} <- text(params),
         %Meetings.Room{} = room <-
           Meetings.get_room_by_name(caller.room_name) || {:error, :not_in_meeting},
         :ok <- server_not_normal(room),
         :ok <- rate(caller.participant_id || caller.user_id),
         {:ok, transcript} <-
           Meetings.ensure_transcript(%{room_id: caller.room_name, space_id: caller.space_id}),
         segment = segment(caller, text, params),
         {:ok, _updated} <- Meetings.append_segment(transcript.id, segment) do
      _ = ServiceState.segment_source(room, "device")
      broadcast_line(room, segment)
      {:ok, %{transcript_id: transcript.id}}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, reason}

      other ->
        Logger.warning("[DeviceTranscription] refused: #{inspect(other, limit: 3)}")
        {:error, :not_accepted}
    end
  end

  def accept(_caller, _params), do: {:error, :not_in_meeting}

  @doc "The rate-limit table's name; `Platform.Meetings.ServiceState` owns it."
  def rate_table, do: @table

  @doc "Test seam: forget the rate-limit window."
  def reset_rate_limits do
    :ets.delete_all_objects(table())
    :ok
  end

  defp in_meeting(%{user_id: user_id, space_id: space_id, room_name: room_name} = caller)
       when is_binary(user_id) and is_binary(space_id) and is_binary(room_name),
       do: {:ok, Map.put_new(caller, :participant_id, nil)}

  defp in_meeting(_caller), do: {:error, :not_in_meeting}

  defp own_participant(caller, params) do
    case Map.get(params, "participant_id") do
      nil -> :ok
      id when id == caller.participant_id -> :ok
      _other -> {:error, :not_your_participant}
    end
  end

  defp text(params) do
    case params |> Map.get("text") |> to_text() do
      "" -> {:error, :empty}
      text when byte_size(text) > @max_chars -> {:error, :too_long}
      text -> {:ok, text}
    end
  end

  defp to_text(value) when is_binary(value), do: String.trim(value)
  defp to_text(_), do: ""

  defp server_not_normal(room) do
    if ServiceState.server_transcription_normal?(room.id),
      do: {:error, :server_transcription_normal},
      else: :ok
  end

  # A device line never travels through the media server, so no page's
  # transcript pane would see it: every call surface in the room (the
  # speaker's own included) gets it on the room's service topic and pushes
  # it to its pane (v3 stage 5, review F1a).
  defp broadcast_line(room, segment) do
    line = %{
      id: segment["id"],
      speaker: segment["speaker_name"] || "Unknown",
      identity: segment["participant_identity"],
      text: segment["text"],
      timestamp: System.system_time(:millisecond)
    }

    Phoenix.PubSub.broadcast(
      Platform.PubSub,
      Platform.Meetings.PubSub.service_topic(room.id),
      {:meeting_device_line, room.id, line}
    )
  end

  defp segment(caller, text, params) do
    %{
      "id" => "device-" <> Platform.Types.UUIDv7.generate(),
      "participant_identity" => "user:" <> caller.user_id,
      "speaker_name" => Map.get(caller, :display_name),
      "text" => text,
      "start_time" => ms(params["start_time"]),
      "end_time" => ms(params["end_time"]),
      "language" => if(is_binary(params["language"]), do: params["language"]),
      "final" => true,
      "metadata" => %{"stt_source" => "device"}
    }
  end

  defp ms(value) when is_integer(value) and value >= 0, do: value
  defp ms(value) when is_float(value) and value >= 0, do: trunc(value)
  defp ms(_), do: 0

  # A fixed window per participant (or per user when no chat participant).
  defp rate(key) do
    now = System.monotonic_time(:millisecond)
    window = window_ms()

    count =
      case :ets.lookup(table(), key) do
        [{^key, started, n}] when now - started < window ->
          :ets.insert(table(), {key, started, n + 1})
          n + 1

        _ ->
          :ets.insert(table(), {key, now, 1})
          1
      end

    if count > max_per_window(), do: {:error, :rate_limited}, else: :ok
  end

  # Owned by `Platform.Meetings.ServiceState` (created in its `init/1`).
  defp table, do: @table
end
