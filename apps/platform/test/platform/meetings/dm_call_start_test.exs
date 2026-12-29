defmodule Platform.Meetings.DmCallStartTest do
  @moduledoc """
  Task 01a2391c stage 2 (ADR 0067): pressing call in a DM or group DM creates
  or reuses the live `dm_call` meeting row, writes invite rows for the other
  members, and rings them through `Ringing.ring_for_start/1` (R1), from inside
  the shared `Meetings.join_for_user/3`.

  Transports are recorded, never real: `:voip_push_module` and
  `:notifications_module` point at `Recorder`, which forwards
  `{:voip, user_id, payload}` / `{:notif_user, user_id, payload}` to the test
  process. Payloads are asserted by key; a token is never printed.
  `:ringing_module` points at `RingSpy`, which records every
  `ring_for_start/1` call and then runs the real `Ringing`, so "rang once" is
  observed at the call, not inferred from the idempotent ring table.

  The join-meeting payload half of the Done-when lives in
  `PlatformWeb.ChatLiveDmCallTest`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Space
  alias Platform.Inbox.Item
  alias Platform.Meetings
  alias Platform.Meetings.MeetingSweeper
  alias Platform.Meetings.DmCall
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.MeetingNotifier
  alias Platform.Meetings.Participant
  alias Platform.Meetings.Ring
  alias Platform.Mobile.NativeCall
  alias Platform.Repo
  alias Platform.Tasks

  defmodule Recorder do
    @moduledoc false
    def install(pid), do: :persistent_term.put({__MODULE__, :owner}, pid)
    def uninstall, do: :persistent_term.erase({__MODULE__, :owner})

    def deliver_voip_to_user(user_id, payload), do: notify({:voip, user_id, payload})

    def fan_out_to_humans(participant_ids, payload, opts \\ []),
      do: notify({:notif, participant_ids, payload, opts})

    def fan_out_to_user(user_id, payload, _opts \\ []),
      do: notify({:notif_user, user_id, payload})

    def notify(msg) do
      case :persistent_term.get({__MODULE__, :owner}, nil) do
        nil -> :ok
        owner -> send(owner, msg)
      end

      :ok
    end
  end

  defmodule RingSpy do
    @moduledoc false
    def ring_for_start(meeting) do
      Platform.Meetings.DmCallStartTest.Recorder.notify({:ring_for_start, meeting.id})
      Platform.Meetings.Ringing.ring_for_start(meeting)
    end

    defdelegate ring_for_live_invite(meeting, invitee, inviter),
      to: Platform.Meetings.Ringing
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
    Application.put_env(:platform, :ringing_module, RingSpy)
    Recorder.install(self())

    on_exit(fn ->
      Application.put_env(:platform, :livekit, livekit)
      Application.put_env(:platform, :meetings_enabled, meetings_enabled)
      Application.delete_env(:platform, :notifications_module)
      Application.delete_env(:platform, :voip_push_module)
      Application.delete_env(:platform, :ringing_module)
      Recorder.uninstall()
    end)

    alice = user!("Alice Park")
    bob = user!("Bob Lee")
    {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

    %{alice: alice, bob: bob, dm: dm}
  end

  # ── Fixtures ───────────────────────────────────────────────────────────────

  defp user!(name) do
    n = System.unique_integer([:positive])

    %User{}
    |> User.changeset(%{name: name, email: "dm-call-#{n}@example.com", oidc_sub: "dm-call-#{n}"})
    |> Repo.insert!()
  end

  defp agent!(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Agent{
      slug: "dm-call-agent-#{n}",
      name: "#{name} #{n}",
      status: "active",
      model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
    })
  end

  defp space!(kind) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{name: "DM Call #{kind} #{n}", slug: "dm-call-#{kind}-#{n}", kind: kind})

    space
  end

  defp seat!(space, type, id, name) do
    {:ok, p} =
      Chat.add_participant(space.id, %{
        participant_type: type,
        participant_id: id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp seat_user!(space, user), do: seat!(space, "user", user.id, user.name)

  defp join!(space, user) do
    assert {:ok, %{token: token}} = Meetings.join_for_user(space.id, user.id, user.name)
    assert is_binary(token)
    :ok
  end

  defp dm_calls(space) do
    Repo.all(
      from(m in Meeting,
        where: m.chat_space_id == ^space.id and m.kind == "dm_call",
        order_by: [asc: m.inserted_at]
      )
    )
  end

  defp meeting_count, do: Repo.aggregate(Meeting, :count)
  defp space_count, do: Repo.aggregate(Space, :count)

  defp invites_for(meeting_id) do
    Repo.all(from(i in Invite, where: i.meeting_id == ^meeting_id))
  end

  defp rings_for(meeting_id) do
    Repo.all(from(r in Ring, where: r.meeting_id == ^meeting_id))
  end

  # Every recorded message so far, in arrival order. Each test drains ONCE
  # per step and filters the list, so no assertion reads a mailbox an
  # earlier filter already emptied.
  defp drain, do: receive_all([])

  # The RING pushes. A `ring_cancel` push (sent when a DM call ends with a
  # ring still open, task 01a28136 stage 2) is read with `cancels/1`.
  defp voip(msgs) do
    Enum.flat_map(msgs, fn
      {:voip, _user_id, %{"type" => "ring_cancel"}} -> []
      {:voip, user_id, payload} -> [{user_id, payload}]
      _ -> []
    end)
  end

  defp cancels(msgs) do
    for {:voip, user_id, %{"type" => "ring_cancel"} = payload} <- msgs, do: {user_id, payload}
  end

  defp tagged(msgs, tag), do: Enum.filter(msgs, &(elem(&1, 0) == tag))

  defp receive_all(acc) do
    receive do
      {tag, _, _} = msg when tag in [:voip, :notif_user] -> receive_all([msg | acc])
      {:notif, _, _, _} = msg -> receive_all([msg | acc])
      {:ring_for_start, _} = msg -> receive_all([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # ── Start ──────────────────────────────────────────────────────────────────

  describe "A calls B from their DM" do
    test "one dm_call row on the existing DM space, no new space, B rung once; nothing for A",
         ctx do
      spaces_before = space_count()

      join!(ctx.dm, ctx.alice)

      assert [call] = dm_calls(ctx.dm)
      assert call.status == "live"
      assert call.project_id == nil
      assert call.slug == call.id
      assert call.started_by_user_id == ctx.alice.id
      assert call.name == "Call with Bob Lee"
      assert space_count() == spaces_before

      assert [ring] = rings_for(call.id)
      assert ring.user_id == ctx.bob.id
      assert ring.trigger == "meeting_started"
      assert ring.inviter_user_id == ctx.alice.id

      assert [invite] = invites_for(call.id)
      assert invite.user_id == ctx.bob.id
      assert %DateTime{} = invite.delivered_at
      assert invite.delivery_carrier == DmCall.delivery_carrier()

      refute Enum.any?(invites_for(call.id), &(&1.user_id == ctx.alice.id))
      refute Enum.any?(rings_for(call.id), &(&1.user_id == ctx.alice.id))

      assert [{user_id, payload}] = voip(drain())
      assert user_id == ctx.bob.id

      assert Map.keys(payload) |> Enum.sort() ==
               ~w(caller_name install_host meeting_id ring_id sent_at space_id trigger)

      assert payload["meeting_id"] == call.id
      assert payload["space_id"] == ctx.dm.id
    end

    test "invites are written directly: no InviteDelivery push, inbox row or email", ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)

      # The ring went out (positive control on the same recorder) ...
      msgs = drain()
      assert [{bob_id, _}] = voip(msgs)
      assert bob_id == ctx.bob.id
      # ... and no alert push of any kind, which is what InviteDelivery's
      # internal carrier sends.
      assert tagged(msgs, :notif_user) == []
      assert tagged(msgs, :notif) == []

      assert Repo.aggregate(from(i in Item, where: i.user_id == ^ctx.bob.id), :count) == 0

      assert [%Invite{mail_delivery_id: nil, mail_error: nil, delivery_carrier: "dm_call_ring"}] =
               invites_for(call.id)
    end

    test "B joining the same call reuses it and rings nobody", ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)
      assert [{:ring_for_start, ring_meeting}] = tagged(drain(), :ring_for_start)
      assert ring_meeting == call.id

      assert {:ok, %Meeting{id: id}, :reused} = Meetings.ensure_dm_call(ctx.dm.id, ctx.bob.id)
      assert id == call.id

      join!(ctx.dm, ctx.bob)

      assert [%Meeting{id: ^id, status: "live"}] = dm_calls(ctx.dm)
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []
      assert length(rings_for(call.id)) == 1
    end

    test "A's second join (the web-to-native hand-off) reuses the call and rings nobody", ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)
      assert [{:ring_for_start, _}] = tagged(drain(), :ring_for_start)

      join!(ctx.dm, ctx.alice)

      assert [%Meeting{id: id}] = dm_calls(ctx.dm)
      assert id == call.id
      assert tagged(drain(), :ring_for_start) == []
    end
  end

  describe "group DM" do
    test "rings B and C, not A; an agent member gets no invite", ctx do
      carol = user!("Carol Diaz")
      agent = agent!("Helper")
      group = space!("group")
      seat_user!(group, ctx.alice)
      seat_user!(group, ctx.bob)
      seat_user!(group, carol)
      seat!(group, "agent", agent.id, agent.name)

      join!(group, ctx.alice)

      assert [call] = dm_calls(group)

      assert invites_for(call.id) |> Enum.map(& &1.user_id) |> Enum.sort() ==
               Enum.sort([ctx.bob.id, carol.id])

      assert rings_for(call.id) |> Enum.map(& &1.user_id) |> Enum.sort() ==
               Enum.sort([ctx.bob.id, carol.id])

      assert drain() |> voip() |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               Enum.sort([ctx.bob.id, carol.id])

      refute Enum.any?(invites_for(call.id), &(&1.user_id in [ctx.alice.id, agent.id]))
    end
  end

  describe "lifecycle" do
    test "after both leave, A calling again ends the old row, creates a new one and rings B again",
         ctx do
      join!(ctx.dm, ctx.alice)
      join!(ctx.dm, ctx.bob)
      [first] = dm_calls(ctx.dm)
      _ = drain()

      :ok = Meetings.leave_for_user(ctx.dm.id, ctx.alice.id)
      :ok = Meetings.leave_for_user(ctx.dm.id, ctx.bob.id)

      join!(ctx.dm, ctx.alice)

      assert [old, new] = dm_calls(ctx.dm)
      assert old.id == first.id
      assert old.status == "ended"
      assert new.status == "live"
      assert new.id != first.id

      assert [ring] = rings_for(new.id)
      assert ring.user_id == ctx.bob.id
      assert [{bob_id, payload}] = voip(drain())
      assert bob_id == ctx.bob.id
      assert payload["meeting_id"] == new.id
    end

    test "room_finished ends the live dm_call", ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)

      conn = Phoenix.ConnTest.build_conn()

      PlatformWeb.LivekitWebhookController.handle(conn, %{
        "event" => "room_finished",
        "room" => %{"name" => "space-#{ctx.dm.id}", "sid" => "RM_test"}
      })

      assert [%Meeting{id: id, status: "ended"}] = dm_calls(ctx.dm)
      assert id == call.id
    end
  end

  # ── Call-back while a worker row lingers (task 01a27ce2) ─────────────────

  describe "call-back while a worker row lingers" do
    # Seeded the way the LiveKit webhook writes a transcriber's join: no user
    # or agent FK, `metadata["identity"]` set.
    defp transcriber_row!(space) do
      {:ok, room} = Meetings.ensure_room(space.id)

      {:ok, row} =
        Meetings.upsert_live_participant(room, %{
          identity: "transcriber:" <> Ecto.UUID.generate(),
          name: "Transcription"
        })

      row
    end

    defp agent_row!(space) do
      {:ok, room} = Meetings.ensure_room(space.id)
      agent = agent!("Helper")

      {:ok, row} =
        Meetings.upsert_live_participant(room, %{identity: "agent:" <> agent.id, name: agent.name})

      row
    end

    defp hang_up_and_call_back!(ctx, seed_worker) do
      join!(ctx.dm, ctx.alice)
      join!(ctx.dm, ctx.bob)
      worker = seed_worker.(ctx.dm)
      assert worker.left_at == nil
      [first] = dm_calls(ctx.dm)
      _ = drain()

      :ok = Meetings.leave_for_user(ctx.dm.id, ctx.alice.id)
      :ok = Meetings.leave_for_user(ctx.dm.id, ctx.bob.id)

      join!(ctx.dm, ctx.alice)

      {first, worker}
    end

    defp assert_new_call_rang_bob(ctx, first) do
      assert [old, new] = dm_calls(ctx.dm)
      assert old.id == first.id
      assert old.status == "ended"
      assert new.status == "live"
      assert new.id != old.id

      assert [ring] = rings_for(new.id)
      assert ring.user_id == ctx.bob.id
      assert [{bob_id, payload}] = voip(drain())
      assert bob_id == ctx.bob.id
      assert payload["meeting_id"] == new.id
    end

    test "an un-left transcriber row does not keep the call alive: the call-back rings again",
         ctx do
      {first, _worker} = hang_up_and_call_back!(ctx, &transcriber_row!/1)
      assert_new_call_rang_bob(ctx, first)
    end

    test "an un-left agent row does not keep the call alive: the call-back rings again", ctx do
      {first, _worker} = hang_up_and_call_back!(ctx, &agent_row!/1)
      assert_new_call_rang_bob(ctx, first)
    end

    test "ending the old call stamps left_at on its lingering worker rows; the space's room stays the new call's",
         ctx do
      {first, transcriber} = hang_up_and_call_back!(ctx, &transcriber_row!/1)

      assert %Meeting{status: "ended", ended_at: %DateTime{}} = Repo.reload!(first)
      assert %Participant{left_at: %DateTime{}} = Repo.reload!(transcriber)

      # One room per space, shared by every call in it: the new call runs in
      # it, so it stays active rather than being finished.
      assert [room] = Repo.all(from(r in Meetings.Room, where: r.space_id == ^ctx.dm.id))
      assert room.status == "active"
      assert room.id == transcriber.room_id

      assert [alice_row] =
               Repo.all(
                 from(p in Participant,
                   where: p.room_id == ^room.id and is_nil(p.left_at)
                 )
               )

      assert alice_row.user_id == ctx.alice.id
    end

    test "the same for an agent row", ctx do
      {_first, agent_row} = hang_up_and_call_back!(ctx, &agent_row!/1)
      assert %Participant{left_at: %DateTime{}} = Repo.reload!(agent_row)
    end

    test "a human still in the call keeps it reused: the answer and the hand-off ring nobody",
         ctx do
      join!(ctx.dm, ctx.alice)
      transcriber = transcriber_row!(ctx.dm)
      [call] = dm_calls(ctx.dm)
      rings_before = rings_for(call.id)
      assert [{:ring_for_start, _}] = tagged(drain(), :ring_for_start)

      join!(ctx.dm, ctx.bob)

      assert [%Meeting{id: id, status: "live"}] = dm_calls(ctx.dm)
      assert id == call.id
      assert rings_for(call.id) == rings_before
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []

      join!(ctx.dm, ctx.alice)

      assert [%Meeting{id: ^id, status: "live"}] = dm_calls(ctx.dm)
      assert rings_for(call.id) == rings_before
      assert tagged(drain(), :ring_for_start) == []
      assert %Participant{left_at: nil} = Repo.reload!(transcriber)
    end
  end

  # ── A callee answering a ring that outlived its call (task 01a28136) ─────

  describe "a callee answering a stale ring" do
    defp participant_rows_for(user),
      do: Repo.all(from(p in Participant, where: p.user_id == ^user.id))

    defp rings_of(user), do: Repo.all(from(r in Ring, where: r.user_id == ^user.id))

    test "B answering after A hung up joins nothing: no new meeting, no new ring for A, :meeting_over",
         ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)
      assert [%Ring{user_id: bob_id}] = rings_for(call.id)
      assert bob_id == ctx.bob.id
      _ = drain()

      :ok = Meetings.leave_for_user(ctx.dm.id, ctx.alice.id)
      calls_before = length(dm_calls(ctx.dm))

      assert {:error, :meeting_over} = NativeCall.join(ctx.bob, call.id)

      assert length(dm_calls(ctx.dm)) == calls_before
      assert rings_of(ctx.alice) == []
      assert participant_rows_for(ctx.bob) == []
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []
      assert [{^bob_id, %{"meeting_id" => cancelled_id}}] = cancels(msgs)
      assert cancelled_id == call.id
      assert %Meeting{status: "ended"} = Repo.reload!(call)
    end

    test "B answering while A is still in the call reuses it", ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)
      _ = drain()

      assert {:ok, %{token: token, meeting: %{id: id}}} = NativeCall.join(ctx.bob, call.id)
      assert is_binary(token)
      assert id == call.id

      assert [%Meeting{id: ^id, status: "live"}] = dm_calls(ctx.dm)
      assert [%Participant{left_at: nil}] = participant_rows_for(ctx.bob)
      assert rings_of(ctx.alice) == []
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []
    end

    test "A's own native join after leaving still creates a new ringing call", ctx do
      join!(ctx.dm, ctx.alice)
      [first] = dm_calls(ctx.dm)
      _ = drain()

      :ok = Meetings.leave_for_user(ctx.dm.id, ctx.alice.id)

      assert {:ok, _} = NativeCall.join(ctx.alice, first.id)

      assert [old, new] = dm_calls(ctx.dm)
      assert old.id == first.id
      assert old.status == "ended"
      assert new.status == "live"
      assert [%Ring{user_id: bob_id}] = rings_for(new.id)
      assert bob_id == ctx.bob.id
      assert [{^bob_id, %{"meeting_id" => new_id}}] = voip(drain())
      assert new_id == new.id
    end
  end

  describe "concurrency" do
    test "A and B pressing call at once leaves exactly one live row", ctx do
      [a, b] =
        [ctx.alice, ctx.bob]
        |> Enum.map(fn user ->
          Task.async(fn -> Meetings.ensure_dm_call(ctx.dm.id, user.id) end)
        end)
        |> Task.await_many(10_000)

      assert {:ok, %Meeting{id: id_a}, _} = a
      assert {:ok, %Meeting{id: id_b}, _} = b
      assert id_a == id_b
      assert [%Meeting{status: "live"}] = dm_calls(ctx.dm)
    end

    test "the loser of the unique-index race adopts the winner's row as :reused", ctx do
      {:ok, winner, :created} = DmCall.create(ctx.dm, ctx.alice.id)

      assert {:ok, %Meeting{id: id}, :reused} = DmCall.create(ctx.dm, ctx.bob.id)
      assert id == winner.id
      assert [_] = dm_calls(ctx.dm)
      # The loser's invite rows rolled back with its meeting row.
      assert [%Invite{user_id: bob_id}] = invites_for(winner.id)
      assert bob_id == ctx.bob.id
    end
  end

  # ── Boundary ───────────────────────────────────────────────────────────────

  describe "other spaces are unchanged" do
    test "a channel quick call creates no meeting row and rings nobody", ctx do
      channel = space!("channel")
      seat_user!(channel, ctx.alice)
      seat_user!(channel, ctx.bob)
      before = meeting_count()

      assert {:ok, nil} = Meetings.ensure_dm_call(channel.id, ctx.alice.id)
      join!(channel, ctx.alice)

      assert meeting_count() == before
      assert Meetings.get_live_dm_call_for_space(channel.id) == nil
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []
    end

    test "joining a real meeting's space creates no row and rings nobody", ctx do
      {:ok, project} = Tasks.create_project(%{name: "DM Call #{System.unique_integer()}"})
      {:ok, meeting} = Meetings.create_meeting(%{project_id: project.id, name: "Standup"})
      {:ok, live} = Meetings.start_meeting(meeting)
      space = Chat.get_space(meeting.chat_space_id)
      before = meeting_count()

      join!(space, ctx.alice)

      assert meeting_count() == before
      assert Meetings.get_live_meeting_for_space(space.id).id == live.id
      assert Meetings.get_live_dm_call_for_space(space.id) == nil
      assert tagged(drain(), :ring_for_start) == []
    end

    test "a real meeting started via start_meeting still rings its invitee via MeetingNotifier",
         ctx do
      start_supervised!({MeetingNotifier, []})
      {:ok, project} = Tasks.create_project(%{name: "DM Call #{System.unique_integer()}"})
      {:ok, meeting} = Meetings.create_meeting(%{project_id: project.id, name: "Planning"})

      %Invite{}
      |> Invite.changeset(%{meeting_id: meeting.id, user_id: ctx.bob.id})
      |> Repo.insert!()

      {:ok, live} = Meetings.start_meeting(meeting)
      MeetingNotifier.subscribed_projects()

      assert [{:ring_for_start, id}] = tagged(drain(), :ring_for_start)
      assert id == live.id
      assert [%Ring{user_id: bob_id, trigger: "meeting_started"}] = rings_for(live.id)
      assert bob_id == ctx.bob.id
    end

    test "with meetings disabled, a DM join creates no row", ctx do
      Application.put_env(:platform, :meetings_enabled, false)

      join!(ctx.dm, ctx.alice)

      assert dm_calls(ctx.dm) == []
      assert tagged(drain(), :ring_for_start) == []
    end
  end

  describe "busy callee" do
    test "B active in another call gets the waiting alert, not a VoIP call", ctx do
      channel = space!("channel")
      seat_user!(channel, ctx.bob)
      join!(channel, ctx.bob)

      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)

      msgs = drain()
      assert voip(msgs) == []
      assert [{:notif_user, bob_id, notification}] = tagged(msgs, :notif_user)
      assert bob_id == ctx.bob.id
      assert notification.kind == "meeting_ring_waiting"
      assert notification.meeting_id == call.id
      assert [%Ring{user_id: ^bob_id}] = rings_for(call.id)
    end
  end

  # ── The sweep (ends calls nobody calls again) ─────────────────────────────

  describe "end_stale_dm_calls/1" do
    setup ctx do
      {:ok, room} = Meetings.ensure_room(ctx.dm.id)
      %{room: room}
    end

    defp backdated_call!(space, caller, started_at) do
      %Meeting{}
      |> Meeting.dm_call_changeset(%{
        chat_space_id: space.id,
        name: "Call with someone",
        livekit_room_name: "meeting-#{Ecto.UUID.generate()}",
        status: "live",
        started_at: started_at,
        started_by_user_id: caller.id
      })
      |> Repo.insert!()
    end

    defp participant!(room, user, joined_at, left_at, metadata \\ %{}) do
      %Participant{}
      |> Participant.changeset(%{
        room_id: room.id,
        user_id: user.id,
        display_name: user.name,
        joined_at: joined_at,
        left_at: left_at,
        metadata: metadata
      })
      |> Repo.insert!()
    end

    defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

    defp status(meeting), do: Repo.reload!(meeting).status

    test "ends a live call whose participants all left before the grace period", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.alice, ago(grace + 600), ago(grace + 60))
      participant!(ctx.room, ctx.bob, ago(grace + 500), ago(grace + 30))

      assert Meetings.end_stale_dm_calls() == 1
      assert status(call) == "ended"
    end

    # Task 01a2bd9f stage 3 (Moore's item 4): the sweep's end takes the
    # call state of everyone who had a row in the call with it, by the same
    # rule as `release_call_state/2`: only a state naming THIS space.
    test "ending a stale call releases its people's call state naming this space", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.alice, ago(grace + 599), ago(grace + 60))
      participant!(ctx.room, ctx.bob, ago(grace + 500), ago(grace + 30))

      Platform.Meetings.State.broadcast_joined(
        ctx.alice.id,
        ctx.dm.id,
        "Call",
        nil,
        nil,
        :dm_call
      )

      Platform.Meetings.State.broadcast_joined(ctx.bob.id, ctx.dm.id, "Call", nil, nil, :dm_call,
        native: true
      )

      on_exit(fn ->
        Platform.Meetings.State.broadcast_left(ctx.alice.id)
        Platform.Meetings.State.broadcast_left(ctx.bob.id)
      end)

      Platform.Meetings.State.subscribe(ctx.alice.id)

      assert Meetings.end_stale_dm_calls() == 1
      assert status(call) == "ended"
      assert Platform.Meetings.State.get_for_user(ctx.alice.id) == nil
      assert Platform.Meetings.State.get_for_user(ctx.bob.id) == nil
      alice_id = ctx.alice.id
      assert_received {:meeting_left, %{user_id: ^alice_id}}
    end

    # Moore's survivor 4: `call_people/1`'s `started_at` bound. Bob was only
    # in an EARLIER call in this DM (his row closed before this call
    # started), so this call's end is not his to release.
    test "ending a stale call never releases someone who was only in an earlier call", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.bob, ago(grace + 900), ago(grace + 700))
      participant!(ctx.room, ctx.alice, ago(grace + 599), ago(grace + 60))

      Platform.Meetings.State.broadcast_joined(ctx.bob.id, ctx.dm.id, "Call", nil, nil, :dm_call)
      on_exit(fn -> Platform.Meetings.State.broadcast_left(ctx.bob.id) end)

      assert Meetings.end_stale_dm_calls() == 1
      assert status(call) == "ended"
      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.bob.id)
      assert space_id == ctx.dm.id
    end

    test "ending a stale call never touches a call state naming another space", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.alice, ago(grace + 599), ago(grace + 60))
      other = space!("channel")

      Platform.Meetings.State.broadcast_joined(
        ctx.alice.id,
        other.id,
        "Other",
        nil,
        nil,
        :chat_call
      )

      on_exit(fn -> Platform.Meetings.State.broadcast_left(ctx.alice.id) end)

      assert Meetings.end_stale_dm_calls() == 1
      assert status(call) == "ended"
      assert %{space_id: space_id} = Platform.Meetings.State.get_for_user(ctx.alice.id)
      assert space_id == other.id
    end

    test "leaves alone a call whose last participant left within the grace period", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.alice, ago(grace + 600), ago(grace + 60))
      participant!(ctx.room, ctx.bob, ago(grace + 500), ago(div(grace, 2)))

      assert Meetings.end_stale_dm_calls() == 0
      assert status(call) == "live"
    end

    test "leaves alone a call that still has an active participant", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))

      # LiveKit-confirmed: an unconfirmed row this old is a ghost (see
      # "ghost human rows").
      participant!(ctx.room, ctx.alice, ago(grace + 600), nil, %{
        "livekit_seen_at" => DateTime.to_iso8601(ago(grace + 590))
      })

      assert Meetings.end_stale_dm_calls() == 0
      assert status(call) == "live"
    end

    test "leaves alone a call started within the grace period with nobody seated yet", ctx do
      call = backdated_call!(ctx.dm, ctx.alice, ago(10))

      assert Meetings.end_stale_dm_calls() == 0
      assert status(call) == "live"
    end

    test "ends a call whose only un-left row is the transcriber's, and stamps that row left",
         ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.alice, ago(grace + 600), ago(grace + 60))
      participant!(ctx.room, ctx.bob, ago(grace + 500), ago(grace + 30))

      {:ok, transcriber} =
        Meetings.upsert_live_participant(ctx.room, %{
          identity: "transcriber:" <> Ecto.UUID.generate(),
          name: "Transcription"
        })

      assert Meetings.end_stale_dm_calls() == 1
      assert status(call) == "ended"
      assert %Participant{left_at: %DateTime{}} = Repo.reload!(transcriber)
    end

    test "ends a call whose only un-left row is an agent's", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.alice, ago(grace + 600), ago(grace + 60))
      agent = agent!("Helper")

      {:ok, agent_row} =
        Meetings.upsert_live_participant(ctx.room, %{
          identity: "agent:" <> agent.id,
          name: agent.name
        })

      assert Meetings.end_stale_dm_calls() == 1
      assert status(call) == "ended"
      assert %Participant{left_at: %DateTime{}} = Repo.reload!(agent_row)
    end

    test "a human who left within the grace period still keeps it live beside a transcriber row",
         ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))
      participant!(ctx.room, ctx.alice, ago(grace + 600), ago(div(grace, 2)))

      {:ok, transcriber} =
        Meetings.upsert_live_participant(ctx.room, %{
          identity: "transcriber:" <> Ecto.UUID.generate(),
          name: "Transcription"
        })

      assert Meetings.end_stale_dm_calls() == 0
      assert status(call) == "live"
      assert %Participant{left_at: nil} = Repo.reload!(transcriber)
    end

    test "the meeting sweep tick runs it", ctx do
      grace = DmCall.stale_grace_seconds()
      call = backdated_call!(ctx.dm, ctx.alice, ago(grace + 600))

      assert {:noreply, _} = MeetingSweeper.handle_info(:tick, nil)
      assert status(call) == "ended"
    end
  end

  # ── Ghost human rows (task 01a28136) ─────────────────────────────────────
  #
  # A human row `join_for_user/3` wrote whose client never connected stays
  # un-left. It counts as "in the call" only while LiveKit confirmed it
  # (`metadata["livekit_seen_at"]`, stamped by the `participant_joined`
  # webhook) or it is younger than `DmCall.unconfirmed_row_cap_seconds/0`.

  describe "ghost human rows" do
    defp webhook_joined!(space, identity, name, sid) do
      {:ok, room} = Meetings.ensure_room(space.id)

      conn =
        PlatformWeb.LivekitWebhookController.handle(Phoenix.ConnTest.build_conn(), %{
          "event" => "participant_joined",
          "room" => %{"name" => room.livekit_room_name, "sid" => "RM_test"},
          "participant" => %{"identity" => identity, "name" => name, "sid" => sid}
        })

      conn
    end

    defp user_rows(space, user) do
      Repo.all(
        from(p in Participant,
          join: r in Meetings.Room,
          on: r.id == p.room_id,
          where: r.space_id == ^space.id and p.user_id == ^user.id and is_nil(p.left_at)
        )
      )
    end

    defp backdate!(%Participant{} = row, seconds_ago) do
      row
      |> Ecto.Changeset.change(joined_at: DateTime.add(DateTime.utc_now(), -seconds_ago, :second))
      |> Repo.update!()
    end

    defp seen_at(%Participant{metadata: metadata}), do: (metadata || %{})["livekit_seen_at"]

    test "an un-left unconfirmed human row older than the cap does not block a new ringing call",
         ctx do
      join!(ctx.dm, ctx.alice)
      [first] = dm_calls(ctx.dm)
      _ = drain()

      # A's client never connected: no webhook, no leave, row older than the cap.
      [ghost] = user_rows(ctx.dm, ctx.alice)
      assert seen_at(ghost) == nil
      backdate!(ghost, DmCall.unconfirmed_row_cap_seconds() + 30)

      join!(ctx.dm, ctx.alice)

      assert [old, new] = dm_calls(ctx.dm)
      assert old.id == first.id
      assert old.status == "ended"
      assert new.status == "live"
      assert [ring] = rings_for(new.id)
      assert ring.user_id == ctx.bob.id
      assert [{bob_id, payload}] = voip(drain())
      assert bob_id == ctx.bob.id
      assert payload["meeting_id"] == new.id
    end

    test "a reused participant row gets a fresh joined_at, so B's answer does not end the caller's new call",
         ctx do
      join!(ctx.dm, ctx.alice)
      _ = drain()
      [ghost] = user_rows(ctx.dm, ctx.alice)
      backdate!(ghost, DmCall.unconfirmed_row_cap_seconds() + 30)

      # A presses call again: the ghost call ends, a new one rings B, and A's
      # un-left row is reused with a fresh joined_at.
      join!(ctx.dm, ctx.alice)
      assert [_old, new] = dm_calls(ctx.dm)
      assert new.status == "live"
      [reused] = user_rows(ctx.dm, ctx.alice)
      assert reused.id == ghost.id

      assert DateTime.diff(DateTime.utc_now(), reused.joined_at) <
               DmCall.unconfirmed_row_cap_seconds()

      _ = drain()

      # B answers before any webhook confirms A's row.
      join!(ctx.dm, ctx.bob)

      assert [_old, %Meeting{id: id, status: "live"}] = dm_calls(ctx.dm)
      assert id == new.id
      refute Enum.any?(rings_for(new.id), &(&1.user_id == ctx.alice.id))
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []
    end

    test "a fresh unconfirmed human row still counts: the join reuses and rings nobody", ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)
      rings_before = rings_for(call.id)
      _ = drain()

      [row] = user_rows(ctx.dm, ctx.alice)
      assert seen_at(row) == nil

      join!(ctx.dm, ctx.bob)

      assert [%Meeting{id: id, status: "live"}] = dm_calls(ctx.dm)
      assert id == call.id
      assert rings_for(call.id) == rings_before
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []
    end

    test "a LiveKit-confirmed human row older than the cap still counts", ctx do
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)
      rings_before = rings_for(call.id)
      _ = drain()

      webhook_joined!(ctx.dm, "user:" <> ctx.alice.id, ctx.alice.name, "PA_alice")
      [row] = user_rows(ctx.dm, ctx.alice)
      assert is_binary(seen_at(row))
      backdate!(row, DmCall.unconfirmed_row_cap_seconds() + 30)

      join!(ctx.dm, ctx.bob)

      assert [%Meeting{id: id, status: "live"}] = dm_calls(ctx.dm)
      assert id == call.id
      assert rings_for(call.id) == rings_before
      msgs = drain()
      assert tagged(msgs, :ring_for_start) == []
      assert voip(msgs) == []
    end

    test "end_stale ends a call whose only un-left human row is an old unconfirmed ghost", ctx do
      grace = DmCall.stale_grace_seconds()
      started = DateTime.add(DateTime.utc_now(), -(grace + 600), :second)
      {:ok, room} = Meetings.ensure_room(ctx.dm.id)

      call =
        %Meeting{}
        |> Meeting.dm_call_changeset(%{
          chat_space_id: ctx.dm.id,
          name: "Call with someone",
          livekit_room_name: "meeting-#{Ecto.UUID.generate()}",
          status: "live",
          started_at: started,
          started_by_user_id: ctx.alice.id
        })
        |> Repo.insert!()

      ghost =
        %Participant{}
        |> Participant.changeset(%{
          room_id: room.id,
          user_id: ctx.alice.id,
          display_name: ctx.alice.name,
          joined_at: started
        })
        |> Repo.insert!()

      assert Meetings.end_stale_dm_calls() == 1
      assert Repo.reload!(call).status == "ended"
      # The cap decides "in the call"; it never stamps a human row left.
      assert %Participant{left_at: nil} = Repo.reload!(ghost)
    end

    test "a native joiner's participant_joined webhook stamps the same row a web joiner's does",
         ctx do
      # Web: A presses call in the browser.
      join!(ctx.dm, ctx.alice)
      [call] = dm_calls(ctx.dm)
      [alice_row] = user_rows(ctx.dm, ctx.alice)

      # Native: B answers in the iOS app (`/api/app/meetings/:id/join`).
      assert {:ok, %{identity: native_identity}} =
               Platform.Mobile.NativeCall.join(ctx.bob, call.id)

      [bob_row] = user_rows(ctx.dm, ctx.bob)
      assert seen_at(alice_row) == nil
      assert seen_at(bob_row) == nil

      # Each connection's webhook stamps the row its join wrote, no new row.
      webhook_joined!(ctx.dm, "user:" <> ctx.alice.id, ctx.alice.name, "PA_web")
      webhook_joined!(ctx.dm, native_identity, ctx.bob.name, "PA_native")

      assert [%Participant{id: alice_id} = alice_after] = user_rows(ctx.dm, ctx.alice)
      assert alice_id == alice_row.id
      assert is_binary(seen_at(alice_after))

      assert [%Participant{id: bob_id} = bob_after] = user_rows(ctx.dm, ctx.bob)
      assert bob_id == bob_row.id
      assert is_binary(seen_at(bob_after))

      # The native app's video-only companion connection is not the person's
      # row: it writes and stamps nothing.
      webhook_joined!(ctx.dm, Meetings.companion_identity(ctx.bob.id), ctx.bob.name, "PA_video")
      assert [%Participant{id: ^bob_id}] = user_rows(ctx.dm, ctx.bob)
    end

    test "a reconnect re-upsert merges metadata: the LiveKit stamp survives", ctx do
      join!(ctx.dm, ctx.alice)
      webhook_joined!(ctx.dm, "user:" <> ctx.alice.id, ctx.alice.name, "PA_first")
      [row] = user_rows(ctx.dm, ctx.alice)
      stamp = seen_at(row)
      assert is_binary(stamp)

      # LiveKit re-fires participant_joined for a new session of the same identity.
      webhook_joined!(ctx.dm, "user:" <> ctx.alice.id, ctx.alice.name, "PA_second")
      assert [%Participant{id: id} = after_reconnect] = user_rows(ctx.dm, ctx.alice)
      assert id == row.id
      assert after_reconnect.metadata["sid"] == "PA_second"
      assert seen_at(after_reconnect) == stamp

      # The web-to-native hand-off re-upserts through join_for_user/3, which
      # carries no stamp of its own.
      join!(ctx.dm, ctx.alice)
      assert [%Participant{id: ^id} = after_handoff] = user_rows(ctx.dm, ctx.alice)
      assert seen_at(after_handoff) == stamp
      assert after_handoff.metadata["identity"] == "user:" <> ctx.alice.id
    end
  end
end
