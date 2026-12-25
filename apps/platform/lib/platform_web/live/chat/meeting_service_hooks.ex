defmodule PlatformWeb.ChatLive.MeetingServiceHooks do
  @moduledoc """
  The meeting fallback notices on a joined call (task 01a223a2 stage 4), for
  both call surfaces `PlatformWeb.ChatLive.MeetingHooks` serves (the chat
  quick-meet and `/meetings`).

  On join the socket takes the room's narrow service topic
  (`Platform.Meetings.PubSub.service_topic/1`), never the room topic, so the
  chat surface receives no participant events it was not built for. It keeps:

    * `:meeting_service` - the room's `Platform.Meetings.ServiceState`;
    * `:meeting_service_notices` - the visible notices, most severe first (the
      strap shows the first, "+N more" the rest);
    * `:meeting_service_all` - every active notice (Meeting status);
    * `:meeting_service_dismissed` - keys this viewer dismissed;
    * `:meeting_service_recording?` - a recording is live in the room
      (`Meetings.live_recording_for_room/1`), re-read on enter, on every
      refresh and on `{:meeting_service_recording, room_id}` (v3 stage 3).
      The hooks own it on both call surfaces; the host's `:room_recording?`
      (the `/meetings` pill) is never read here;
    * `:meeting_status_open`.

  Pushes to the meeting client (`meeting_client.js`):

    * `meeting:transcription-device` `%{on: boolean}` - start or stop the
      on-device recognizer (`assets/js/lib/meeting_device_transcription.js`);
    * `meeting:transcript-gaps` `%{entries: [gap]}` - gap entries for the
      transcript pane, the room's existing ones on join and each new one;
    * `meeting:transcript-line` `%{id, speaker, identity, text, timestamp}` -
      an accepted device transcript line, to every page in the room;
    * `meeting:system-voice` `%{id, text}` - a text-backup reply to speak
      (`assets/js/lib/meeting_system_voice.js`).
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, detach_hook: 3, push_event: 3, connected?: 1]

  alias Platform.Meetings
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.Room
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.Transcript
  alias PlatformWeb.Components.Meetings.ServiceNotice
  alias PlatformWeb.CreditsOffer

  @doc "Defaults only (the guest surface renders the strap slot but never joins)."
  def assign_defaults(socket) do
    socket
    |> assign(:meeting_service, nil)
    |> assign(:meeting_service_room_id, nil)
    |> assign(:meeting_service_dismissed, MapSet.new())
    |> assign(:meeting_service_recording?, false)
    |> assign(:meeting_service_notices, [])
    |> assign(:meeting_service_all, [])
    |> assign(:meeting_status_open, false)
    |> assign(:meeting_device_transcribing, false)
    |> assign(:meeting_local_notices, [])
  end

  @doc """
  A notice for THIS viewer only (their own browser fell back while the room
  is fine), merged into the strap and Meeting status by severity.
  """
  def local_notice(socket, id) do
    notice = ServiceNotice.notice(id)
    local = Enum.uniq_by([notice | socket.assigns[:meeting_local_notices] || []], & &1.id)
    socket |> assign(:meeting_local_notices, local) |> refresh()
  end

  @doc "Defaults plus the event and info hooks. Idempotent."
  def attach(socket) do
    socket =
      if Map.has_key?(socket.assigns, :meeting_service_room_id),
        do: socket,
        else: assign_defaults(socket)

    socket
    # For the notice, and for the lines of the chat page. First: its hook has the new
    # value before the one here reads it.
    |> CreditsOffer.attach()
    |> detach_hook(:meeting_service_events, :handle_event)
    |> detach_hook(:meeting_service_info, :handle_info)
    |> attach_hook(:meeting_service_events, :handle_event, &handle_event/3)
    |> attach_hook(:meeting_service_info, :handle_info, &handle_info/2)
  end

  @doc "The viewer joined `room`: follow its service state and its gap entries."
  def enter(socket, %Room{id: room_id} = room) do
    previous = socket.assigns[:meeting_service_room_id]

    if connected?(socket) and previous != room_id do
      if is_binary(previous),
        do: Phoenix.PubSub.unsubscribe(Platform.PubSub, MeetingsPubSub.service_topic(previous))

      Phoenix.PubSub.subscribe(Platform.PubSub, MeetingsPubSub.service_topic(room_id))
    end

    state = safe(fn -> ServiceState.open(room) end)

    socket
    |> assign(:meeting_service_room_id, room_id)
    |> assign(:meeting_service_dismissed, MapSet.new())
    |> put_state(state)
    |> push_existing_gaps(room)
  end

  def enter(socket, _room), do: socket

  @doc "The viewer left the call."
  def leave(socket) do
    case socket.assigns[:meeting_service_room_id] do
      room_id when is_binary(room_id) ->
        Phoenix.PubSub.unsubscribe(Platform.PubSub, MeetingsPubSub.service_topic(room_id))

      _ ->
        :ok
    end

    socket =
      if socket.assigns[:meeting_device_transcribing],
        do: push_event(socket, "meeting:transcription-device", %{on: false}),
        else: socket

    assign_defaults(socket)
  end

  # ── Hooks ──────────────────────────────────────────────────────────────

  defp handle_info({:meeting_service_state, room_id, state}, socket) do
    if room_id == socket.assigns[:meeting_service_room_id],
      do: {:halt, put_state(socket, state)},
      else: {:halt, socket}
  end

  # An accepted device transcript line (v3 stage 5): every page's pane draws
  # it, the speaker's own included. Another room's line is ignored.
  defp handle_info({:meeting_device_line, room_id, line}, socket) do
    if room_id == socket.assigns[:meeting_service_room_id],
      do: {:halt, push_event(socket, "meeting:transcript-line", line)},
      else: {:halt, socket}
  end

  # A recording in this room started or stopped: re-read and redraw. Another
  # room's message is ignored.
  defp handle_info({:meeting_service_recording, room_id}, socket) do
    if room_id == socket.assigns[:meeting_service_room_id],
      do: {:halt, refresh(socket)},
      else: {:halt, socket}
  end

  defp handle_info({:meeting_transcript_gap, room_id, entry}, socket) do
    if room_id == socket.assigns[:meeting_service_room_id],
      do:
        {:halt,
         push_event(socket, "meeting:transcript-gaps", %{entries: [gap_for_client(entry)]})},
      else: {:halt, socket}
  end

  # Credits, a payment or an invoice changed (`PlatformWeb.CreditsOffer`): the notice may
  # have to offer credits, or not any more. `:cont`: the page may listen too.
  defp handle_info(:hosting_entitlement, socket) do
    if is_binary(socket.assigns[:meeting_service_room_id]),
      do: {:cont, refresh(socket)},
      else: {:cont, socket}
  end

  # A text-backup reply in the call's own chat space is spoken with the
  # system voice. `:cont`: the host LiveView still renders the message.
  defp handle_info(
         {:new_message, %{metadata: %{"meeting_fallback" => "text_backup"}} = msg},
         socket
       ) do
    socket =
      if socket.assigns[:in_meeting] and msg.space_id == socket.assigns[:call_space_id] and
           is_binary(msg.content),
         do: push_event(socket, "meeting:system-voice", %{id: msg.id, text: msg.content}),
         else: socket

    {:cont, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp handle_event("meeting_service_dismiss", %{"key" => key}, socket) when is_binary(key) do
    dismissed = MapSet.put(socket.assigns[:meeting_service_dismissed] || MapSet.new(), key)
    {:halt, socket |> assign(:meeting_service_dismissed, dismissed) |> refresh()}
  end

  defp handle_event("meeting_status_toggle", _params, socket) do
    {:halt,
     assign(socket, :meeting_status_open, not (socket.assigns[:meeting_status_open] || false))}
  end

  # Retry on a transcription-down notice: the viewer's device tries again.
  defp handle_event("meeting_service_action", %{"action" => "retry"} = params, socket) do
    socket =
      socket
      |> dismiss(params)
      |> push_event("meeting:transcription-device", %{on: true, retry: true})
      |> assign(:meeting_device_transcribing, true)

    {:halt, socket}
  end

  defp handle_event("meeting_service_action", params, socket),
    do: {:halt, dismiss(socket, params)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # ── State ──────────────────────────────────────────────────────────────

  defp put_state(socket, state) do
    socket
    |> assign(:meeting_service, state)
    |> refresh()
    |> sync_device(state)
  end

  defp refresh(socket) do
    socket = assign(socket, :meeting_service_recording?, recording?(socket))

    role = viewer_role(socket)

    room =
      ServiceNotice.notices(socket.assigns[:meeting_service],
        recording: socket.assigns[:meeting_service_recording?],
        role: role,
        offer_credits: role == :admin and socket.assigns[:offer_credits] == true
      )

    all =
      (room ++ (socket.assigns[:meeting_local_notices] || []))
      |> Enum.uniq_by(& &1.id)
      |> ServiceNotice.order()

    socket
    |> assign(:meeting_service_all, all)
    |> assign(
      :meeting_service_notices,
      ServiceNotice.visible(all, socket.assigns[:meeting_service_dismissed])
    )
  end

  @doc """
  Who is looking, for a refusal's wording (task 01a22918 stage 4): a
  root-org admin (`:root_admin?`, set by `PlatformWeb.LiveAuth`) sees the
  reason and its action, a signed-in member who to ask, anyone else (a
  guest) neither.
  """
  def viewer_role(socket) do
    cond do
      socket.assigns[:root_admin?] == true -> :admin
      socket.assigns[:current_user_record] || socket.assigns[:current_user] -> :member
      true -> :guest
    end
  end

  defp recording?(socket) do
    case socket.assigns[:meeting_service_room_id] do
      room_id when is_binary(room_id) ->
        safe(fn -> Meetings.live_recording_for_room(room_id) end) != nil

      _ ->
        false
    end
  end

  defp dismiss(socket, %{"key" => key}) when is_binary(key) do
    dismissed = MapSet.put(socket.assigns[:meeting_service_dismissed] || MapSet.new(), key)
    socket |> assign(:meeting_service_dismissed, dismissed) |> refresh()
  end

  defp dismiss(socket, _params), do: socket

  # The device recognizer runs while the room is on the device tier, and
  # while the server transcriber is gone (it is what takes over).
  defp sync_device(socket, state) do
    on = device_mode?(state)

    if on == (socket.assigns[:meeting_device_transcribing] || false) do
      socket
    else
      socket
      |> push_event("meeting:transcription-device", %{on: on})
      |> assign(:meeting_device_transcribing, on)
    end
  end

  @doc false
  def device_mode?(%{transcription: %{tier: :reduced, source: "device"}}), do: true
  def device_mode?(%{transcription: %{tier: :down, reason: :transcriber_absent}}), do: true
  def device_mode?(_), do: false

  defp push_existing_gaps(socket, %Room{livekit_room_name: name}) when is_binary(name) do
    entries =
      case safe(fn -> Meetings.get_transcript_for_room(name) end) do
        %{segments: segments} when is_list(segments) ->
          segments
          |> Enum.filter(&(Transcript.entry_kind(&1) == "gap"))
          |> Enum.map(&gap_for_client/1)

        _ ->
          []
      end

    if entries == [],
      do: socket,
      else: push_event(socket, "meeting:transcript-gaps", %{entries: entries})
  end

  defp push_existing_gaps(socket, _room), do: socket

  @doc "A gap entry as the transcript pane reads it (`kind` passed through)."
  def gap_for_client(entry) when is_map(entry) do
    %{
      kind: Transcript.entry_kind(entry),
      id: entry["id"],
      start_time: entry["start_time"],
      started_at: entry["started_at"],
      ended_at: entry["ended_at"],
      took_over: entry["took_over"],
      # The export's wording; the pane recomposes the times in local time.
      text: Platform.Meetings.TranscriptGap.marker_line(entry)
    }
  end

  defp safe(fun) do
    fun.()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
