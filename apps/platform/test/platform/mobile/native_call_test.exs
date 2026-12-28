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
end
