defmodule Platform.Meetings.DmCallCopyTest do
  @moduledoc """
  Task 01a2391c stage 3 (ADR 0067): every string a person reads about a DM
  call, quoted exactly as approved with the plan.

    * the CallKit name (`caller_name` in the VoIP payload),
    * the busy callee's alert (`meeting_ring_waiting`),
    * the missed / declined notice to the callee (`meeting_ring_missed`),
    * the name the native join returns, which the app shows on the caller's
      own CallKit call, the call screen and iOS Recents.

  Each is built for the person READING it from the space's participants. The
  stored `meeting.name` ("Call with Bob Lee") is the caller's view; a callee
  shown it would read their own name, which every DM test here refutes.

  The call is started the way production starts it, by pressing call
  (`Meetings.join_for_user/3`), so the ring is the real `Ringing` path.
  Transports go to `Recorder`; payloads are asserted by key, and no token is
  printed.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.Participant
  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Ring
  alias Platform.Meetings.Ringing
  alias Platform.Mobile.NativeCall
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

    alice = user!("Alice Park")
    bob = user!("Bob Lee")
    carol = user!("Carol Diaz")
    {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

    %{alice: alice, bob: bob, carol: carol, dm: dm}
  end

  # ── Fixtures ───────────────────────────────────────────────────────────────

  defp user!(name) do
    n = System.unique_integer([:positive])

    %User{}
    |> User.changeset(%{name: name, email: "dm-copy-#{n}@example.com", oidc_sub: "dm-copy-#{n}"})
    |> Repo.insert!()
  end

  defp group!(members, name \\ nil) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{name: name, slug: "dm-copy-group-#{n}", kind: "group"})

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

  defp channel!(members) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{name: "dm-copy-ch-#{n}", slug: "dm-copy-ch-#{n}", kind: "channel"})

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

  defp call!(space, caller) do
    assert {:ok, _} = Meetings.join_for_user(space.id, caller.id, caller.name)

    assert [call] =
             Repo.all(
               from(m in Meeting, where: m.chat_space_id == ^space.id and m.kind == "dm_call")
             )

    call
  end

  defp ring_for!(call, user) do
    Repo.one!(from(r in Ring, where: r.meeting_id == ^call.id and r.user_id == ^user.id))
  end

  defp voip_for(user) do
    user_id = user.id
    assert_received {:voip, ^user_id, payload}
    payload
  end

  defp notif_for(user, kind) do
    user_id = user.id
    assert_received {:notif_user, ^user_id, %{kind: ^kind} = notification}
    notification
  end

  defp refute_own_name(strings, user) do
    for s <- strings do
      refute s =~ user.name, "the callee is shown their own name: #{inspect(s)}"
      refute s =~ "Call with", "the stored caller-relative name leaked: #{inspect(s)}"
    end
  end

  # ── CallKit name ───────────────────────────────────────────────────────────

  describe "the VoIP caller_name" do
    test "DM: the caller as the callee's sidebar names them", ctx do
      call!(ctx.dm, ctx.alice)
      payload = voip_for(ctx.bob)

      # Own-name check FIRST, so a caller-relative name is caught by it, not
      # only by the exact-string assert below (Moore's mutant).
      refute_own_name([payload["caller_name"]], ctx.bob)
      assert payload["caller_name"] == "Alice Park"
    end

    test "DM: follows the callee's sidebar, i.e. the participant row, not the account", ctx do
      from(p in Participant,
        where: p.space_id == ^ctx.dm.id and p.participant_id == ^ctx.alice.id
      )
      |> Repo.update_all(set: [display_name: "Ali P."])

      assert Chat.display_name_for_space(ctx.dm, Chat.list_participants(ctx.dm.id), ctx.bob.id) ==
               "Ali P."

      call!(ctx.dm, ctx.alice)
      assert voip_for(ctx.bob)["caller_name"] == "Ali P."
    end

    test "DM: the sidebar's \"DM\" fallback becomes the caller's account name", ctx do
      from(p in Participant, where: p.space_id == ^ctx.dm.id)
      |> Repo.update_all(set: [display_name: nil])

      call!(ctx.dm, ctx.alice)
      assert voip_for(ctx.bob)["caller_name"] == "Alice Park"
    end

    test "unnamed group: the group title each callee sees", ctx do
      group = group!([ctx.alice, ctx.bob, ctx.carol])
      call!(group, ctx.alice)

      assert voip_for(ctx.bob)["caller_name"] == "Alice Park, Carol Diaz"
      assert voip_for(ctx.carol)["caller_name"] == "Alice Park, Bob Lee"
    end

    test "named group: the group's name, for every callee", ctx do
      group = group!([ctx.alice, ctx.bob, ctx.carol], "Design Crew")
      call!(group, ctx.alice)

      assert voip_for(ctx.bob)["caller_name"] == "Design Crew"
      assert voip_for(ctx.carol)["caller_name"] == "Design Crew"
    end
  end

  # ── Busy callee ────────────────────────────────────────────────────────────

  describe "the busy callee's alert" do
    test "DM: title the caller, body \"Calling you\", url the DM's chat route", ctx do
      channel = channel!([ctx.bob])
      assert {:ok, _} = Meetings.join_for_user(channel.id, ctx.bob.id, ctx.bob.name)

      call!(ctx.dm, ctx.alice)

      refute_received {:voip, _, _}
      alert = notif_for(ctx.bob, "meeting_ring_waiting")

      refute_own_name([alert.title, alert.body, alert.url], ctx.bob)
      assert alert.title == "Alice Park"
      assert alert.body == "Calling you"
      assert alert.url == "/chat/#{Chat.space_path_segment(ctx.dm)}"
      assert alert.url == "/chat/#{ctx.dm.id}", "a DM has no slug; the sidebar links its id"
      refute alert.url =~ "/meetings"
    end
  end

  # ── Missed / declined ──────────────────────────────────────────────────────

  describe "the missed notice to the callee" do
    test "DM, call still live", ctx do
      call = call!(ctx.dm, ctx.alice)
      ring = ring_for!(call, ctx.bob)

      assert {:ok, _} = Ringing.missed(ring)
      notice = notif_for(ctx.bob, "meeting_ring_missed")

      refute_own_name([notice.title, notice.body, notice.url], ctx.bob)
      assert notice.title == "Missed call from Alice Park"

      assert notice.body ==
               "Alice Park called. The call is still going. Tap to join."

      assert notice.url == "/chat/#{ctx.dm.id}"
    end

    test "DM, declined after the call ended", ctx do
      call = call!(ctx.dm, ctx.alice)
      ring = ring_for!(call, ctx.bob)

      # Ending the call moves the open ring to missed and sends the one
      # missed notice (task 01a28136 stage 2); a decline landing after it
      # is refused and sends no second notice.
      assert {:ok, _} = Meetings.end_meeting(call)
      notice = notif_for(ctx.bob, "meeting_ring_missed")

      assert {:error, :not_ringing} = Ringing.decline(ring)
      bob_id = ctx.bob.id
      refute_received {:notif_user, ^bob_id, %{kind: "meeting_ring_missed"}}

      refute_own_name([notice.title, notice.body], ctx.bob)
      assert notice.title == "Missed call from Alice Park"
      assert notice.body == "Alice Park called."
      assert notice.url == "/chat/#{ctx.dm.id}"
    end

    test "unnamed group: \"Missed call in\" the group title the callee sees", ctx do
      group = group!([ctx.alice, ctx.bob, ctx.carol])
      call = call!(group, ctx.alice)
      ring = ring_for!(call, ctx.bob)

      assert {:ok, _} = Ringing.missed(ring)
      notice = notif_for(ctx.bob, "meeting_ring_missed")

      assert notice.title == "Missed call in Alice Park, Carol Diaz"

      assert notice.body ==
               "Alice Park called. The call is still going. Tap to join."

      assert notice.url == "/chat/#{Chat.space_path_segment(group)}"
    end

    test "named group: \"Missed call in\" the group's name", ctx do
      group = group!([ctx.alice, ctx.bob, ctx.carol], "Design Crew")
      call = call!(group, ctx.alice)
      ring = ring_for!(call, ctx.carol)

      assert {:ok, _} = Ringing.decline(ring)
      notice = notif_for(ctx.carol, "meeting_ring_missed")

      assert notice.title == "Missed call in Design Crew"
      assert notice.body =~ "Alice Park called."
    end
  end

  # ── The native join's name ─────────────────────────────────────────────────

  describe "NativeCall.join/2 names the call for the joining user" do
    test "DM: the caller reads the callee, the callee reads the caller", ctx do
      call = call!(ctx.dm, ctx.alice)

      assert {:ok, %{meeting: alice_side}} = NativeCall.join(ctx.alice, call.id)
      assert {:ok, %{meeting: bob_side}} = NativeCall.join(ctx.bob, call.id)

      refute_own_name([bob_side.name], ctx.bob)
      refute_own_name([alice_side.name], ctx.alice)
      assert alice_side.name == "Bob Lee"
      assert bob_side.name == "Alice Park"
      assert alice_side.id == call.id and bob_side.id == call.id
    end

    test "groups: the group title each viewer sees, or the group's name", ctx do
      group = group!([ctx.alice, ctx.bob, ctx.carol])
      call = call!(group, ctx.alice)

      assert {:ok, %{meeting: %{name: "Bob Lee, Carol Diaz"}}} =
               NativeCall.join(ctx.alice, call.id)

      assert {:ok, %{meeting: %{name: "Alice Park, Carol Diaz"}}} =
               NativeCall.join(ctx.bob, call.id)

      # One call at a time: the native join now records the call it joined
      # (task 01a2bd9f stage 1), so Bob leaves the first group call before
      # joining the next, as the app does.
      :ok = NativeCall.leave(ctx.bob, call.id)

      named = group!([ctx.alice, ctx.bob], "Design Crew")
      named_call = call!(named, ctx.alice)
      assert {:ok, %{meeting: %{name: "Design Crew"}}} = NativeCall.join(ctx.bob, named_call.id)
    end
  end
end
