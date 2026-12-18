defmodule Platform.Meetings.MeetingRingSettingTest do
  @moduledoc """
  Task 01a2805f stage 2: the per-person meeting ring setting (Ringing R5).

  A meeting start (R1) and a live invite (R3) ring an invitee only while
  `Accounts.meeting_ring?/1` holds for them. With it off they still get the
  alert push and inbox row (`MeetingNotifier` on start, `InviteDelivery` on
  invite): neither depends on the ring. A `dm_call` never reads the setting.

  Every entry point is the real one: a started `MeetingNotifier` receiving
  the `{:meeting_started, _}` broadcast `Meetings.start_meeting/2` makes,
  `Meetings.invite_user/3` on a live meeting, and `Meetings.join_for_user/3`
  from a DM for a call. The transports are recorded, never real:
  `{:voip, user_id, payload}` for `:voip_push_module`,
  `{:notif_user, user_id, payload}` for `:notifications_module` and
  `{:inbox, attrs}` for `:inbox_module`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.MeetingNotifier
  alias Platform.Meetings.Ring
  alias Platform.Push.Notification
  alias Platform.Tasks

  defmodule Recorder do
    @moduledoc false
    def install(pid), do: :persistent_term.put({__MODULE__, :owner}, pid)
    def uninstall, do: :persistent_term.erase({__MODULE__, :owner})

    # `:voip_push_module`
    def deliver_voip_to_user(user_id, payload), do: notify({:voip, user_id, payload})

    # `:notifications_module`
    def fan_out_to_humans(participant_ids, payload, opts \\ []),
      do: notify({:notif, participant_ids, payload, opts})

    def fan_out_to_user(user_id, payload, _opts \\ []),
      do: notify({:notif_user, user_id, payload})

    # `:inbox_module`
    def emit(attrs) do
      notify({:inbox, attrs})
      {:ok, attrs}
    end

    # `:inbox_module`, called by `Meetings` when a user joins a room.
    def dismiss_by_source(_user_id, _source_type, _source_id, _opts \\ []), do: {:ok, 0}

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
    Application.put_env(:platform, :inbox_module, Recorder)
    Recorder.install(self())

    on_exit(fn ->
      Application.put_env(:platform, :livekit, livekit)
      Application.put_env(:platform, :meetings_enabled, meetings_enabled)
      Application.delete_env(:platform, :notifications_module)
      Application.delete_env(:platform, :voip_push_module)
      Application.delete_env(:platform, :inbox_module)
      Recorder.uninstall()
    end)

    n = System.unique_integer([:positive])
    {:ok, project} = Tasks.create_project(%{name: "Ring Setting #{n}"})
    %{project: project}
  end

  # ── Fixtures ───────────────────────────────────────────────────────────────

  defp user!(name) do
    n = System.unique_integer([:positive])

    %User{}
    |> User.changeset(%{
      name: name,
      email: "ring-set-#{n}@example.com",
      oidc_sub: "ring-set-#{n}"
    })
    |> Repo.insert!()
  end

  defp ring_off!(user) do
    {:ok, _} = Accounts.put_meeting_ring(user.id, false)
    refute Accounts.meeting_ring?(user.id)
    user
  end

  defp meeting!(project, attrs \\ %{}) do
    n = System.unique_integer([:positive])

    {:ok, meeting} =
      Meetings.create_meeting(
        Map.merge(
          %{project_id: project.id, name: "Setting Meeting #{n}", slug: "ring-set-#{n}"},
          attrs
        )
      )

    meeting
  end

  defp member!(meeting, user) do
    {:ok, p} =
      Chat.add_participant(meeting.chat_space_id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp host!(meeting, user) do
    p = member!(meeting, user)
    meeting |> Ecto.Changeset.change(host_participant_id: p.id) |> Repo.update!()
  end

  # Written directly, not through `invite_user/3`, so the start test sees
  # only what the start sends.
  defp invite_user!(meeting, user) do
    %Invite{}
    |> Invite.changeset(%{meeting_id: meeting.id, user_id: user.id})
    |> Repo.insert!()
  end

  defp live!(meeting) do
    {:ok, live} = Meetings.start_meeting(meeting)
    live
  end

  # Busy: an un-left participant row in another live meeting's active room.
  defp busy!(project, user) do
    elsewhere = project |> meeting!() |> live!()
    {:ok, _} = Meetings.join_for_user(elsewhere.chat_space_id, user.id, user.name)
    user
  end

  # Start for real: `start_meeting/2` broadcasts `{:meeting_started, _}` on
  # the project topic, the started `MeetingNotifier` handles it. A GenServer
  # call returns only after every message already in its mailbox, so after
  # `subscribed_projects/0` the fan-out AND the ring are done.
  defp start_through_notifier!(meeting, host) do
    {:ok, live} = Meetings.start_meeting(meeting, started_by_user_id: host.id)
    MeetingNotifier.subscribed_projects()
    live
  end

  defp dm_calls(space),
    do: Repo.all(from(m in Meeting, where: m.chat_space_id == ^space.id and m.kind == "dm_call"))

  defp rings_for(meeting_id),
    do: Repo.all(from(r in Ring, where: r.meeting_id == ^meeting_id))

  defp rings_for(meeting_id, user_id),
    do: Enum.filter(rings_for(meeting_id), &(&1.user_id == user_id))

  # Every recorded message so far, in arrival order. Drained once per step.
  defp drain, do: receive_all([])

  defp receive_all(acc) do
    receive do
      {tag, _, _} = msg when tag in [:voip, :notif_user] -> receive_all([msg | acc])
      {:notif, _, _, _} = msg -> receive_all([msg | acc])
      {:inbox, _} = msg -> receive_all([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp voip_to(msgs, user_id),
    do: for({:voip, ^user_id, payload} <- msgs, do: payload)

  defp notif_to(msgs, user_id),
    do: for({:notif_user, ^user_id, payload} <- msgs, do: payload)

  defp inbox_to(msgs, user_id),
    do: for({:inbox, %{user_id: ^user_id} = attrs} <- msgs, do: attrs)

  defp waiting_alerts(msgs, user_id) do
    msgs
    |> notif_to(user_id)
    |> Enum.filter(&match?(%Notification{kind: "meeting_ring_waiting"}, &1))
  end

  # ── T1 / T2: setting off keeps the alert, drops the ring ───────────────────

  test "setting off: meeting start writes no Ring row and sends no VoIP push, and the start alert push and inbox row still reach the invitee",
       ctx do
    start_supervised!({MeetingNotifier, []})
    host = user!("Hana Host")
    off = user!("Off Invitee") |> ring_off!()
    meeting = ctx.project |> meeting!() |> host!(host)
    member!(meeting, off)
    invite_user!(meeting, off)

    live = start_through_notifier!(meeting, host)
    msgs = drain()

    assert rings_for(live.id, off.id) == []
    assert voip_to(msgs, off.id) == []

    assert [push] = notif_to(msgs, off.id)
    assert push.title == "Hana Host started a meeting"

    assert [row] = inbox_to(msgs, off.id)
    assert row.kind == "meeting_starting"
    assert row.source_id == live.id
  end

  test "setting off: a live invite writes no Ring row and sends no VoIP push, and the invite alert push and inbox row still reach the invitee",
       ctx do
    host = user!("Hana Host")
    off = user!("Off Invitee") |> ring_off!()
    meeting = ctx.project |> meeting!(%{name: "Sync"}) |> host!(host)
    member!(meeting, off)
    live = live!(meeting)
    assert %Meeting{status: "live"} = Meetings.get_meeting(live.id)
    drain()

    {:ok, _} = Meetings.invite_user(live, off.id, inviter_user_id: host.id)
    msgs = drain()

    assert rings_for(live.id, off.id) == []
    assert voip_to(msgs, off.id) == []

    assert [push] = notif_to(msgs, off.id)
    assert push.title == "Meeting invite: Sync"
    assert push.url == "/meetings/#{live.slug}"

    assert [row] = inbox_to(msgs, off.id)
    assert row.kind == "meeting_invited"
    assert row.source_id == live.id
  end

  # ── T3: the default is unchanged ───────────────────────────────────────────

  test "setting on or never set: meeting start and live invite ring exactly as before", ctx do
    start_supervised!({MeetingNotifier, []})
    host = user!("Hana Host")
    on = user!("On Invitee")
    {:ok, _} = Accounts.put_meeting_ring(on.id, true)
    unset = user!("Unset Invitee")
    refute Map.has_key?(Accounts.get_user_preferences(unset.id), Accounts.meeting_ring_key())

    # Start.
    meeting = ctx.project |> meeting!() |> host!(host)
    invite_user!(meeting, on)
    invite_user!(meeting, unset)
    live = start_through_notifier!(meeting, host)
    msgs = drain()

    for user <- [on, unset] do
      assert [%Ring{trigger: "meeting_started"}] = rings_for(live.id, user.id)
      assert [_] = voip_to(msgs, user.id)
    end

    # Live invite.
    other = ctx.project |> meeting!() |> host!(host) |> live!()
    MeetingNotifier.subscribed_projects()
    drain()

    for user <- [on, unset] do
      {:ok, _} = Meetings.invite_user(other, user.id, inviter_user_id: host.id)
    end

    msgs = drain()

    for user <- [on, unset] do
      assert [%Ring{trigger: "live_invite"}] = rings_for(other.id, user.id)
      assert [%{"trigger" => "live_invite"}] = voip_to(msgs, user.id)
    end
  end

  # ── T4 / T5: a DM call never reads the setting ─────────────────────────────

  test "dm_call rings a callee whose meeting ring setting is off" do
    alice = user!("Alice Park")
    bob = user!("Bob Lee") |> ring_off!()
    {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

    assert {:ok, _} = Meetings.join_for_user(dm.id, alice.id, alice.name)

    assert [call] = dm_calls(dm)

    assert [%Ring{trigger: "meeting_started"}] = rings_for(call.id, bob.id)
    assert [_] = voip_to(drain(), bob.id)
  end

  test "dm_call to a busy callee with the setting off still gets the meeting_ring_waiting alert",
       ctx do
    alice = user!("Alice Park")
    bob = user!("Bob Lee") |> ring_off!()
    {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)
    busy!(ctx.project, bob)
    drain()

    assert {:ok, _} = Meetings.join_for_user(dm.id, alice.id, alice.name)

    assert [call] = dm_calls(dm)

    msgs = drain()
    assert voip_to(msgs, bob.id) == []
    assert [alert] = waiting_alerts(msgs, bob.id)
    assert alert.meeting_id == call.id
    assert [%Ring{id: ring_id}] = rings_for(call.id, bob.id)
    assert alert.ring_id == ring_id
  end

  # ── T6: off and busy, a meeting start sends no waiting alert ───────────────

  test "setting off and busy: a multi-person meeting start sends no meeting_ring_waiting alert",
       ctx do
    start_supervised!({MeetingNotifier, []})
    host = user!("Hana Host")
    off_busy = user!("Off Busy") |> ring_off!()
    on_busy = user!("On Busy")
    busy!(ctx.project, off_busy)
    busy!(ctx.project, on_busy)
    MeetingNotifier.subscribed_projects()

    meeting = ctx.project |> meeting!() |> host!(host)
    invite_user!(meeting, off_busy)
    invite_user!(meeting, on_busy)
    drain()

    live = start_through_notifier!(meeting, host)
    msgs = drain()

    assert waiting_alerts(msgs, off_busy.id) == []
    assert rings_for(live.id, off_busy.id) == []
    assert voip_to(msgs, off_busy.id) == []

    # Positive control on the same start: a busy invitee with the setting on
    # still gets the waiting alert.
    assert [%Notification{meeting_id: meeting_id}] = waiting_alerts(msgs, on_busy.id)
    assert meeting_id == live.id
  end
end
