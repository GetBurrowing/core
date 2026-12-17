defmodule PlatformWeb.ChatLive.MeetingHooksMicFailedTest do
  @moduledoc """
  A browser mic that cannot start (`meeting_mic_failed` from
  `meeting_client.js`) shows OFF everywhere the server draws it, with the
  reason; and a committed mic intent from an earlier call does not seed
  the next one.
  """

  use Platform.DataCase, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias PlatformWeb.ChatLive.MeetingHooks
  alias PlatformWeb.Components.Meetings.CallShell

  @in_use "Another app may be using your microphone, so others can't hear you."

  defp user!(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      name: name,
      email: "mic-failed-#{n}@example.com",
      oidc_sub: "mic-failed-sub-#{n}"
    })
  end

  defp lifecycle_socket(assigns) do
    socket = %Phoenix.LiveView.Socket{assigns: Map.put(assigns, :__changed__, %{})}
    %{socket | private: Map.put(socket.private, :lifecycle, %Phoenix.LiveView.Lifecycle{})}
  end

  defp in_call_socket(user) do
    lifecycle_socket(%{
      user_id: user.id,
      mic_enabled: true,
      camera_enabled: false,
      native_call: nil,
      media_error: nil
    })
  end

  defp joined!(user) do
    space_id = Ecto.UUID.generate()
    MeetingState.broadcast_joined(user.id, space_id, "Call", nil, nil)
    on_exit(fn -> MeetingState.broadcast_left(user.id) end)
    space_id
  end

  test "meeting_mic_failed turns the mic button off and shows the error" do
    user = user!("Ada")
    joined!(user)

    socket = MeetingHooks.apply_mic_failed(in_call_socket(user), %{"name" => "NotReadableError"})

    assert socket.assigns.mic_enabled == false
    assert socket.assigns.media_error == @in_use

    # Each name gets its own line; an unknown one gets the generic line,
    # never the browser's message.
    for {name, line} <- [
          {"NotAllowedError",
           "Microphone access is off for this site, so others can't hear you."},
          {"NotFoundError", "No microphone found, so others can't hear you."},
          {"SomethingElse", "Your microphone didn't start, so others can't hear you."}
        ] do
      other = MeetingHooks.apply_mic_failed(in_call_socket(user), %{"name" => name})
      assert other.assigns.mic_enabled == false
      assert other.assigns.media_error == line
    end

    # The browser bar renders the line (it used to be native-only) with the
    # mic button showing off.
    html =
      render_component(&CallShell.call_controls/1,
        mic_event: "zzz_fake_mic",
        camera_event: "zzz_fake_camera",
        share_event: "zzz_fake_share",
        leave_event: "zzz_fake_leave",
        mic_on: socket.assigns.mic_enabled,
        media_error: socket.assigns.media_error
      )

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(~s([data-role="call-control-media-error"]))
           |> Enum.count() == 1

    assert html =~ "so others can&#39;t hear you."
    assert html =~ "hero-microphone-slash"

    # The next browser toggle clears the line.
    assert MeetingHooks.toggle_mic(socket).assigns.media_error == nil
  end

  test "meeting_mic_failed shows the mic off in the roster and the meeting presence" do
    user = user!("Ada")
    joined!(user)
    MeetingState.subscribe(user.id)
    user_id = user.id

    socket = MeetingHooks.apply_mic_failed(in_call_socket(user), %{"name" => "NotReadableError"})

    # The presence broadcast the mini bar and every other surface of this
    # user reduce, and the committed intent a remount seeds from.
    assert_receive {:meeting_media_state, %{user_id: ^user_id, mic_enabled: false}}, 500
    assert MeetingState.media_intent(user.id) == %{mic_enabled: false, camera_enabled: false}

    # The viewer's own roster row: folded from `:mic_enabled`.
    identity = "user:#{user.id}"

    assert MapSet.member?(
             PlatformWeb.MeetingLive.roster_off_set(
               MapSet.new(),
               identity,
               socket.assigns.mic_enabled
             ),
             identity
           )
  end

  test "an intent row older than the live call does not seed mute" do
    alice = user!("Alice")
    bob = user!("Bob")
    {:ok, space} = Chat.find_or_create_dm(alice.id, "user", bob.id)

    MeetingState.broadcast_joined(alice.id, space.id, space.name, space.slug, nil)
    on_exit(fn -> MeetingState.broadcast_left(alice.id) end)
    MeetingState.broadcast_media_state(alice.id, %{mic_enabled: false, camera_enabled: true})

    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    call =
      Repo.insert!(
        Ecto.Changeset.change(%Meeting{}, %{
          kind: "dm_call",
          chat_space_id: space.id,
          slug: id,
          name: "Call",
          livekit_room_name: "meeting-#{id}",
          started_by_user_id: alice.id,
          status: "live",
          started_at: DateTime.add(now, -60, :second)
        })
      )

    # Control: the call was already live when the mute was committed.
    seeded = MeetingHooks.attach(lifecycle_socket(%{user_id: alice.id}), [])
    assert seeded.assigns.mic_enabled == false

    # The old call ended without a leave; a NEW call is live now.
    Repo.update!(Ecto.Changeset.change(call, started_at: DateTime.add(now, 60, :second)))

    fresh = MeetingHooks.attach(lifecycle_socket(%{user_id: alice.id}), [])
    assert fresh.assigns.mic_enabled == true
    assert fresh.assigns.camera_enabled == true
  end
end
