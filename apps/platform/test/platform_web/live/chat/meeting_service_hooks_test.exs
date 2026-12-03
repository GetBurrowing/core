defmodule PlatformWeb.ChatLive.MeetingServiceHooksTest do
  @moduledoc """
  The call surfaces' fallback-notice plumbing (task 01a223a2 stage 4): the
  device recognizer starts and stops on the room's tier, the pane feed
  passes `kind`, dismissing hides only for this viewer, a text-backup reply
  in the call's space is spoken and one elsewhere is not.
  """
  use Platform.DataCase, async: false

  alias Phoenix.LiveView.Socket
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.TranscriptGap
  alias PlatformWeb.ChatLive.MeetingServiceHooks

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})
    saved = Application.fetch_env(:platform, :meetings_rendered)

    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "on",
      stt_primary: "local"
    })

    Platform.Meetings.Readiness.Cache.clear()
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "SH #{n}", slug: "sh-#{n}", kind: "channel"})
    {:ok, room} = Meetings.ensure_room(space.id)

    on_exit(fn ->
      ServiceState.reset(room.id)
      Platform.Meetings.Readiness.Cache.clear()

      case saved do
        {:ok, v} -> Application.put_env(:platform, :meetings_rendered, v)
        :error -> Application.delete_env(:platform, :meetings_rendered)
      end
    end)

    %{room: room, space: space}
  end

  defp socket(assigns \\ %{}) do
    %Socket{assigns: Map.merge(%{__changed__: %{}, flash: %{}}, assigns)}
    |> MeetingServiceHooks.assign_defaults()
  end

  defp pushes(socket), do: get_in(socket.private, [:live_temp, :push_events]) || []

  test "device_mode?: the device tier, and the transcriber gone, run the recognizer" do
    assert MeetingServiceHooks.device_mode?(%{transcription: %{tier: :reduced, source: "device"}})

    assert MeetingServiceHooks.device_mode?(%{
             transcription: %{tier: :down, reason: :transcriber_absent}
           })

    refute MeetingServiceHooks.device_mode?(%{
             transcription: %{tier: :down, reason: :device_transcription_unavailable}
           })

    refute MeetingServiceHooks.device_mode?(%{
             transcription: %{tier: :switched, source: "backup"}
           })
  end

  test "entering a normal room shows no transcription notice and starts no recognizer",
       %{room: room} do
    s = MeetingServiceHooks.enter(socket(), room)
    assert s.assigns.meeting_service.transcription.tier == :normal
    refute Enum.any?(s.assigns.meeting_service_notices, &(&1.area == :transcription))
    refute Enum.any?(pushes(s), &match?(["meeting:transcription-device", _], &1))
  end

  test "entering a room on the device tier starts the recognizer and shows the local notice",
       %{room: room} do
    :ok = ServiceState.segment_source(room, "device")
    s = MeetingServiceHooks.enter(socket(), room)
    assert ["meeting:transcription-device", %{on: true}] in pushes(s)

    assert [%{scope: :local}] =
             Enum.filter(s.assigns.meeting_service_notices, &(&1.id == :transcription_device))

    # The device took over with no gap; the marker reaches the pane with its kind.
    assert [["meeting:transcript-gaps", %{entries: [entry]}]] =
             Enum.filter(pushes(s), &match?(["meeting:transcript-gaps", _], &1))

    assert entry.kind == "gap"
    assert entry.took_over == "device"
    assert entry.text =~ "a backup took over · nothing was missed"

    s = MeetingServiceHooks.leave(s)
    assert ["meeting:transcription-device", %{on: false}] in pushes(s)
    assert s.assigns.meeting_service == nil
  end

  test "a server-normal room where ONE viewer's browser fell back: only that viewer sees it",
       %{room: room} do
    viewer = MeetingServiceHooks.enter(socket(), room)
    other = MeetingServiceHooks.enter(socket(), room)
    viewer = MeetingServiceHooks.local_notice(viewer, :assistant_cant_speak)

    assert Enum.any?(viewer.assigns.meeting_service_notices, &(&1.id == :assistant_cant_speak))
    refute Enum.any?(other.assigns.meeting_service_notices, &(&1.id == :assistant_cant_speak))
    # The room itself is untouched.
    assert ServiceState.get(room.id).spoken_replies.tier == :normal
  end

  # The install's normal setup (task 01a23a63): the recognizer runs, and no
  # one is told about it. The device line is for a fall (the test above).
  test "a no-server-STT room: every participant's recognizer runs, with no device line",
       %{room: room} do
    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "device",
      reduced_reason: "local_speech_tier_too_small",
      stt_primary: "none"
    })

    Platform.Meetings.Readiness.Cache.clear()
    a = MeetingServiceHooks.enter(socket(), room)
    b = MeetingServiceHooks.enter(socket(), room)

    for s <- [a, b] do
      refute Enum.any?(s.assigns.meeting_service_all, &(&1.id == :transcription_device))
      assert ["meeting:transcription-device", %{on: true}] in pushes(s)
    end
  end

  test "gap_for_client passes kind through and never a text key from the entry" do
    entry =
      TranscriptGap.build(%{
        started_at: ~U[2026-11-28 19:42:00Z],
        ended_at: ~U[2026-11-28 19:43:00Z],
        took_over: :backup,
        start_time: 0
      })

    client = MeetingServiceHooks.gap_for_client(entry)
    assert client.kind == "gap"
    assert client.text == "not transcribed 19:42–19:43 · a backup took over"
  end
end
