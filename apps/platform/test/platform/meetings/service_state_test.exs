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
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings
  alias Platform.Meetings.DeviceTranscription
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.Readiness
  alias Platform.Meetings.ServiceState
  alias Platform.Repo
  alias PlatformWeb.Components.Meetings.ServiceNotice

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

  defp seed!(room, rendered) do
    Application.put_env(:platform, :meetings_rendered, rendered)
    Readiness.Cache.clear()
    ServiceState.reset(room.id)
    ServiceState.open(room)
  end

  defp device_caller!(room) do
    user = human!(room)

    %{
      user_id: user.id,
      space_id: room.space_id,
      room_name: room.livekit_room_name,
      participant_id: Ecto.UUID.generate(),
      display_name: user.name
    }
  end

  defp persist_primary!(room, text) do
    {:ok, transcript} =
      Meetings.ensure_transcript(%{room_id: room.livekit_room_name, space_id: room.space_id})

    {:ok, _} =
      Meetings.append_segment(transcript.id, %{
        "id" => "primary-" <> Ecto.UUID.generate(),
        "text" => text,
        "speaker_name" => "Speaker",
        "start_time" => 0,
        "end_time" => 1_000,
        "metadata" => %{"stt_source" => "primary"}
      })

    :ok = ServiceState.segment_source(room, "primary")
    transcript
  end

  defp spoken_lines(transcript) do
    Repo.get!(Meetings.Transcript, transcript.id).segments
    |> Enum.reject(&(&1["kind"] == "gap"))
    |> Enum.map(&get_in(&1, ["metadata", "stt_source"]))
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
    # Device-only by design: the install's baseline (task 01a23a63 stage 1).
    assert ServiceState.baseline?(state.transcription)
    refute ServiceState.server_transcription_normal?(room.id)
  end

  test "every no-server-route reason seeds the device tier; only the owner's opt-out is down",
       %{room: room} do
    # The third column: whether the device tier is the install's baseline
    # (task 01a23a63 stage 1). A lost key is configured-then-lost, not baseline.
    for {rendered, tier, baseline?} <- [
          {%{transcription: "off", off_reason: "stt_key_source_missing"}, :reduced, false},
          {%{transcription: "off", off_reason: "pending_key"}, :reduced, true},
          {%{transcription: "on", stt_primary: "hosted", stt_primary_key: "absent"}, :reduced,
           false},
          {%{transcription: "on", stt_primary: "none"}, :reduced, true},
          {%{transcription: "off", off_reason: "disabled_by_owner"}, :down, false}
        ] do
      Application.put_env(:platform, :meetings_rendered, rendered)
      Readiness.Cache.clear()
      ServiceState.reset(room.id)
      state = ServiceState.open(room)
      assert state.transcription.tier == tier, inspect(rendered)
      if tier == :reduced, do: assert(state.transcription.source == "device")
      assert ServiceState.baseline?(state.transcription) == baseline?, inspect(rendered)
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

  # Task 01a2865d stage 3: a transcriber sent back inside the threshold left
  # a hole with no marker. One gap now spans the leave to the rejoin.
  test "a rejoin under the threshold writes exactly one gap, from the leave to the rejoin",
       %{room: room} do
    Application.put_env(:platform, :transcriber_presence_threshold_seconds, 120)
    human!(room)
    ServiceState.open(room)

    :ok = ServiceState.transcriber_present(room, false)
    left_at = ServiceState.get(room.id).transcription.absent_since
    assert %DateTime{} = left_at
    Process.sleep(20)
    :ok = ServiceState.transcriber_present(room, true)
    rejoined_at = DateTime.utc_now()

    state = ServiceState.get(room.id)
    assert state.transcription.tier == :normal
    refute Map.has_key?(state.transcription, :absent_since)

    assert [gap] = gaps(room)
    assert gap["took_over"] == "primary"
    assert gap["started_at"] == DateTime.to_iso8601(left_at)
    {:ok, ended_at, _} = DateTime.from_iso8601(gap["ended_at"])
    assert DateTime.compare(left_at, ended_at) == :lt
    assert DateTime.compare(ended_at, rejoined_at) in [:lt, :eq]

    # A second join with nothing in between writes nothing more.
    :ok = ServiceState.transcriber_present(room, true)
    assert [_] = gaps(room)
  end

  test "a rejoin after the threshold still writes exactly one gap", %{room: room} do
    Application.put_env(:platform, :transcriber_presence_threshold_seconds, 0)
    human!(room)
    ServiceState.open(room)

    :ok = ServiceState.transcriber_present(room, false)
    Process.sleep(50)
    _ = :sys.get_state(ServiceState)
    assert ServiceState.get(room.id).transcription.reason == :transcriber_absent

    :ok = ServiceState.transcriber_present(room, true)
    assert ServiceState.get(room.id).transcription.tier == :normal
    assert [gap] = gaps(room)
    refute gap["started_at"] == gap["ended_at"]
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
      assert Meetings.get_active_room(room.space_id).id == room.id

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

  describe "the device tier as the install baseline (task 01a23a63 stage 1)" do
    test "no env: a room opens on the device tier as the install baseline", %{room: room} do
      state = seed!(room, %{})
      assert state.transcription.tier == :reduced
      assert state.transcription.source == "device"
      assert state.transcription.reason == :stt_not_rendered
      assert ServiceState.baseline?(state.transcription)
      # What transcribes is unchanged: device segments are accepted and each
      # participant's recognizer starts.
      refute ServiceState.server_transcription_normal?(room.id)
      assert PlatformWeb.ChatLive.MeetingServiceHooks.device_mode?(state)
    end

    test "device-only by design is baseline", %{room: room} do
      for reason <- ["stt_endpoint_required", "local_speech_tier_too_small", "local_speech_off"] do
        state = seed!(room, %{transcription: "device", reduced_reason: reason})
        assert {state.transcription.tier, state.transcription.source} == {:reduced, "device"}
        assert state.transcription.reason == String.to_existing_atom(reason)
        assert ServiceState.baseline?(state.transcription), reason
      end

      # An unknown reduced reason reads :no_server_transcription: still device-only.
      state = seed!(room, %{transcription: "device", reduced_reason: "something_else"})
      assert state.transcription.reason == :no_server_transcription
      assert ServiceState.baseline?(state.transcription)

      # Relay with no route (credits off): on-device by design.
      GatewayRoute.reset_cache()
      on_exit(fn -> GatewayRoute.reset_cache() end)
      {:ok, :off} = GatewayRoute.apply_link(%{"agent_credits" => false})
      state = seed!(room, %{transcription: "on", stt_primary: "relay"})
      assert state.transcription.reason == :no_stt_route
      assert ServiceState.baseline?(state.transcription)
    end

    test "server configured then lost is not baseline", %{room: room} do
      configured = %{transcription: "on", stt_primary: "local"}

      # (i) a device segment after the server was serving.
      state = seed!(room, configured)
      refute ServiceState.baseline?(state.transcription)
      :ok = ServiceState.segment_source(room, "device")
      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.source} == {:reduced, "device"}
      refute ServiceState.baseline?(t)
      refute Map.has_key?(t, :baseline)

      # (ii) the server route goes away mid-meeting.
      seed!(room, configured)
      :ok = ServiceState.stt_route_gone()
      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.source, t.reason} == {:reduced, "device", :no_stt_route}
      refute ServiceState.baseline?(t)

      # (iii) the transcriber absent past the threshold, then the device takes over.
      Application.put_env(:platform, :transcriber_presence_threshold_seconds, 0)
      human!(room)
      seed!(room, configured)
      :ok = ServiceState.transcriber_present(room, false)
      Process.sleep(50)
      _ = :sys.get_state(ServiceState)
      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.reason} == {:down, :transcriber_absent}
      refute ServiceState.baseline?(t)
      :ok = ServiceState.segment_source(room, "device")
      t = ServiceState.get(room.id).transcription
      assert t.tier == :reduced
      refute ServiceState.baseline?(t)

      # A hosted route whose key went missing: configured, then lost.
      state = seed!(room, %{transcription: "off", off_reason: "stt_key_source_missing"})
      assert {state.transcription.tier, state.transcription.source} == {:reduced, "device"}
      assert state.transcription.reason == :stt_key_source_missing
      refute ServiceState.baseline?(state.transcription)
    end

    test "device unavailable in a baseline room is stopped, never baseline", %{room: room} do
      state = seed!(room, %{})
      assert ServiceState.baseline?(state.transcription)

      # A device segment in a baseline room is not a transition: the flag stays.
      :ok = ServiceState.segment_source(room, "device")
      assert ServiceState.baseline?(ServiceState.get(room.id).transcription)

      :ok = ServiceState.device_unavailable(room)
      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.reason} == {:down, :device_transcription_unavailable}
      refute ServiceState.baseline?(t)
      refute Map.has_key?(t, :baseline)
    end

    test "baseline?/1 is true only for the flagged device tier" do
      assert ServiceState.baseline?(%{tier: :reduced, source: "device", baseline: true})
      refute ServiceState.baseline?(%{tier: :reduced, source: "device"})
      refute ServiceState.baseline?(%{tier: :down, source: "device", baseline: true})
      refute ServiceState.baseline?(%{tier: :normal, source: "primary", baseline: true})
      refute ServiceState.baseline?(nil)
    end
  end

  describe "switch-back measurement" do
    setup do
      DeviceTranscription.reset_rate_limits()
      on_exit(fn -> DeviceTranscription.reset_rate_limits() end)
      :ok
    end

    # On origin/main 71de46f the same body observed the device segment
    # ACCEPTED after the join (the room stayed on the device tier until the
    # first primary segment), so both sources persisted the same speech.
    # The busiest install runs a server transcriber with NO MEETINGS_* render
    # settings: Readiness says :stt_not_rendered there, and the join must
    # still switch, or the device and the server transcribe the same speech.
    test "no render settings + transcriber joins: switches to primary, drops baseline, device segments refused",
         %{room: room} do
      Application.put_env(:platform, :meetings_rendered, %{})
      Readiness.Cache.clear()
      ServiceState.reset(room.id)
      assert ServiceState.baseline?(ServiceState.open(room).transcription)
      caller = device_caller!(room)

      :ok = ServiceState.transcriber_present(room, true)

      assert {:error, :server_transcription_normal} =
               DeviceTranscription.accept(caller, %{"text" => "we ship on Tuesday"})

      transcript = persist_primary!(room, "we ship on Tuesday")

      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.source} == {:normal, "primary"}
      refute Map.has_key?(t, :baseline)
      refute ServiceState.baseline?(t)
      assert spoken_lines(transcript) == ["primary"]
    end

    # The busiest install's whole path, step by step: no render settings, a
    # working server transcriber. At every step the room is either the
    # baseline device tier or on primary, never a fall. The notice render for
    # the baseline steps (open, device segment before the join) is stage 3's
    # change to ServiceNotice; from the join on, the room is on primary and no
    # `transcription_device` notice renders today.
    test "no render settings + working server transcriber: never a fall from open to primary segments",
         %{room: room} do
      alias PlatformWeb.Components.Meetings.ServiceNotice

      quiet_or_baseline = fn ->
        state = ServiceState.get(room.id)
        t = state.transcription
        assert ServiceState.baseline?(t) or (t.source == "primary" and t.tier == :normal)
        state
      end

      device_notice? = fn state ->
        state
        |> ServiceNotice.notices(role: :member)
        |> Enum.any?(&(&1.id == :transcription_device))
      end

      Application.put_env(:platform, :meetings_rendered, %{})
      Readiness.Cache.clear()
      ServiceState.reset(room.id)
      caller = device_caller!(room)

      # Room open: the baseline device tier.
      assert ServiceState.baseline?(ServiceState.open(room).transcription)
      quiet_or_baseline.()

      # A device segment before the transcriber joins: the no-op branch, the
      # flag stays.
      assert {:ok, _} = DeviceTranscription.accept(caller, %{"text" => "before the join"})
      assert ServiceState.baseline?(quiet_or_baseline.().transcription)

      # The transcriber joins: primary, no flag, no device notice.
      :ok = ServiceState.transcriber_present(room, true)
      state = quiet_or_baseline.()
      assert state.transcription.source == "primary"
      refute Map.has_key?(state.transcription, :baseline)
      refute device_notice?.(state)

      # A device segment in between is refused and changes nothing.
      assert {:error, :server_transcription_normal} =
               DeviceTranscription.accept(caller, %{"text" => "in between"})

      state = quiet_or_baseline.()
      assert state.transcription.source == "primary"
      refute device_notice?.(state)

      # Primary segments arrive: still primary, still no device notice.
      persist_primary!(room, "first primary line")
      persist_primary!(room, "second primary line")
      state = quiet_or_baseline.()
      assert {state.transcription.tier, state.transcription.source} == {:normal, "primary"}
      refute device_notice?.(state)
    end

    test "the transcriber joining a relay install with no route stays on the device tier",
         %{room: room} do
      GatewayRoute.reset_cache()
      on_exit(fn -> GatewayRoute.reset_cache() end)
      {:ok, :off} = GatewayRoute.apply_link(%{"agent_credits" => false})
      assert GatewayRoute.current() == :none

      Application.put_env(:platform, :meetings_rendered, %{
        transcription: "on",
        stt_primary: "relay"
      })

      Readiness.Cache.clear()
      ServiceState.reset(room.id)
      assert ServiceState.open(room).transcription.reason == :no_stt_route
      caller = device_caller!(room)

      :ok = ServiceState.transcriber_present(room, true)

      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.source, t.reason} == {:reduced, "device", :no_stt_route}
      assert ServiceState.baseline?(t)

      assert {:ok, _} = DeviceTranscription.accept(caller, %{"text" => "we ship on Tuesday"})
      assert ServiceState.baseline?(ServiceState.get(room.id).transcription)
    end
  end

  describe "the install's normal setup shows no notice (task 01a23a63)" do
    setup do
      saved = Application.fetch_env(:platform, :meeting_assistant_backup)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:platform, :meeting_assistant_backup, v)
          :error -> Application.delete_env(:platform, :meeting_assistant_backup)
        end
      end)

      :ok
    end

    defp notice_ids(state), do: state |> ServiceNotice.notices() |> Enum.map(& &1.id)

    test "no server route (:stt_not_rendered): no device notice, no mark; a real fall shows both",
         %{room: room} do
      state = seed!(room, %{})
      assert state.transcription.reason == :stt_not_rendered
      assert {state.transcription.tier, state.transcription.source} == {:reduced, "device"}

      refute :transcription_device in notice_ids(state)
      assert ServiceNotice.mark_tier(state.transcription) == nil
      assert ServiceNotice.transcription_label(state.transcription) == nil

      # Server transcription serves, then the device takes over: a fall.
      :ok = ServiceState.segment_source(room, "primary")
      :ok = ServiceState.segment_source(room, "device")
      fallen = ServiceState.get(room.id)
      assert fallen.transcription.reason == :no_server_transcription
      refute Map.has_key?(fallen.transcription, :baseline)

      assert :transcription_device in notice_ids(fallen)
      assert ServiceNotice.mark_tier(fallen.transcription) == :reduced
    end

    test "a lost key seeds the device tier with its notice", %{room: room} do
      state = seed!(room, %{transcription: "off", off_reason: "stt_key_source_missing"})
      assert {state.transcription.tier, state.transcription.source} == {:reduced, "device"}
      assert :transcription_device in notice_ids(state)
      assert ServiceNotice.mark_tier(state.transcription) == :reduced
    end

    test "no assistant runtime and no backup: no offline notice until a hand-off finds none",
         %{room: room} do
      Application.put_env(:platform, :meeting_assistant_backup, :none)
      pieces = Readiness.pieces()
      assert pieces.assistant_runtime.state == :missing
      assert pieces.assistant_backup == %{state: :missing, reason: :no_backup}

      state = seed!(room, %{transcription: "on", stt_primary: "local"})
      assert %{tier: :down, reason: :no_backup} = state.assistant
      assert ServiceState.assistant_baseline?(state.assistant)
      assert notice_ids(state) == []
      assert ServiceNotice.mark_tier(state.assistant) == nil
      assert ServiceNotice.assistant_label(state.assistant) == nil

      # Someone asked the assistant and the hand-off found no backup: the
      # same tier and reason, reported. Now it is said.
      _ = drain_broadcasts()
      :ok = ServiceState.assistant(room.id, :down, :no_backup)
      asked = ServiceState.get(room.id)
      refute Map.has_key?(asked.assistant, :baseline)
      assert notice_ids(asked) == [:assistant_offline]
      assert ServiceNotice.mark_tier(asked.assistant) == :down
      assert [%{assistant: %{tier: :down}}] = drain_broadcasts()

      # Repeating it is not a transition.
      :ok = ServiceState.assistant(room.id, :down, :no_backup)
      assert drain_broadcasts() == []
    end

    test "an assistant runtime that exists and is not answering still reads offline",
         %{room: room} do
      user = human!(room)

      agent =
        Repo.get_by(Agent, slug: "meeting-assistant") ||
          %Agent{}
          |> Agent.changeset(%{slug: "meeting-assistant", name: "Assistant", status: "active"})
          |> Repo.insert!()

      # A voice runtime with no socket: set up, not answering.
      {:ok, _runtime, _token} =
        Platform.Federation.register_voice_runtime(user.id, agent, %{
          metadata: %{"client_info" => %{"features" => ["meeting_voice"]}}
        })

      Application.put_env(:platform, :meeting_assistant_backup, :none)
      Readiness.Cache.clear()
      runtime_piece = Readiness.pieces().assistant_runtime
      assert runtime_piece == %{state: :down, reason: :voice_runtime_offline}

      state = seed!(room, %{transcription: "on", stt_primary: "local"})
      assert %{tier: :down, reason: :no_backup} = state.assistant
      refute ServiceState.assistant_baseline?(state.assistant)
      assert notice_ids(state) == [:assistant_offline]
      assert ServiceNotice.mark_tier(state.assistant) == :down
    end
  end
end
