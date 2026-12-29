defmodule PlatformWeb.LivekitWebhookCallStateTest do
  @moduledoc """
  Task 01a2bd9f, Moore's must (b): when the server closes someone's
  participant row (LiveKit `participant_left` or `room_finished`), their
  per-user call state (`Platform.Meetings.State`) goes with it, so no page
  keeps "In call" for a call that is over. Only while the state names that
  space and the person has no open participant row left there.
  `duplicate_identity` keeps it, and a late webhook for an old connection
  never takes the call the person is back in.

  `async: false`: the call state table is process-global.
  """
  use PlatformWeb.ConnCase, async: false

  alias Platform.Meetings
  alias Platform.Meetings.State

  @path "/api/webhooks/livekit"

  setup do
    {:ok, space} =
      Platform.Chat.create_space(%{
        name: "Call State Space",
        slug: "call-state-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    {:ok, room} = Meetings.ensure_room(space.id)
    # A real join activates the room; the open-row lookup reads the active room.
    {:ok, room} = Meetings.activate_room(room)
    n = System.unique_integer([:positive])

    {:ok, user} =
      %Platform.Accounts.User{}
      |> Platform.Accounts.User.changeset(%{
        name: "Ada Lovelace",
        email: "call-state-#{n}@example.com",
        oidc_sub: "call-state-#{n}"
      })
      |> Platform.Repo.insert()

    on_exit(fn -> State.broadcast_left(user.id) end)
    %{space: space, room: room, user: user}
  end

  defp in_room!(room, user, sid) do
    {:ok, _} =
      Meetings.upsert_live_participant(room, %{
        identity: "user:#{user.id}",
        name: user.name,
        sid: sid
      })

    :ok
  end

  defp state_for!(user, space_id),
    do: State.broadcast_joined(user.id, space_id, "Call", nil, nil, :chat_call)

  defp left(room, user, extra \\ %{}) do
    %{
      "event" => "participant_left",
      "room" => %{"name" => room.livekit_room_name},
      "participant" => Map.merge(%{"identity" => "user:#{user.id}", "name" => user.name}, extra)
    }
  end

  defp state_space(user) do
    case State.get_for_user(user.id) do
      %{space_id: id} -> id
      nil -> nil
    end
  end

  describe "participant_left" do
    test "clears the call state naming this space, with the left broadcast", ctx do
      in_room!(ctx.room, ctx.user, "PA_1")
      state_for!(ctx.user, ctx.space.id)
      State.subscribe(ctx.user.id)

      conn = post(ctx.conn, @path, left(ctx.room, ctx.user, %{"sid" => "PA_1"}))
      assert %{"status" => "ok"} = json_response(conn, 200)

      assert state_space(ctx.user) == nil
      user_id = ctx.user.id
      assert_received {:meeting_left, %{user_id: ^user_id}}
    end

    test "leaves a call state naming another space alone", ctx do
      {:ok, other} =
        Platform.Chat.create_space(%{
          name: "Other",
          slug: "call-state-other-#{System.unique_integer([:positive])}",
          kind: "channel"
        })

      in_room!(ctx.room, ctx.user, "PA_1")
      state_for!(ctx.user, other.id)

      post(ctx.conn, @path, left(ctx.room, ctx.user, %{"sid" => "PA_1"}))

      assert state_space(ctx.user) == other.id
    end

    test "duplicate_identity keeps the row and the call state", ctx do
      in_room!(ctx.room, ctx.user, "PA_1")
      state_for!(ctx.user, ctx.space.id)

      conn =
        post(
          ctx.conn,
          @path,
          left(ctx.room, ctx.user, %{"sid" => "PA_1", "disconnectReason" => "DUPLICATE_IDENTITY"})
        )

      assert %{"status" => "ignored"} = json_response(conn, 200)
      assert state_space(ctx.user) == ctx.space.id
      assert Meetings.active_participant_for_user_in_space(ctx.space.id, ctx.user.id)
    end

    test "reverse order: back in the call when the old connection's late leave arrives", ctx do
      # The old connection (PA_old) dropped; the person rejoined as PA_new
      # before LiveKit's webhook for PA_old was delivered.
      in_room!(ctx.room, ctx.user, "PA_old")
      in_room!(ctx.room, ctx.user, "PA_new")
      state_for!(ctx.user, ctx.space.id)

      post(ctx.conn, @path, left(ctx.room, ctx.user, %{"sid" => "PA_old"}))

      assert state_space(ctx.user) == ctx.space.id
      assert Meetings.active_participant_for_user_in_space(ctx.space.id, ctx.user.id)
    end
  end

  # Stage 3 (Moore's item 2): after a longer network loss the phone's
  # connection is reported gone, its row closes and its call state goes
  # (above). When it reconnects, participant_joined reopens the row, and
  # the call state must come back too, or the banner disappears while the
  # person is still talking.
  describe "participant_joined after the call state went" do
    defp joined(room, user, sid) do
      %{
        "event" => "participant_joined",
        "room" => %{"name" => room.livekit_room_name},
        "participant" => %{"identity" => "user:#{user.id}", "name" => user.name, "sid" => sid}
      }
    end

    # No join recorded a holder on these rows (`in_room!/3` is the webhook's
    # upsert alone), so the restore falls back to native. A recorded web
    # holder comes back web: `PlatformWeb.HeldCallHolderTest`.
    test "left, then joined with a new sid: the call state comes back, native with no holder",
         ctx do
      in_room!(ctx.room, ctx.user, "PA_1")
      state_for!(ctx.user, ctx.space.id)
      post(ctx.conn, @path, left(ctx.room, ctx.user, %{"sid" => "PA_1"}))
      assert state_space(ctx.user) == nil
      State.subscribe(ctx.user.id)

      conn = post(ctx.conn, @path, joined(ctx.room, ctx.user, "PA_2"))
      assert %{"status" => "ok"} = json_response(conn, 200)

      row = State.get_for_user(ctx.user.id)
      assert %{space_id: space_id, call_kind: :chat_call} = row
      assert space_id == ctx.space.id
      assert State.native_join?(row)
      user_id = ctx.user.id
      assert_received {:meeting_joined, %{user_id: ^user_id}}
    end

    test "a call state naming another space is never touched", ctx do
      {:ok, other} =
        Platform.Chat.create_space(%{
          name: "Other",
          slug: "call-state-other-#{System.unique_integer([:positive])}",
          kind: "channel"
        })

      state_for!(ctx.user, other.id)
      post(ctx.conn, @path, joined(ctx.room, ctx.user, "PA_2"))

      assert state_space(ctx.user) == other.id
      refute State.native_join?(State.get_for_user(ctx.user.id))
    end

    test "a call state already naming this space is left as it is (a web row stays web)", ctx do
      state_for!(ctx.user, ctx.space.id)
      post(ctx.conn, @path, joined(ctx.room, ctx.user, "PA_2"))

      assert state_space(ctx.user) == ctx.space.id
      refute State.native_join?(State.get_for_user(ctx.user.id))
    end

    test "in a meeting's space the call state names the meeting", ctx do
      n = System.unique_integer([:positive])

      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "Call State #{n}",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, meeting} =
        Meetings.create_meeting(%{project_id: project.id, name: "Standup #{n}", slug: "cs-#{n}"})

      {:ok, meeting} = Meetings.start_meeting(meeting)
      {:ok, room} = Meetings.ensure_room(meeting.chat_space_id)
      {:ok, room} = Meetings.activate_room(room)

      post(ctx.conn, @path, joined(room, ctx.user, "PA_9"))

      assert %{space_id: space_id, call_kind: :meeting, meeting_slug: slug} =
               State.get_for_user(ctx.user.id)

      assert space_id == meeting.chat_space_id
      assert slug == meeting.slug
    end
  end

  describe "room_finished" do
    test "clears the call state of everyone whose row it closes", ctx do
      in_room!(ctx.room, ctx.user, "PA_1")
      state_for!(ctx.user, ctx.space.id)

      post(ctx.conn, @path, %{
        "event" => "room_finished",
        "room" => %{"name" => ctx.room.livekit_room_name, "sid" => "RM_1"}
      })

      assert state_space(ctx.user) == nil
    end

    test "leaves a call state naming another space alone", ctx do
      {:ok, other} =
        Platform.Chat.create_space(%{
          name: "Other",
          slug: "call-state-other-#{System.unique_integer([:positive])}",
          kind: "channel"
        })

      in_room!(ctx.room, ctx.user, "PA_1")
      state_for!(ctx.user, other.id)

      post(ctx.conn, @path, %{
        "event" => "room_finished",
        "room" => %{"name" => ctx.room.livekit_room_name, "sid" => "RM_1"}
      })

      assert state_space(ctx.user) == other.id
    end
  end

  describe "release_call_state/2" do
    test "keeps the call state while the person still has an open row in the space", ctx do
      in_room!(ctx.room, ctx.user, "PA_1")
      state_for!(ctx.user, ctx.space.id)

      assert :ok = Meetings.release_call_state(ctx.space.id, ctx.user.id)
      assert state_space(ctx.user) == ctx.space.id
    end

    test "restore_call_state/2 writes nothing without an open row in the space", ctx do
      assert :ok = Meetings.restore_call_state(ctx.space.id, ctx.user.id)
      assert State.get_for_user(ctx.user.id) == nil

      in_room!(ctx.room, ctx.user, "PA_1")
      assert :ok = Meetings.restore_call_state(ctx.space.id, ctx.user.id)
      assert State.native_join?(State.get_for_user(ctx.user.id))
    end

    test "clears it once no open row is left there", ctx do
      state_for!(ctx.user, ctx.space.id)

      assert :ok = Meetings.release_call_state(ctx.space.id, ctx.user.id)
      assert state_space(ctx.user) == nil
    end
  end
end
