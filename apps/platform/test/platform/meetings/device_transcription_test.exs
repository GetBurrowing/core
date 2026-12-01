defmodule Platform.Meetings.DeviceTranscriptionTest do
  @moduledoc """
  On-device transcription intake, the body of `MeetingHooks`'
  `"meeting_device_segment"` event (task 01a223a2 stage 3): the speaker is
  always the socket's own user, a segment is refused while the server is
  transcribing normally, and the per-participant rate limit holds.
  """

  use Platform.DataCase, async: false

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.DeviceTranscription
  alias Platform.Meetings.Readiness
  alias Platform.Meetings.ServiceState
  alias Platform.Repo

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    saved =
      Map.new(
        [:meetings_rendered, :device_segment_max_per_window],
        &{&1, Application.fetch_env(:platform, &1)}
      )

    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "on",
      stt_primary: "local"
    })

    Readiness.Cache.clear()
    DeviceTranscription.reset_rate_limits()

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "dev-#{n}@example.com",
        name: "Dev #{n}",
        oidc_sub: "oidc-dev-#{n}"
      })

    {:ok, space} = Chat.create_space(%{name: "Dev #{n}", slug: "dev-#{n}", kind: "channel"})
    {:ok, room} = Meetings.ensure_room(space.id)
    ServiceState.open(room)

    caller = %{
      user_id: user.id,
      space_id: space.id,
      room_name: room.livekit_room_name,
      participant_id: Ecto.UUID.generate(),
      display_name: user.name
    }

    on_exit(fn ->
      ServiceState.reset(room.id)
      DeviceTranscription.reset_rate_limits()
      Readiness.Cache.clear()

      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    %{caller: caller, room: room, user: user}
  end

  defp device_mode!(room), do: ServiceState.segment_source(room, "device")

  test "refused while the server transcribes normally", %{caller: caller} do
    assert {:error, :server_transcription_normal} =
             DeviceTranscription.accept(caller, %{"text" => "hello there"})
  end

  test "accepted on the device tier, as the socket's own user, tagged device",
       %{caller: caller, room: room, user: user} do
    device_mode!(room)

    assert {:ok, %{transcript_id: id}} =
             DeviceTranscription.accept(caller, %{
               "text" => "  we ship on Tuesday  ",
               # A client cannot choose the speaker: these are ignored.
               "participant_identity" => "user:someone-else",
               "speaker_name" => "Someone Else"
             })

    segment =
      Repo.get!(Meetings.Transcript, id).segments
      |> Enum.find(&(&1["text"] == "we ship on Tuesday"))

    assert segment["participant_identity"] == "user:" <> user.id
    assert segment["speaker_name"] == user.name
    assert segment["metadata"] == %{"stt_source" => "device"}
  end

  test "another participant's id is refused", %{caller: caller, room: room} do
    device_mode!(room)

    assert {:error, :not_your_participant} =
             DeviceTranscription.accept(caller, %{
               "text" => "hello",
               "participant_id" => Ecto.UUID.generate()
             })

    assert {:ok, _} =
             DeviceTranscription.accept(caller, %{
               "text" => "hello",
               "participant_id" => caller.participant_id
             })
  end

  test "the per-participant rate limit holds", %{caller: caller, room: room} do
    Application.put_env(:platform, :device_segment_max_per_window, 3)
    device_mode!(room)

    results = for i <- 1..5, do: DeviceTranscription.accept(caller, %{"text" => "line #{i}"})
    assert Enum.count(results, &match?({:ok, _}, &1)) == 3
    assert Enum.count(results, &(&1 == {:error, :rate_limited})) == 2
  end

  test "no call, empty and overlong text are refused", %{caller: caller, room: room} do
    device_mode!(room)
    assert {:error, :not_in_meeting} = DeviceTranscription.accept(%{}, %{"text" => "x"})
    assert {:error, :empty} = DeviceTranscription.accept(caller, %{"text" => "   "})

    assert {:error, :too_long} =
             DeviceTranscription.accept(caller, %{
               "text" => String.duplicate("a", DeviceTranscription.max_chars() + 1)
             })
  end

  test "once the server is back, device segments are refused again", %{caller: caller, room: room} do
    device_mode!(room)
    assert {:ok, _} = DeviceTranscription.accept(caller, %{"text" => "first"})
    :ok = ServiceState.segment_source(room, "primary")

    assert {:error, :server_transcription_normal} =
             DeviceTranscription.accept(caller, %{"text" => "second"})
  end
end
