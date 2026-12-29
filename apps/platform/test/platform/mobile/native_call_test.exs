defmodule Platform.Mobile.NativeCallTest do
  @moduledoc """
  Task 01a10db7 stage 1: the native app's meeting join and leave.

  `NativeCall` owns only the meeting lifecycle around the join; the join
  itself is `Meetings.join_for_user/3`, shared with the web. The live
  `meeting_participants` assertion below is the native half of the shared-path
  pin: deleting the live-participant upsert from `join_for_user/3` must turn
  this file AND `meeting_hooks_test.exs` red.
  """
  use Platform.DataCase, async: false

  import Ecto.Query
  import Platform.ExternalUserFixtures, only: [create_user!: 0, plain_member!: 2]

  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Participant
  alias Platform.Meetings.Room
  alias Platform.Mobile.NativeCall
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tenancy

  defmodule Recorder do
    @moduledoc false
    def deliver_voip_to_user(_user_id, _payload), do: :ok
    def fan_out_to_humans(_ids, _payload, _opts \\ []), do: :ok
    def fan_out_to_user(_user_id, _payload, _opts \\ []), do: :ok
  end

  setup do
    original = Application.get_env(:platform, :livekit, [])

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    on_exit(fn -> Application.put_env(:platform, :livekit, original) end)

    org = Tenancy.get_org_by_slug!("globex")
    user = create_user!()
    plain_member!(user, org)

    %{org: org, user: user, meeting: meeting!(org)}
  end

  defp meeting!(org) do
    n = System.unique_integer([:positive])
    {:ok, project} = Tasks.create_project(%{name: "Native Call #{n}", org_id: org.id})

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Native Call Meeting #{n}",
        slug: "native-call-#{n}"
      })

    meeting
  end

  defp live_rows(space_id) do
    Repo.all(
      from(p in Participant,
        join: r in Room,
        on: r.id == p.room_id,
        where: r.space_id == ^space_id
      )
    )
  end

  describe "join/2" do
    test "starts a scheduled meeting, stamps started_by, and returns token and room", ctx do
      assert ctx.meeting.status == "scheduled"

      assert {:ok, result} = NativeCall.join(ctx.user, ctx.meeting.id)

      assert is_binary(result.token)
      assert result.url == "wss://livekit.test"
      assert result.room_name == Meetings.room_name_for_space(ctx.meeting.chat_space_id)
      assert result.identity == "user:#{ctx.user.id}"
      assert result.meeting.id == ctx.meeting.id
      assert result.meeting.space_id == ctx.meeting.chat_space_id
      assert result.meeting.status == "live"
      assert %DateTime{} = result.meeting.started_at

      stored = Repo.get!(Meeting, ctx.meeting.id)
      assert stored.status == "live"
      assert stored.started_by_user_id == ctx.user.id
    end

    test "writes the joiner's live meeting_participants row (shared join path)", ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.meeting.id)

      assert [%Participant{user_id: user_id, left_at: nil}] =
               live_rows(ctx.meeting.chat_space_id)

      assert user_id == ctx.user.id

      assert [%{display_name: _}] =
               Meetings.active_participants_for_space(ctx.meeting.chat_space_id)
    end

    test "joining a live meeting keeps the original starter", ctx do
      starter = create_user!()
      plain_member!(starter, ctx.org)
      {:ok, _} = NativeCall.join(starter, ctx.meeting.id)

      assert {:ok, %{meeting: %{status: "live"}}} = NativeCall.join(ctx.user, ctx.meeting.id)
      assert Repo.get!(Meeting, ctx.meeting.id).started_by_user_id == starter.id
    end

    test "an ended meeting is refused and nothing is written", ctx do
      {:ok, live} = Meetings.start_meeting(ctx.meeting)
      {:ok, _ended} = live |> Meeting.status_changeset("ended") |> Repo.update()

      assert {:error, :meeting_over} = NativeCall.join(ctx.user, ctx.meeting.id)
      assert live_rows(ctx.meeting.chat_space_id) == []
    end

    test "a cancelled meeting is refused", ctx do
      {:ok, _} = ctx.meeting |> Meeting.status_changeset("cancelled") |> Repo.update()
      assert {:error, :meeting_over} = NativeCall.join(ctx.user, ctx.meeting.id)
    end

    test "another org's meeting, an unknown id and a malformed id are all :not_found", ctx do
      other = meeting!(Tenancy.get_org_by_slug!("initech"))

      assert {:error, :not_found} = NativeCall.join(ctx.user, other.id)
      assert {:error, :not_found} = NativeCall.join(ctx.user, Ecto.UUID.generate())
      assert {:error, :not_found} = NativeCall.join(ctx.user, "not-a-uuid")

      assert Repo.get!(Meeting, other.id).status == "scheduled"
      assert live_rows(other.chat_space_id) == []
    end
  end

  # Task 01a27cea stage 1: the app's in-call page button reads `kind` and
  # `chat_path` off the join response. A DM call has no /meetings page, so
  # the app opens its chat instead.
  describe "join/2 names the call's kind and its chat path" do
    setup ctx do
      meetings_enabled = Application.get_env(:platform, :meetings_enabled)
      Application.put_env(:platform, :meetings_enabled, true)
      Application.put_env(:platform, :notifications_module, Recorder)
      Application.put_env(:platform, :voip_push_module, Recorder)

      on_exit(fn ->
        Application.put_env(:platform, :meetings_enabled, meetings_enabled)
        Application.delete_env(:platform, :notifications_module)
        Application.delete_env(:platform, :voip_push_module)
      end)

      callee = create_user!()
      plain_member!(callee, ctx.org)
      {:ok, dm} = Chat.find_or_create_dm(ctx.user.id, "user", callee.id)
      assert {:ok, _} = Meetings.join_for_user(dm.id, ctx.user.id, ctx.user.name)

      assert [call] =
               Repo.all(
                 from(m in Meeting, where: m.chat_space_id == ^dm.id and m.kind == "dm_call")
               )

      %{callee: callee, dm: Chat.get_space(dm.id), call: call}
    end

    test "a DM call: kind dm_call and the DM chat's path, for the callee and the caller",
         ctx do
      expected = "/chat/" <> Chat.space_path_segment(ctx.dm)

      for joiner <- [ctx.callee, ctx.user] do
        assert {:ok, %{meeting: meeting}} = NativeCall.join(joiner, ctx.call.id)
        assert meeting.id == ctx.call.id
        assert meeting.kind == "dm_call"
        assert meeting.chat_path == expected
        assert meeting.space_id == ctx.dm.id
      end
    end

    # Task 01a2bd9f (Moore's round 2, survivor #4): the phone's join records
    # itself as the holder on the participant row, which is what answers
    # who holds the call after a server restart wipes the call state. Both
    # DM-call branches: a join that was rung and one that was not.
    test "a DM call joined natively, not rung (the caller): the participant row's holder is native",
         ctx do
      refute Platform.Meetings.Ringing.rung?(ctx.call.id, ctx.user.id)
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)

      assert [%Participant{metadata: %{"holder" => "native"}}] =
               Enum.filter(
                 live_rows(ctx.dm.id),
                 &(&1.user_id == ctx.user.id and is_nil(&1.left_at))
               )

      Platform.Meetings.State.broadcast_left(ctx.user.id)
      assert Meetings.call_holder(ctx.dm.id, ctx.user.id) == :native
    end

    test "a DM call answered natively after a ring: the participant row's holder is native",
         ctx do
      ring!(ctx.call, ctx.callee, ctx.user)
      assert Platform.Meetings.Ringing.rung?(ctx.call.id, ctx.callee.id)
      assert {:ok, _} = NativeCall.join(ctx.callee, ctx.call.id)

      assert [%Participant{metadata: %{"holder" => "native"}}] =
               Enum.filter(live_rows(ctx.dm.id), &(&1.user_id == ctx.callee.id))
    end

    test "a project meeting: kind meeting, its slug unchanged, and its space's chat path",
         ctx do
      assert {:ok, %{meeting: meeting}} = NativeCall.join(ctx.user, ctx.meeting.id)

      assert meeting.kind == "meeting"
      assert meeting.slug == ctx.meeting.slug

      assert meeting.chat_path ==
               "/chat/" <> Chat.space_path_segment(Chat.get_space(ctx.meeting.chat_space_id))
    end
  end

  describe "leave/2" do
    test "stamps the user's live participant row left", ctx do
      {:ok, _} = NativeCall.join(ctx.user, ctx.meeting.id)

      assert :ok = NativeCall.leave(ctx.user, ctx.meeting.id)

      assert [%Participant{left_at: %DateTime{}}] = live_rows(ctx.meeting.chat_space_id)
      assert Meetings.active_participants_for_space(ctx.meeting.chat_space_id) == []
    end

    test "another org's meeting is :not_found", ctx do
      other = meeting!(Tenancy.get_org_by_slug!("initech"))
      assert {:error, :not_found} = NativeCall.leave(ctx.user, other.id)
    end
  end

  # One call at a time (task 01a2ba9f stage 4 review): the native join goes
  # through the web join's guard, `Meetings.call_elsewhere/2`.
  describe "join/2 while in a call in another space" do
    setup ctx do
      _ = start_supervised(Platform.Meetings.State)
      held = meeting!(ctx.org)

      # The call the person is in: a live participant row plus the state
      # entry the web join writes (`MeetingState.broadcast_joined/6`).
      {:ok, _} = NativeCall.join(ctx.user, held.id)

      Platform.Meetings.State.broadcast_joined(
        ctx.user.id,
        held.chat_space_id,
        "Design sync",
        nil,
        held.slug,
        :meeting
      )

      on_exit(fn -> Platform.Meetings.State.broadcast_left(ctx.user.id) end)
      %{held: held}
    end

    test "is refused before anything is started or written", ctx do
      assert {:error, :in_another_call} = NativeCall.join(ctx.user, ctx.meeting.id)

      assert Repo.get!(Meeting, ctx.meeting.id).status == "scheduled"
      assert live_rows(ctx.meeting.chat_space_id) == []
      assert [%Participant{left_at: nil}] = live_rows(ctx.held.chat_space_id)
    end

    test "the held call's own meeting still rejoins", ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.held.id)
    end

    test "joins once the held call is left", ctx do
      :ok = NativeCall.leave(ctx.user, ctx.held.id)
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.meeting.id)
      assert [%Participant{left_at: nil}] = live_rows(ctx.meeting.chat_space_id)
    end
  end

  # Task 01a2bd9f stage 1: the native join writes the per-user call state
  # the web join writes, so a page reopened in the app (after a server
  # restart dropped nothing but that row's cache, or a fresh load) can see
  # the call. The row is marked native: the web auto-restore must never use
  # it to pull the call onto another device (Moore's must 1).
  describe "the call state row" do
    setup ctx do
      _ = start_supervised(Platform.Meetings.State)
      on_exit(fn -> Platform.Meetings.State.broadcast_left(ctx.user.id) end)
      :ok
    end

    test "join writes a native-marked row for the meeting's space", ctx do
      assert Platform.Meetings.State.get_for_user(ctx.user.id) == nil
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.meeting.id)

      row = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert row.space_id == ctx.meeting.chat_space_id
      assert row.meeting_slug == ctx.meeting.slug
      assert row.call_kind == :meeting
      assert Platform.Meetings.State.native_join?(row)
    end

    test "a web join's row is not native", ctx do
      Platform.Meetings.State.broadcast_joined(
        ctx.user.id,
        ctx.meeting.chat_space_id,
        "Web",
        nil,
        ctx.meeting.slug,
        :meeting
      )

      refute Platform.Meetings.State.native_join?(
               Platform.Meetings.State.get_for_user(ctx.user.id)
             )
    end

    test "a duplicate_identity leave keeps the row: the person is still in the call",
         ctx do
      {:ok, _} = NativeCall.join(ctx.user, ctx.meeting.id)
      Platform.Meetings.State.subscribe(ctx.user.id)

      assert :ok =
               NativeCall.leave(ctx.user, ctx.meeting.id, disconnect_reason: "duplicate_identity")

      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == ctx.meeting.chat_space_id
      refute_received {:meeting_left, _}
    end

    test "any other leave clears the row through broadcast_left, so other tabs follow",
         ctx do
      {:ok, _} = NativeCall.join(ctx.user, ctx.meeting.id)
      Platform.Meetings.State.subscribe(ctx.user.id)

      assert :ok = NativeCall.leave(ctx.user, ctx.meeting.id)

      assert Platform.Meetings.State.get_for_user(ctx.user.id) == nil
      user_id = ctx.user.id
      assert_received {:meeting_left, %{user_id: ^user_id}}
    end

    test "leaving a meeting leaves another space's row alone", ctx do
      other = meeting!(ctx.org)

      Platform.Meetings.State.broadcast_joined(
        ctx.user.id,
        other.chat_space_id,
        "Elsewhere",
        nil,
        other.slug,
        :meeting
      )

      assert :ok = NativeCall.leave(ctx.user, ctx.meeting.id)
      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == other.chat_space_id
    end
  end

  # Task 01a2ba9f, Moore's Switch finding. An answered ring MOVES the person
  # over from a call held in another space; every other native join while a
  # call is held is still refused. Call 1 is the call the person holds: a
  # project meeting joined on the web page (the state entry) and handed to
  # the native call (the participant row). Call 2 is a DM call that rings
  # them.
  describe "join/2 answering a ring while in a call in another space" do
    setup ctx do
      _ = start_supervised(Platform.Meetings.State)
      meetings_enabled = Application.get_env(:platform, :meetings_enabled)
      Application.put_env(:platform, :meetings_enabled, true)
      Application.put_env(:platform, :notifications_module, Recorder)
      Application.put_env(:platform, :voip_push_module, Recorder)

      on_exit(fn ->
        Application.put_env(:platform, :meetings_enabled, meetings_enabled)
        Application.delete_env(:platform, :notifications_module)
        Application.delete_env(:platform, :voip_push_module)
      end)

      held = meeting!(ctx.org)
      {:ok, _} = NativeCall.join(ctx.user, held.id)

      Platform.Meetings.State.broadcast_joined(
        ctx.user.id,
        held.chat_space_id,
        "Design sync",
        nil,
        held.slug,
        :meeting
      )

      on_exit(fn -> Platform.Meetings.State.broadcast_left(ctx.user.id) end)

      caller = create_user!()
      plain_member!(caller, ctx.org)
      {:ok, dm} = Chat.find_or_create_dm(caller.id, "user", ctx.user.id)
      assert {:ok, _} = Meetings.join_for_user(dm.id, caller.id, caller.name)

      assert [call] =
               Repo.all(
                 from(m in Meeting, where: m.chat_space_id == ^dm.id and m.kind == "dm_call")
               )

      ring!(call, ctx.user, caller)
      assert Platform.Meetings.Ringing.rung?(call.id, ctx.user.id)

      %{held: held, call: call, dm: dm, caller: caller, removals: stub_removals()}
    end

    test "moves over: in call 2, call 1's row closed, the state names call 2", ctx do
      assert {:ok, %{meeting: %{id: call_id}}} = NativeCall.join(ctx.user, ctx.call.id)
      assert call_id == ctx.call.id

      assert open_row?(ctx.dm.id, ctx.user)
      refute open_row?(ctx.held.chat_space_id, ctx.user)

      assert %{space_id: space_id, call_kind: :dm_call} =
               Platform.Meetings.State.get_for_user(ctx.user.id)

      assert space_id == ctx.dm.id
    end

    # Task 01a2bd9f: the row the move-over leaves names call 2 AND is the
    # native join's own, so no browser page takes the phone's call on load.
    test "moves over: call 2's row is native-marked, written after call 1's left", ctx do
      Platform.Meetings.State.subscribe(ctx.user.id)
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)

      row = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert row.space_id == ctx.dm.id
      assert Platform.Meetings.State.native_join?(row)

      user_id = ctx.user.id
      assert_received {:meeting_left, %{user_id: ^user_id}}
      assert_received {:meeting_joined, %{user_id: ^user_id}}
    end

    test "Switch: call 1's leave arriving AFTER the join for call 2 leaves call 2 alone", ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)

      # The app's late leave for call 1, sent once its media closed.
      assert :ok = NativeCall.leave(ctx.user, ctx.held.id)

      assert open_row?(ctx.dm.id, ctx.user)
      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == ctx.dm.id
    end

    test "after Switch, hanging up call 2 on the phone clears the state row and says left",
         ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)
      :ok = Platform.Meetings.State.subscribe(ctx.user.id)

      assert :ok = NativeCall.leave(ctx.user, ctx.call.id)

      assert Platform.Meetings.State.get_for_user(ctx.user.id) == nil
      user_id = ctx.user.id
      assert_receive {:meeting_left, %{user_id: ^user_id}}
      refute open_row?(ctx.dm.id, ctx.user)
    end

    test "call 1's late leave, then call 2's hang-up: the row survives the first, not the second",
         ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)
      :ok = Platform.Meetings.State.subscribe(ctx.user.id)

      assert :ok = NativeCall.leave(ctx.user, ctx.held.id)
      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == ctx.dm.id
      refute_receive {:meeting_left, _}, 50

      assert :ok = NativeCall.leave(ctx.user, ctx.call.id)
      assert Platform.Meetings.State.get_for_user(ctx.user.id) == nil
    end

    test "a duplicate_identity leave of call 2 keeps the state row", ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)
      :ok = Platform.Meetings.State.subscribe(ctx.user.id)

      assert :ok =
               NativeCall.leave(ctx.user, ctx.call.id, disconnect_reason: "duplicate_identity")

      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == ctx.dm.id
      assert open_row?(ctx.dm.id, ctx.user)
      refute_receive {:meeting_left, _}, 50
    end

    test "the caller hangs up first: the callee is still in call 2 and keeps the row", ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)

      # The other person leaves; a DM call stays live while anyone is in it
      # (`DmCall.human_in_call?/1`), and the phone does not end a call when
      # the far side leaves, only when its room goes.
      :ok = Meetings.leave_for_user(ctx.dm.id, ctx.caller.id)

      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == ctx.dm.id
      assert open_row?(ctx.dm.id, ctx.user)
      assert Repo.get!(Meeting, ctx.call.id).status == "live"
    end

    test "call 2 ended from the server: the phone's leave for it still clears the row", ctx do
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)

      # The room emptied or the call was ended elsewhere (`end_meeting/1`, as
      # the `room_finished` webhook does). A dm_call has no project topic, so
      # no shell hears it; the row goes when the phone, disconnected by the
      # room ending, reports its leave.
      {:ok, _} = Meetings.end_meeting(Repo.get!(Meeting, ctx.call.id))
      assert %{space_id: _} = Platform.Meetings.State.get_for_user(ctx.user.id)

      assert :ok = NativeCall.leave(ctx.user, ctx.call.id)
      assert Platform.Meetings.State.get_for_user(ctx.user.id) == nil
    end

    test "removes the person's own identity from call 1's LiveKit room", ctx do
      room_1 = Meetings.get_active_room(ctx.held.chat_space_id).livekit_room_name

      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)

      identity = "user:#{ctx.user.id}"
      assert_receive {:livekit_remove, ^room_1, ^identity}, 2_000
      refute_receive {:livekit_remove, _, _}, 100
    end

    test "a failed join for call 2 leaves call 1 fully in place", ctx do
      # Call 2's own call is switched off: the join fails before any write.
      ctx.call |> Ecto.Changeset.change(call_enabled: false) |> Repo.update!()

      assert {:error, _} = NativeCall.join(ctx.user, ctx.call.id)

      assert open_row?(ctx.held.chat_space_id, ctx.user)
      refute open_row?(ctx.dm.id, ctx.user)

      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == ctx.held.chat_space_id
      refute_receive {:livekit_remove, _, _}, 200
    end

    test "a join for call 2 that fails at its token leaves call 1 fully in place", ctx do
      # Every check passes and call 2's join itself fails (no LiveKit
      # credentials to mint its token). A non-empty list, so no env fallback.
      Application.put_env(:platform, :livekit, url: "wss://livekit.test", api_key: nil)

      assert {:error, :livekit_not_configured} = NativeCall.join(ctx.user, ctx.call.id)

      assert open_row?(ctx.held.chat_space_id, ctx.user)

      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.user.id)
      assert space_id == ctx.held.chat_space_id
      refute_receive {:livekit_remove, _, _}, 200
    end

    test "ringing is unchanged: the ring still names call 2 and nothing new rings", ctx do
      rings_before = Repo.aggregate(Platform.Meetings.Ring, :count)
      assert {:ok, _} = NativeCall.join(ctx.user, ctx.call.id)

      assert Repo.aggregate(Platform.Meetings.Ring, :count) == rings_before
      assert [_one_call] = Repo.all(from(m in Meeting, where: m.chat_space_id == ^ctx.dm.id))
    end

    test "a join that was NOT rung is still refused, and call 1 is untouched", ctx do
      other = meeting!(ctx.org)

      assert {:error, :in_another_call} = NativeCall.join(ctx.user, other.id)

      assert open_row?(ctx.held.chat_space_id, ctx.user)
      assert live_rows(other.chat_space_id) == []
      refute_receive {:livekit_remove, _, _}, 200
    end
  end

  defp ring!(%Meeting{} = call, user, inviter) do
    Repo.delete_all(
      from(r in Platform.Meetings.Ring, where: r.meeting_id == ^call.id and r.user_id == ^user.id)
    )

    %Platform.Meetings.Ring{}
    |> Platform.Meetings.Ring.changeset(%{
      meeting_id: call.id,
      user_id: user.id,
      inviter_user_id: inviter.id,
      trigger: "meeting_started",
      state: "ringing"
    })
    |> Repo.insert!()
  end

  defp open_row?(space_id, user) do
    Enum.any?(live_rows(space_id), &(&1.user_id == user.id and is_nil(&1.left_at)))
  end

  # The existing LiveKit test seam (`:livekit_req_client` with a `Req.Test`
  # plug): every RemoveParticipant is reported to the test as
  # `{:livekit_remove, room, identity}`.
  defp stub_removals do
    {:ok, _} = Application.ensure_all_started(:req)
    test_pid = self()
    Application.put_env(:platform, :livekit_req_client, Req.new(plug: {Req.Test, :native_move}))

    Req.Test.stub(:native_move, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)

      if conn.request_path == "/twirp/livekit.RoomService/RemoveParticipant" do
        %{"room" => room, "identity" => identity} = Jason.decode!(raw)
        send(test_pid, {:livekit_remove, room, identity})
      end

      Req.Test.json(conn, %{})
    end)

    on_exit(&Platform.LivekitStubPlug.restore_default_req_client/0)
    :ok
  end
end
