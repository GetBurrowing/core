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
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.Ring
  alias Platform.Meetings.Ringing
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

  # ── Stage 3: the caller's decline / missed toast ──────────────────────────

  defp dm_call!(space) do
    Repo.one!(from(m in Meeting, where: m.chat_space_id == ^space.id and m.kind == "dm_call"))
  end

  defp ring_for!(call, user) do
    Repo.one!(from(r in Ring, where: r.meeting_id == ^call.id and r.user_id == ^user.id))
  end

  defp group!(members) do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{slug: "dm-call-group-#{n}", kind: "group"})

    for member <- members do
      {:ok, _} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: member.id,
          display_name: member.name,
          joined_at: DateTime.utc_now()
        })
    end

    space
  end

  describe "the caller's toast (task 01a2391c stage 3)" do
    test "B declines: A's DM chat flashes `Bob Lee declined`", %{conn: conn} do
      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

      view = open_as(conn, alice, dm)
      press_call(view)
      refute render(view) =~ "Bob Lee declined"

      assert {:ok, _} = dm |> dm_call!() |> ring_for!(bob) |> Ringing.decline()

      assert render(view) =~ "Bob Lee declined"
    end

    test "B misses it: A's DM chat flashes `Bob Lee missed the call`", %{conn: conn} do
      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

      view = open_as(conn, alice, dm)
      press_call(view)

      assert {:ok, _} = dm |> dm_call!() |> ring_for!(bob) |> Ringing.missed()

      assert render(view) =~ "Bob Lee missed the call"
    end

    test "only the caller is told: a third member in the same call sees nothing",
         %{conn: conn} do
      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      carol = user!("Carol Diaz")
      group = group!([alice, bob, carol])

      alice_view = open_as(conn, alice, group)
      press_call(alice_view)

      # Carol answers on the web: the same call, so she holds its topic too.
      carol_view = open_as(build_conn(), carol, group)
      press_call(carol_view)
      assert [_one_call] = Repo.all(from(m in Meeting, where: m.chat_space_id == ^group.id))

      assert {:ok, _} = group |> dm_call!() |> ring_for!(bob) |> Ringing.decline()

      assert render(alice_view) =~ "Bob Lee declined"
      refute render(carol_view) =~ "Bob Lee declined"
    end

    test "after A leaves, a late decline toasts nothing", %{conn: conn} do
      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

      view = open_as(conn, alice, dm)
      press_call(view)
      ring = dm |> dm_call!() |> ring_for!(bob)
      render_click(view, "meeting_leave", %{})

      assert {:ok, _} = Ringing.decline(ring)
      refute render(view) =~ "Bob Lee declined"
    end

    test "an unrelated message on the DM call's topic does not crash the view",
         %{conn: conn} do
      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

      view = open_as(conn, alice, dm)
      press_call(view)
      call = dm_call!(dm)
      topic = MeetingsPubSub.meeting_topic(call.id)

      Phoenix.PubSub.broadcast(Platform.PubSub, topic, {:something_unheard_of, %{id: call.id}})
      Phoenix.PubSub.broadcast(Platform.PubSub, topic, {:ring_declined, %{meeting_id: call.id}})

      Phoenix.PubSub.broadcast(
        Platform.PubSub,
        topic,
        {:ring_declined,
         %{meeting_id: Ecto.UUID.generate(), user_id: bob.id, inviter_user_id: alice.id}}
      )

      html = render(view)
      assert Process.alive?(view.pid)
      refute html =~ "declined"
    end
  end
end
