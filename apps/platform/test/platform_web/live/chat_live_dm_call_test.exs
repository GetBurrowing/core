defmodule PlatformWeb.ChatLiveDmCallTest do
  @moduledoc """
  Task 01a2391c stage 2, the Done-when: pressing call in a DM pushes
  `join-meeting` with a non-nil `meeting_id` (the `dm_call` row, ADR 0067),
  which is what makes `meeting_client.js` hand the call to the native iOS
  call, and rings the other member through Ringing R1.

  The payload is asserted by key and by id; the LiveKit token in it is never
  printed. Transports go to a recorder, never to APNs.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.Space
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Ring
  alias Platform.Repo

  defmodule Recorder do
    @moduledoc false
    def install(pid), do: :persistent_term.put({__MODULE__, :owner}, pid)
    def uninstall, do: :persistent_term.erase({__MODULE__, :owner})

    def deliver_voip_to_user(user_id, payload), do: notify({:voip, user_id, payload})

    def fan_out_to_humans(participant_ids, payload, opts \\ []),
      do: notify({:notif, participant_ids, payload, opts})

    def fan_out_to_user(user_id, payload, _opts \\ []),
      do: notify({:notif_user, user_id, payload})

    defp notify(msg) do
      case :persistent_term.get({__MODULE__, :owner}, nil) do
        nil -> :ok
        owner -> send(owner, msg)
      end

      :ok
    end
  end

  setup do
    livekit = Application.get_env(:platform, :livekit, [])
    meetings_enabled = Application.get_env(:platform, :meetings_enabled)

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    Application.put_env(:platform, :meetings_enabled, true)
    Application.put_env(:platform, :notifications_module, Recorder)
    Application.put_env(:platform, :voip_push_module, Recorder)
    Recorder.install(self())

    on_exit(fn ->
      Application.put_env(:platform, :livekit, livekit)
      Application.put_env(:platform, :meetings_enabled, meetings_enabled)
      Application.delete_env(:platform, :notifications_module)
      Application.delete_env(:platform, :voip_push_module)
      Recorder.uninstall()
    end)

    :ok
  end

  defp user!(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "chat-dm-call-#{n}@example.com",
      name: name,
      oidc_sub: "oidc-chat-dm-call-#{n}"
    })
  end

  defp open_as(conn, user, space) do
    {:ok, view, _html} =
      conn
      |> init_test_session(current_user_id: user.id)
      |> live(~p"/chat/#{space.slug || space.id}")

    view
  end

  defp press_call(view), do: render_click(view, "meeting_join", %{})

  test "A calls B from the DM: native hand-off id, one dm_call row, B rung, nothing for A",
       %{conn: conn} do
    alice = user!("Alice Park")
    bob = user!("Bob Lee")
    {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)
    spaces_before = Repo.aggregate(Space, :count)
    meetings_before = Repo.aggregate(Meeting, :count)

    view = open_as(conn, alice, dm)
    press_call(view)

    assert_push_event(view, "join-meeting", payload)
    assert is_binary(payload.meeting_id)
    assert is_binary(payload.token)

    assert Repo.aggregate(Meeting, :count) == meetings_before + 1
    assert Repo.aggregate(Space, :count) == spaces_before

    assert [call] = Repo.all(from(m in Meeting, where: m.chat_space_id == ^dm.id))
    assert Map.get(call, :kind) == "dm_call"
    assert call.status == "live"

    assert payload.meeting_id == call.id

    assert [%Ring{user_id: bob_id, trigger: "meeting_started"}] =
             Repo.all(from(r in Ring, where: r.meeting_id == ^call.id))

    assert bob_id == bob.id

    assert Repo.aggregate(
             from(i in Invite, where: i.meeting_id == ^call.id and i.user_id == ^alice.id),
             :count
           ) == 0

    assert Repo.aggregate(from(r in Ring, where: r.user_id == ^alice.id), :count) == 0

    assert_received {:voip, ^bob_id, voip}
    assert voip["meeting_id"] == call.id
    refute_received {:voip, _, _}
  end

  test "a channel quick call keeps meeting_id nil and creates no meeting row", %{conn: conn} do
    alice = user!("Alice Park")
    n = System.unique_integer([:positive])

    {:ok, channel} =
      Chat.create_space(%{name: "DM Call Channel #{n}", slug: "dm-call-ch-#{n}", kind: "channel"})

    {:ok, _} =
      Chat.add_participant(channel.id, %{
        participant_type: "user",
        participant_id: alice.id,
        display_name: alice.name,
        joined_at: DateTime.utc_now()
      })

    meetings_before = Repo.aggregate(Meeting, :count)

    view = open_as(conn, alice, channel)
    press_call(view)

    assert_push_event(view, "join-meeting", payload)
    assert Map.has_key?(payload, :meeting_id)
    assert payload.meeting_id == nil
    assert Repo.aggregate(Meeting, :count) == meetings_before
    refute_received {:voip, _, _}
  end
end
