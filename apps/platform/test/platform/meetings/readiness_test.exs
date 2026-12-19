defmodule Platform.Meetings.ReadinessTest do
  @moduledoc """
  `Platform.Meetings.Readiness` (task 01a223a2 stage 1): each piece read as
  missing, down and ok; the 60 s cache; the active probe against `Req.Test`
  stubs, where a timeout is `:down` and never `:ok`; and the boot log, which
  carries codes only and never a secret's value.

  `async: false`: LiveKit settings, the render names and the probe's Req
  options are application env, and the cache is one node-wide ETS row.
  """

  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Meetings.Readiness
  alias Platform.Meetings.Readiness.Cache
  alias Platform.Repo

  @stub __MODULE__
  @livekit_secret "readiness-livekit-secret-9f8e7d6c5b4a"
  @stt_key "readiness-stt-key-1a2b3c4d5e6f"

  @app_keys [
    :livekit,
    :meetings_rendered,
    :meetings_readiness_req_options,
    :meetings_readiness_cache_ttl_ms,
    :meetings_transcriber_backup_supported,
    :meetings_intent_model,
    :meetings_intent_provider,
    :meetings_enabled
  ]
  @os_keys ~w(LIVEKIT_URL LIVEKIT_API_KEY LIVEKIT_API_SECRET STT_API_KEY OLLAMA_BASE_URL
              MEETINGS_TRANSCRIPTION MEETINGS_STT_PRIMARY MEETINGS_STT_BACKUP MEETINGS_TURN)

  setup do
    saved_app = Map.new(@app_keys, &{&1, Application.fetch_env(:platform, &1)})
    saved_os = Map.new(@os_keys, &{&1, System.get_env(&1)})
    Enum.each(@os_keys, &System.delete_env/1)
    Application.delete_env(:platform, :livekit)
    Application.delete_env(:platform, :meetings_intent_model)
    Application.delete_env(:platform, :meetings_intent_provider)
    Application.put_env(:platform, :meetings_rendered, %{})
    Application.put_env(:platform, :meetings_readiness_req_options, plug: {Req.Test, @stub})
    # The meetings switch on, so a complete call server reads ok; the
    # switched-off tests below flip it (task 01a28642 stage 3).
    Application.put_env(:platform, :meetings_enabled, true)
    Cache.clear()

    on_exit(fn ->
      Enum.each(saved_app, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)

      Enum.each(saved_os, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      Cache.clear()
    end)

    :ok
  end

  # ── Fixtures ────────────────────────────────────────────────────────────

  defp livekit! do
    Application.put_env(:platform, :livekit,
      api_key: "readiness-livekit-key",
      api_secret: @livekit_secret,
      url: "wss://livekit.readiness.test"
    )
  end

  defp rendered!(map), do: Application.put_env(:platform, :meetings_rendered, map)

  # The install's Burrow (`Platform.Agents.Burrow.get/0`: slug burrow on an
  # install-managed runtime), external, so its answerability is its
  # runtime's presence.
  defp install_burrow!(online?) do
    n = System.unique_integer([:positive])

    runtime =
      Repo.insert!(%Platform.Agents.AgentRuntime{
        owner_user_id: user!().id,
        status: "active",
        runtime_id: "rt-readiness-#{n}",
        display_name: "readiness-rt",
        managed_by: "install",
        harness: "codex"
      })

    if online? do
      Platform.Federation.RuntimePresence.track(runtime.runtime_id)
      on_exit(fn -> Platform.Federation.RuntimePresence.untrack(runtime.runtime_id) end)
    end

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "burrow",
        name: "Burrow",
        status: "active",
        runtime_type: "external",
        runtime_id: runtime.id
      })
      |> Repo.insert!()

    Repo.update!(Ecto.Changeset.change(runtime, agent_id: agent.id))
    agent
  end

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "readiness-#{n}@example.com",
      name: "Readiness #{n}",
      oidc_sub: "oidc-readiness-#{n}"
    })
  end

  # Every install has the `meeting-assistant` row since migration
  # 20261128210000_ensure_front_door_agent (task 01a2239d), so the test
  # database starts with it. Reuse that row; insert only when a test has
  # cleared it.
  defp seeded_assistant do
    Repo.one(from(a in Agent, where: a.slug == "meeting-assistant" and is_nil(a.workspace_id)))
  end

  # An install that predates the seeding migration: no row at all.
  defp clear_assistant! do
    Repo.update_all(from(a in Agent, where: a.slug == "meeting-assistant"),
      set: [slug: "meeting-assistant-gone-#{System.unique_integer([:positive])}"]
    )
  end

  defp assistant!(client_info) do
    agent =
      seeded_assistant() ||
        %Agent{}
        |> Agent.changeset(%{slug: "meeting-assistant", name: "Burrow", status: "active"})
        |> Repo.insert!()

    {:ok, _runtime, _token} =
      Federation.register_voice_runtime(user!().id, agent, %{
        metadata: %{"client_info" => client_info}
      })

    agent
  end

  defp intent_assignee! do
    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "readiness-intent-#{System.unique_integer([:positive])}",
        name: "Intent",
        status: "active",
        kind: "external",
        endpoint_kind: "openai_compat",
        base_url: "http://intent.readiness.test:11434",
        model: "intent-model"
      })
      |> Repo.insert!()

    {:ok, _} = Platform.Roles.set_override("meetings.intent_classify", agent.id)
    agent
  end

  defp stub(fun), do: Req.Test.stub(@stub, fun)

  # ── pieces/0 ────────────────────────────────────────────────────────────

  describe "pieces/0" do
    test "returns exactly the nine pieces, each a state and a code" do
      pieces = Readiness.pieces()
      assert Enum.sort(Map.keys(pieces)) == Enum.sort(Readiness.piece_names())
      assert length(Readiness.piece_names()) == 9

      for {_name, entry} <- pieces do
        assert entry.state in [:ok, :switched, :reduced, :down, :missing]
        assert is_atom(entry.reason)
      end
    end

    test "livekit: missing with nothing set, down with a withheld secret, ok with both keys" do
      assert %{state: :missing, reason: :livekit_not_rendered} = Readiness.pieces().livekit

      Application.put_env(:platform, :livekit,
        api_key: "k",
        api_secret: nil,
        url: "wss://x.test"
      )

      assert %{state: :down, reason: :livekit_keys_unset} = Readiness.pieces().livekit

      livekit!()
      assert %{state: :ok, reason: nil} = Readiness.pieces().livekit
    end

    test "livekit: a complete call server with the meetings switch off is down, switched off" do
      livekit!()
      Application.put_env(:platform, :meetings_enabled, false)

      assert Readiness.pieces().livekit == %{state: :down, reason: :meetings_switched_off}

      line = PlatformWeb.Components.Meetings.ServiceNotice.admin_line(Readiness.summary())
      assert line =~ "calls are set up but meetings are switched off on this install"
      refute line =~ "calls are not set up"
      refute line == "Meetings: all working"
    end

    test "livekit: a complete call server with the meetings switch on is ok" do
      livekit!()
      Application.put_env(:platform, :meetings_enabled, true)

      assert Readiness.pieces().livekit == %{state: :ok, reason: nil}
    end

    test "livekit: nothing set with the meetings switch off is still missing, not rendered" do
      Application.put_env(:platform, :meetings_enabled, false)

      assert Readiness.pieces().livekit == %{state: :missing, reason: :livekit_not_rendered}
    end

    test "media_reach follows livekit, then TURN" do
      assert %{state: :missing, reason: :no_media_server} = Readiness.pieces().media_reach

      livekit!()
      assert %{state: :reduced, reason: :turn_not_rendered} = Readiness.pieces().media_reach

      rendered!(%{turn: "off"})
      assert %{state: :reduced, reason: :turn_off} = Readiness.pieces().media_reach

      rendered!(%{turn: "on"})
      assert %{state: :ok} = Readiness.pieces().media_reach
    end

    test "transcription_primary: not rendered, pending key, owner off and ok" do
      assert %{state: :missing, reason: :stt_not_rendered} =
               Readiness.pieces().transcription_primary

      rendered!(%{transcription: "off", off_reason: "pending_key"})

      assert %{state: :missing, reason: :pending_key} =
               Readiness.pieces().transcription_primary

      rendered!(%{transcription: "off", off_reason: "something we never wrote"})

      assert %{state: :missing, reason: :transcription_off} =
               Readiness.pieces().transcription_primary

      rendered!(%{transcription: "off", off_reason: "disabled_by_owner"})

      assert %{state: :down, reason: :disabled_by_owner} =
               Readiness.pieces().transcription_primary

      rendered!(%{transcription: "on", stt_primary: "none"})

      assert %{state: :missing, reason: :stt_primary_none} =
               Readiness.pieces().transcription_primary

      rendered!(%{transcription: "on", stt_primary: "local"})
      assert %{state: :ok} = Readiness.pieces().transcription_primary
    end

    test "device mode (no server route) is reduced with its code, never off or ok" do
      for {reason, code} <- [
            {"stt_endpoint_required", :stt_endpoint_required},
            {"local_speech_tier_too_small", :local_speech_tier_too_small},
            {"local_speech_off", :local_speech_off},
            {"not a code we wrote", :no_server_transcription}
          ] do
        rendered!(%{transcription: "device", reduced_reason: reason, stt_primary: "none"})
        pieces = Readiness.pieces()
        assert %{state: :reduced, reason: ^code} = pieces.transcription_primary
        assert %{state: :missing, reason: :stt_backup_none} = pieces.transcription_backup
      end
    end

    test "a hosted primary whose key reference is absent never reads ok" do
      rendered!(%{transcription: "on", stt_primary: "hosted", stt_primary_key: "absent"})

      assert %{state: :missing, reason: :stt_key_source_missing} =
               Readiness.pieces().transcription_primary

      rendered!(%{transcription: "on", stt_primary: "hosted", stt_primary_key: "present"})
      assert %{state: :ok} = Readiness.pieces().transcription_primary
    end

    test "transcription_backup is missing until the transcriber can use it" do
      rendered!(%{transcription: "on", stt_primary: "hosted", stt_backup: "none"})

      assert %{state: :missing, reason: :stt_backup_none} =
               Readiness.pieces().transcription_backup

      rendered!(%{transcription: "on", stt_primary: "hosted", stt_backup: "local"})

      assert %{state: :missing, reason: :transcriber_backup_unsupported} =
               Readiness.pieces().transcription_backup

      Application.put_env(:platform, :meetings_transcriber_backup_supported, true)
      assert %{state: :ok} = Readiness.pieces().transcription_backup
    end

    test "the render names are read from the environment when not injected" do
      Application.delete_env(:platform, :meetings_rendered)
      System.put_env("MEETINGS_TRANSCRIPTION", "on")
      System.put_env("MEETINGS_STT_PRIMARY", "local")

      assert %{state: :ok} = Readiness.pieces().transcription_primary
    end

    test "device transcription is built; the assistant backup is missing until one exists" do
      saved = Application.fetch_env(:platform, :meeting_assistant_backup)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:platform, :meeting_assistant_backup, v)
          :error -> Application.delete_env(:platform, :meeting_assistant_backup)
        end
      end)

      assert %{state: :ok, reason: nil} = Readiness.pieces().transcription_device

      Application.put_env(:platform, :meeting_assistant_backup, :none)
      assert %{state: :missing, reason: :no_backup} = Readiness.pieces().assistant_backup

      Application.put_env(
        :platform,
        :meeting_assistant_backup,
        {:agent, %Platform.Agents.Agent{slug: "backup"}}
      )

      assert %{state: :ok} = Readiness.pieces().assistant_backup
    end

    test "assistant backup: no Burrow, an unanswerable Burrow, an answerable one" do
      saved = Application.fetch_env(:platform, :meeting_assistant_backup)

      on_exit(fn ->
        case saved do
          {:ok, v} -> Application.put_env(:platform, :meeting_assistant_backup, v)
          :error -> Application.delete_env(:platform, :meeting_assistant_backup)
        end
      end)

      Application.delete_env(:platform, :meeting_assistant_backup)

      # The front door is loaded but is never the meeting's backup.
      assert Code.ensure_loaded?(Platform.Meetings.VoiceFrontDoor)
      assert %{state: :missing, reason: :no_backup} = Readiness.pieces().assistant_backup

      burrow = install_burrow!(false)

      assert %{state: :missing, reason: :backup_not_answerable} =
               Readiness.pieces().assistant_backup

      runtime = Repo.get!(Platform.Agents.AgentRuntime, burrow.runtime_id)
      Platform.Federation.RuntimePresence.track(runtime.runtime_id)
      on_exit(fn -> Platform.Federation.RuntimePresence.untrack(runtime.runtime_id) end)

      assert %{state: :ok, reason: nil} = Readiness.pieces().assistant_backup
    end

    test "assistant runtime and spoken replies: seeded with no voice runtime, then offline" do
      # The row every install now has (task 01a2239d), bare: no runtime.
      assert %Agent{} = seeded_assistant()

      pieces = Readiness.pieces()
      assert %{state: :missing, reason: :voice_runtime_missing} = pieces.assistant_runtime
      assert pieces.spoken_replies == pieces.assistant_runtime

      assistant!(%{"features" => ["meeting_voice"]})

      pieces = Readiness.pieces()
      assert %{state: :down, reason: :voice_runtime_offline} = pieces.assistant_runtime
      assert %{state: :down, reason: :voice_runtime_offline} = pieces.spoken_replies
    end

    test "an install that predates the seeding migration reads assistant_not_seeded" do
      clear_assistant!()
      assert seeded_assistant() == nil

      pieces = Readiness.pieces()
      assert %{state: :missing, reason: :assistant_not_seeded} = pieces.assistant_runtime
      assert pieces.spoken_replies == pieces.assistant_runtime
    end

    test "assistant runtime and spoken replies are ok when the voice runtime is reachable" do
      assistant!(%{
        "features" => ["meeting_voice"],
        "livekit_agent_name" => "meeting-voice-agent"
      })

      pieces = Readiness.pieces()
      assert %{state: :ok} = pieces.assistant_runtime
      assert %{state: :ok} = pieces.spoken_replies
    end

    test "intent_model: no assignee, no model, then ok" do
      assert %{state: :missing, reason: :intent_no_assignee} = Readiness.pieces().intent_model

      native =
        %Agent{}
        |> Agent.changeset(%{slug: "readiness-native", name: "Native", status: "active"})
        |> Repo.insert!()

      {:ok, _} = Platform.Roles.set_override("meetings.intent_classify", native.id)

      assert %{state: :missing, reason: :intent_not_configured} =
               Readiness.pieces().intent_model

      intent_assignee!()
      assert %{state: :ok} = Readiness.pieces().intent_model
    end
  end

  # ── summary/0 and the cache ─────────────────────────────────────────────

  describe "summary/0" do
    test "the status is the worst piece; down outranks missing" do
      assert %{status: :missing} = Readiness.summary()

      Cache.clear()
      rendered!(%{transcription: "off", off_reason: "disabled_by_owner"})
      assert %{status: :down} = Readiness.summary()
    end

    test "is cached for the ttl, then recomputed" do
      first = Readiness.summary()
      assert first.pieces.livekit.state == :missing

      livekit!()
      assert Readiness.summary() == first, "a fresh summary inside the ttl is a missing cache"

      Application.put_env(:platform, :meetings_readiness_cache_ttl_ms, 0)
      assert Readiness.summary().pieces.livekit.state == :ok
    end

    test "public_view carries words only; detailed_view adds the codes" do
      summary = Readiness.summary()
      public = Readiness.public_view(summary)

      assert public.status == "missing"
      assert public.pieces["livekit"] == "missing"
      refute Jason.encode!(public) =~ "livekit_not_rendered"

      detailed = Readiness.detailed_view(summary)
      assert detailed.pieces["livekit"] == %{state: "missing", reason: "livekit_not_rendered"}
    end
  end

  # ── probe/0 ─────────────────────────────────────────────────────────────

  describe "probe/0" do
    setup do
      livekit!()
      rendered!(%{transcription: "on", stt_primary: "local", stt_backup: "none", turn: "on"})
      :ok
    end

    test "ok when LiveKit lists rooms and the speech server lists models" do
      test_pid = self()

      stub(fn conn ->
        send(test_pid, {:probe, conn.method, conn.host, conn.request_path})
        Req.Test.json(conn, %{"data" => []})
      end)

      probe = Readiness.probe()
      assert probe.pieces.livekit == %{state: :ok, reason: nil}
      assert probe.pieces.media_reach == %{state: :ok, reason: nil}
      assert probe.pieces.transcription_primary == %{state: :ok, reason: nil}

      assert_received {:probe, "POST", "livekit.readiness.test",
                       "/twirp/livekit.RoomService/ListRooms"}

      assert_received {:probe, "GET", "speaches", "/v1/models"}
      # The backup is "none": no endpoint, no call.
      refute_received {:probe, _, _, _}
    end

    test "ListRooms is signed with the install's key and a room-list grant only" do
      test_pid = self()

      stub(fn conn ->
        [auth] = Plug.Conn.get_req_header(conn, "authorization")
        send(test_pid, {:auth, conn.request_path, auth})
        Req.Test.json(conn, %{})
      end)

      Readiness.probe()
      assert_received {:auth, "/twirp/livekit.RoomService/ListRooms", "Bearer " <> jwt}
      [_h, payload, _s] = String.split(jwt, ".")
      claims = payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
      assert claims["iss"] == "readiness-livekit-key"
      assert claims["video"] == %{"roomList" => true}
    end

    test "a timeout is down, never ok" do
      stub(&Req.Test.transport_error(&1, :timeout))

      probe = Readiness.probe()
      assert probe.pieces.livekit == %{state: :down, reason: :livekit_unreachable}
      assert probe.pieces.media_reach == %{state: :down, reason: :no_media_server}

      assert probe.pieces.transcription_primary == %{
               state: :down,
               reason: :stt_endpoint_unreachable
             }

      assert probe.status == :down
    end

    test "rejected keys and a failing speech server are down with their codes" do
      stub(fn conn ->
        case conn.request_path do
          "/twirp/" <> _ -> conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{})
          _ -> conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{})
        end
      end)

      probe = Readiness.probe()
      assert probe.pieces.livekit == %{state: :down, reason: :livekit_keys_rejected}

      assert probe.pieces.transcription_primary == %{
               state: :down,
               reason: :stt_endpoint_error
             }
    end

    test "a hosted endpoint answering 401 without a key is reachable" do
      rendered!(%{
        transcription: "on",
        stt_primary: "hosted",
        stt_primary_base_url: "https://stt.readiness.test/v1",
        turn: "on"
      })

      stub(fn conn ->
        case conn.host do
          "stt.readiness.test" -> conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{})
          _ -> Req.Test.json(conn, %{})
        end
      end)

      assert Readiness.probe().pieces.transcription_primary == %{state: :ok, reason: nil}
    end

    test "a hosted endpoint with no base url is not probed and says so" do
      rendered!(%{transcription: "on", stt_primary: "hosted", turn: "on"})
      stub(&Req.Test.json(&1, %{}))

      assert Readiness.probe().pieces.transcription_primary == %{
               state: :ok,
               reason: :stt_not_probed
             }
    end

    test "a piece that is not set up is not probed" do
      Application.delete_env(:platform, :livekit)
      rendered!(%{})
      test_pid = self()

      stub(fn conn ->
        send(test_pid, :called)
        Req.Test.json(conn, %{})
      end)

      probe = Readiness.probe()
      assert probe.pieces.livekit.state == :missing
      assert probe.pieces.transcription_primary.state == :missing
      refute_received :called
    end
  end

  # ── Boot log ────────────────────────────────────────────────────────────

  describe "log_not_ok/1" do
    test "one line per non-ok piece, codes only, no secret value" do
      livekit!()
      System.put_env("STT_API_KEY", @stt_key)
      System.put_env("LIVEKIT_API_SECRET", @livekit_secret)
      rendered!(%{transcription: "on", stt_primary: "local", turn: "on"})
      stub(&Req.Test.transport_error(&1, :timeout))

      log =
        capture_log(fn ->
          Readiness.log_not_ok(Readiness.summary())
          Readiness.log_not_ok(Readiness.probe())
        end)

      assert log =~ "[meetings] transcription_backup missing stt_not_rendered"
      assert log =~ "[meetings] livekit down livekit_unreachable"
      refute log =~ "[meetings] livekit ok"
      refute log =~ @livekit_secret
      refute log =~ @stt_key
      refute log =~ "readiness-livekit-key"
      refute log =~ "livekit.readiness.test"
    end

    test "the cache's boot message logs the summary" do
      log =
        capture_log(fn ->
          send(Cache, :boot_log)
          :sys.get_state(Cache)
        end)

      assert log =~ "[meetings] livekit missing livekit_not_rendered"
    end
  end

  # Task 01a22918 stage 1: MEETINGS_STT_PRIMARY=relay reads the live route
  # from Platform.Hosting.GatewayRoute (cache only, no network).
  describe "relay rows" do
    alias Platform.Hosting.GatewayRoute

    setup do
      saved = Application.fetch_env(:platform, :meetings_stt_customer)
      Application.delete_env(:platform, :meetings_stt_customer)
      GatewayRoute.reset_cache()

      rendered!(%{
        transcription: "on",
        stt_primary: "relay",
        stt_backup: "none",
        turn: "off"
      })

      on_exit(fn ->
        case saved do
          {:ok, value} -> Application.put_env(:platform, :meetings_stt_customer, value)
          :error -> Application.delete_env(:platform, :meetings_stt_customer)
        end

        GatewayRoute.reset_cache()
      end)

      :ok
    end

    test "no route: reduced, no_stt_route (the device tier)" do
      assert Readiness.pieces().transcription_primary == %{state: :reduced, reason: :no_stt_route}
    end

    test "the gateway route: ok" do
      relay_gateway_on!()
      assert Readiness.pieces().transcription_primary == %{state: :ok, reason: nil}
    end

    test "the install's own key with credits off: ok" do
      Application.put_env(:platform, :meetings_stt_customer, %{
        base_url: "https://own.readiness.test/v1",
        api_key: @stt_key
      })

      assert Readiness.pieces().transcription_primary == %{state: :ok, reason: nil}
    end

    test "a standing gateway refusal: down with its code" do
      relay_gateway_on!()
      :ok = GatewayRoute.record_refusal(:monthly_cap_reached)

      assert Readiness.pieces().transcription_primary ==
               %{state: :down, reason: :monthly_cap_reached}

      detailed = Readiness.detailed_view(Readiness.summary())
      assert detailed.pieces["transcription_primary"].reason == "monthly_cap_reached"
      refute inspect(detailed) =~ "bgw_"
    end

    test "the relay has no transcriber-side backup" do
      assert Readiness.pieces().transcription_backup == %{
               state: :missing,
               reason: :stt_backup_none
             }
    end

    test "the probe does not call out for the relay" do
      relay_gateway_on!()
      Req.Test.stub(@stub, fn _conn -> flunk("the relay must not be probed") end)
      assert Readiness.probe().pieces.transcription_primary.state == :ok
    end
  end

  defp relay_gateway_on! do
    {:ok, _} =
      Platform.Hosting.GatewayRoute.apply_link(%{
        "agent_credits" => true,
        "gateway" => %{"base_url" => "https://gw.readiness.test/v1", "token" => "bgw_readiness-1"}
      })
  end
end
