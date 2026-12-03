defmodule Platform.Meetings.ServiceStateTest do
  @moduledoc """
  `Platform.Meetings.ServiceState` (task 01a223a2 stage 3): each input moves
  its tier and broadcasts on the room topic; a source change writes a gap
  marker into the room's one transcript; recovery is quiet except down back
  to normal ("Transcription is back.").

  `async: false`: the state is one node-wide ETS table and the render names
  are application env. Shared sandbox so the ServiceState process can write.
  """

  use Platform.DataCase, async: false

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.Readiness
  alias Platform.Meetings.ServiceState
  alias Platform.Repo

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    saved =
      Map.new(
        [:meetings_rendered, :transcriber_presence_threshold_seconds],
        &{&1, Application.fetch_env(:platform, &1)}
      )

    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "on",
      stt_primary: "local"
    })

    Readiness.Cache.clear()

    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "SS #{n}", slug: "ss-#{n}", kind: "channel"})
    {:ok, room} = Meetings.ensure_room(space.id)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, MeetingsPubSub.room_topic(room.id))

    on_exit(fn ->
      ServiceState.reset(room.id)
      Readiness.Cache.clear()

      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    %{room: room, space: space}
  end

  defp human!(room) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "ss-#{n}@example.com",
        name: "Human #{n}",
        oidc_sub: "oidc-ss-#{n}"
      })

    {:ok, _} =
      Meetings.upsert_live_participant(room, %{identity: "user:#{user.id}", name: user.name})

    user
  end

  defp gaps(room) do
    case Meetings.get_transcript_for_room(room.livekit_room_name) do
      %{segments: segments} -> Enum.filter(segments, &(&1["kind"] == "gap"))
      _ -> []
    end
  end

  defp drain_broadcasts(acc \\ []) do
    receive do
      {:meeting_service_state, _room_id, state} -> drain_broadcasts([state | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  test "a room seen first is normal when a server route exists", %{room: room} do
    state = ServiceState.open(room)
    assert state.transcription.tier == :normal
    assert state.transcription.source == "primary"
    assert_receive {:meeting_service_state, room_id, _}
    assert room_id == room.id
  end

  test "with no server route the room starts on the device tier at once", %{room: room} do
    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "device",
      reduced_reason: "local_speech_tier_too_small",
      stt_primary: "none"
    })

    Readiness.Cache.clear()
    state = ServiceState.open(room)
    assert state.transcription.tier == :reduced
    assert state.transcription.source == "device"
    assert state.transcription.reason == :local_speech_tier_too_small
    refute ServiceState.server_transcription_normal?(room.id)
  end

  test "every no-server-route reason seeds the device tier; only the owner's opt-out is down",
       %{room: room} do
    for {rendered, tier} <- [
          {%{transcription: "off", off_reason: "stt_key_source_missing"}, :reduced},
          {%{transcription: "off", off_reason: "pending_key"}, :reduced},
          {%{transcription: "on", stt_primary: "hosted", stt_primary_key: "absent"}, :reduced},
          {%{transcription: "on", stt_primary: "none"}, :reduced},
          {%{transcription: "off", off_reason: "disabled_by_owner"}, :down}
        ] do
      Application.put_env(:platform, :meetings_rendered, rendered)
      Readiness.Cache.clear()
      ServiceState.reset(room.id)
      state = ServiceState.open(room)
      assert state.transcription.tier == tier, inspect(rendered)
      if tier == :reduced, do: assert(state.transcription.source == "device")
    end
  end

  test "the assistant seeds from its runtime and backup pieces", %{room: room} do
    saved = Application.fetch_env(:platform, :meeting_assistant_backup)

    on_exit(fn ->
      case saved do
        {:ok, v} -> Application.put_env(:platform, :meeting_assistant_backup, v)
        :error -> Application.delete_env(:platform, :meeting_assistant_backup)
      end
    end)

    # No runtime (not seeded here) and no backup: offline from the start.
    Application.put_env(:platform, :meeting_assistant_backup, :none)
    Readiness.Cache.clear()
    state = ServiceState.open(room)
    assert state.assistant.tier == :down
    assert state.assistant.reason == :no_backup

    # An answerable backup exists: the assistant starts normal (v3 stage 5,
    # review F2c). It reads switched only once a hand-off actually happens
    # (`AssistantFallback.hand_off/3`), never at room open.
    Application.put_env(
      :platform,
      :meeting_assistant_backup,
      {:agent, %Platform.Agents.Agent{slug: "backup"}}
    )

    Readiness.Cache.clear()
    ServiceState.reset(room.id)
    state = ServiceState.open(room)
    assert state.assistant.tier == :normal
    assert state.assistant.reason == nil
  end

  test "summary/0: counts by tier and the ids of rooms not normal", %{room: room} do
    ServiceState.open(room)
    :ok = ServiceState.segment_source(room, "backup")
    summary = ServiceState.summary()
    assert summary.count >= 1
    assert summary.transcription["switched"] >= 1
    assert room.id in summary.not_normal
  end

  test "a backup segment is switched and writes a no-gap marker", %{room: room} do
    ServiceState.open(room)
    _ = drain_broadcasts()
    :ok = ServiceState.segment_source(room, "backup")

    state = ServiceState.get(room.id)
    assert state.transcription.tier == :switched
    assert [%{transcription: %{tier: :switched}}] = drain_broadcasts()
    assert [gap] = gaps(room)
    assert gap["took_over"] == "backup"
    assert gap["started_at"] == gap["ended_at"]

    # The same source again is not a transition.
    :ok = ServiceState.segment_source(room, "backup")
    assert drain_broadcasts() == []
    assert length(gaps(room)) == 1
  end

  test "an unknown source reads as primary", %{room: room} do
    ServiceState.open(room)
    :ok = ServiceState.segment_source(room, "something")
    assert ServiceState.get(room.id).transcription.tier == :normal
  end

  test "presence loss past the threshold is down; the device then takes over with a real gap",
       %{room: room} do
    Application.put_env(:platform, :transcriber_presence_threshold_seconds, 0)
    human!(room)
    ServiceState.open(room)
    :ok = ServiceState.transcriber_present(room, false)
    Process.sleep(50)
    _ = :sys.get_state(ServiceState)

    state = ServiceState.get(room.id)
    assert state.transcription.tier == :down
    assert state.transcription.reason == :transcriber_absent
    assert state.gap

    Process.sleep(20)
    :ok = ServiceState.segment_source(room, "device")
    state = ServiceState.get(room.id)
    assert state.transcription.tier == :reduced
    assert state.transcription.recovered_at == nil
    assert [gap] = gaps(room)
    assert gap["took_over"] == "device"
    refute gap["started_at"] == gap["ended_at"]
  end

  test "presence loss with no human joined stays normal", %{room: room} do
    Application.put_env(:platform, :transcriber_presence_threshold_seconds, 0)
    ServiceState.open(room)
    :ok = ServiceState.transcriber_present(room, false)
    Process.sleep(50)
    _ = :sys.get_state(ServiceState)
    assert ServiceState.get(room.id).transcription.tier == :normal
  end

  test "the transcriber rejoining after a down is the one loud recovery", %{room: room} do
    Application.put_env(:platform, :transcriber_presence_threshold_seconds, 0)
    human!(room)
    ServiceState.open(room)
    :ok = ServiceState.transcriber_present(room, false)
    Process.sleep(50)
    _ = :sys.get_state(ServiceState)
    assert ServiceState.get(room.id).transcription.tier == :down

    :ok = ServiceState.transcriber_present(room, true)
    state = ServiceState.get(room.id)
    assert state.transcription.tier == :normal
    assert %DateTime{} = state.transcription.recovered_at
    assert [gap] = gaps(room)
    assert gap["took_over"] == nil
  end

  # v3 stage 5 (review F3b): every source change writes a gap entry at the
  # switch, device back to primary included.
  test "every source change writes a marker at the switch, primary included", %{room: room} do
    ServiceState.open(room)
    :ok = ServiceState.segment_source(room, "backup")
    :ok = ServiceState.segment_source(room, "primary")
    :ok = ServiceState.segment_source(room, "device")
    :ok = ServiceState.segment_source(room, "primary")

    assert Enum.map(gaps(room), & &1["took_over"]) == ["backup", "primary", "device", "primary"]
  end

  test "the transcriber rejoining while the device transcribes switches back at once",
       %{room: room} do
    Application.put_env(:platform, :transcriber_presence_threshold_seconds, 0)
    human!(room)
    ServiceState.open(room)
    :ok = ServiceState.transcriber_present(room, false)
    Process.sleep(50)
    _ = :sys.get_state(ServiceState)
    :ok = ServiceState.segment_source(room, "device")
    assert ServiceState.get(room.id).transcription.source == "device"
    assert [%{"took_over" => "device"}] = gaps(room)

    # The rejoin itself is the switch: no primary segment has arrived yet.
    :ok = ServiceState.transcriber_present(room, true)
    state = ServiceState.get(room.id)
    assert state.transcription.tier == :normal
    assert state.transcription.source == "primary"
    # Recovery from the device tier is quiet.
    assert state.transcription.recovered_at == nil
    assert [%{"took_over" => "device"}, back] = gaps(room)
    assert back["took_over"] == "primary"
    assert back["started_at"] == back["ended_at"]
  end

  test "recovery from switched or reduced is quiet: no recovered_at", %{room: room} do
    ServiceState.open(room)
    :ok = ServiceState.segment_source(room, "backup")
    :ok = ServiceState.segment_source(room, "primary")
    assert ServiceState.get(room.id).transcription.recovered_at == nil

    :ok = ServiceState.segment_source(room, "device")
    :ok = ServiceState.segment_source(room, "primary")
    assert ServiceState.get(room.id).transcription.recovered_at == nil
  end

  test "device unavailable while not normal is down; down to primary is back", %{room: room} do
    ServiceState.open(room)
    :ok = ServiceState.device_unavailable(room)
    assert ServiceState.get(room.id).transcription.tier == :normal

    :ok = ServiceState.segment_source(room, "device")
    :ok = ServiceState.device_unavailable(room)
    state = ServiceState.get(room.id)
    assert state.transcription.tier == :down
    assert state.transcription.reason == :device_transcription_unavailable

    :ok = ServiceState.segment_source(room, "primary")
    assert %DateTime{} = ServiceState.get(room.id).transcription.recovered_at
  end

  test "device unavailable while a backup is serving does not take transcription down",
       %{room: room} do
    ServiceState.open(room)
    :ok = ServiceState.segment_source(room, "backup")
    :ok = ServiceState.device_unavailable(room)
    assert ServiceState.get(room.id).transcription.tier == :switched
  end

  test "assistant and spoken replies move and broadcast once per change", %{room: room} do
    ServiceState.open(room)
    _ = drain_broadcasts()

    # The seeded meeting-assistant row has no voice runtime and the test
    # install has no answerable Burrow, so a room opens with the assistant
    # down (no backup).
    assert %{tier: :down, reason: :no_backup} = ServiceState.get(room.id).assistant

    :ok = ServiceState.assistant(room.id, :switched, :answering_from_backup)
    :ok = ServiceState.assistant(room.id, :switched, :answering_from_backup)
    :ok = ServiceState.spoken_replies(room.id, :reduced, :system_voice_unavailable)

    assert [first, second] = drain_broadcasts()
    assert first.assistant.tier == :switched
    assert second.spoken_replies.tier == :reduced
    assert second.spoken_replies.reason == :system_voice_unavailable
  end

  describe "report_runtime/2 on a room that is recording" do
    test "a voice runtime's report moves the tier while a recording runs", %{room: room} do
      {:ok, room} = room |> Meetings.Room.changeset(%{status: "recording"}) |> Repo.update()
      assert Meetings.get_active_room(room.space_id) == nil

      meeting = %Platform.Meetings.Meeting{id: Ecto.UUID.generate(), chat_space_id: room.space_id}

      assert {:ok, %{service: %{kind: "tts", tier: "switched"}}} =
               ServiceState.report_runtime(meeting, %{"kind" => "tts", "tier" => "switched"})

      assert ServiceState.get(room.id).spoken_replies.tier == :switched

      assert {:ok, _} = ServiceState.report_runtime(meeting, %{"kind" => "stt", "tier" => "down"})
      assert ServiceState.get(room.id).assistant.tier == :down
    end
  end

  describe "usage gateway refusals (task 01a22918 stage 4)" do
    test "a refusal is never silent: transcription stops with the code and a gap opens",
         %{room: room} do
      ServiceState.open(room)
      _ = drain_broadcasts()

      :ok =
        ServiceState.stt_refused(:out_of_credits, %{action: "buy_agent_credits", mode: "prepaid"})

      state = ServiceState.get(room.id)
      assert state.transcription.tier == :down
      assert state.transcription.reason == :out_of_credits
      assert state.transcription.refusal.action == "buy_agent_credits"
      assert %{started_at: %DateTime{}} = state.gap
      # Never the device tier: no fallback hides a refusal (canvas rev 11).
      refute PlatformWeb.ChatLive.MeetingServiceHooks.device_mode?(state)
      assert [%{transcription: %{tier: :down}}] = drain_broadcasts()
    end

    test "the same refusal twice broadcasts once; a different one moves again", %{room: room} do
      ServiceState.open(room)
      :ok = ServiceState.stt_refused(:monthly_cap_reached, %{limit: "agent"})
      _ = drain_broadcasts()
      :ok = ServiceState.stt_refused(:monthly_cap_reached, %{limit: "agent"})
      assert drain_broadcasts() == []
      :ok = ServiceState.stt_refused(:monthly_cap_reached, %{limit: "dictation"})
      assert [%{transcription: %{refusal: %{limit: "dictation"}}}] = drain_broadcasts()
    end

    test "recovery: the next success is \"Transcription is back.\" and closes the gap",
         %{room: room} do
      ServiceState.open(room)
      :ok = ServiceState.stt_refused(:ai_usage_suspended, %{})
      :ok = ServiceState.stt_recovered()

      state = ServiceState.get(room.id)
      assert state.transcription.tier == :normal
      assert %DateTime{} = state.transcription.recovered_at
      refute Map.has_key?(state.transcription, :refusal)
      assert state.gap == nil
      assert [gap] = gaps(room)
      assert gap["started_at"] && gap["ended_at"]

      notices = PlatformWeb.Components.Meetings.ServiceNotice.notices(state, role: :member)

      assert [%{text: "Transcription is back."}] =
               Enum.filter(notices, &(&1.area == :transcription))
    end

    test "recovery leaves a room down for another reason alone", %{room: room} do
      ServiceState.open(room)
      :ok = ServiceState.segment_source(room, "device")
      :ok = ServiceState.device_unavailable(room)
      :ok = ServiceState.stt_recovered()
      assert ServiceState.get(room.id).transcription.reason == :device_transcription_unavailable
    end

    test "a room opened while a refusal stands starts stopped, not on the device", %{room: room} do
      alias Platform.Hosting.GatewayRoute

      Application.put_env(:platform, :meetings_rendered, %{
        transcription: "on",
        stt_primary: "relay"
      })

      GatewayRoute.reset_cache()
      on_exit(fn -> GatewayRoute.reset_cache() end)

      {:ok, {:stored, _}} =
        GatewayRoute.apply_link(%{
          "agent_credits" => true,
          "gateway" => %{"base_url" => "https://gw.ss.test/v1", "token" => "bgw_ss-test-0123"}
        })

      :ok =
        GatewayRoute.record_refusal(:monthly_cap_reached, %{
          "mode" => "prepaid",
          "limit" => "auto_reload",
          "raised_by" => "owner"
        })

      Readiness.Cache.clear()
      state = ServiceState.open(room)
      assert state.transcription.tier == :down
      assert state.transcription.reason == :monthly_cap_reached
      assert state.transcription.refusal.limit == "auto_reload"

      # Credits off on a hosted install: no route, so the device tier (Dalton, 1 Dec).
      {:ok, :off} = GatewayRoute.apply_link(%{"agent_credits" => false})
      Readiness.Cache.clear()
      ServiceState.reset(room.id)
      state = ServiceState.open(room)
      assert {state.transcription.tier, state.transcription.source} == {:reduced, "device"}
      assert state.transcription.reason == :no_stt_route
    end
  end
end
