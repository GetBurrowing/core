defmodule PlatformWeb.VoiceLiveClientStateIntegrationTest do
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Repo
  alias PlatformWeb.SpaceTopics

  # Built-in agents answer only with model credentials present, and the
  # front door only while it has an agent to relay to; without both
  # `Chat.dm_agent_candidates/3` drops them (task 01a23353).
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    Platform.AgentCapabilityFixtures.put_credentials!(tmp_dir, :present)
    Platform.AgentCapabilityFixtures.ensure_presence!()
    Platform.AgentCapabilityFixtures.external_agent!()
    :ok
  end

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    viewer =
      Repo.insert!(%User{
        name: "Voice viewer",
        email: "client_state_#{n}@example.com",
        oidc_sub: "client-state-#{n}",
        preferences: %{Platform.Chat.AiDisclosure.preference_key() => "2026-01-01T00:00:00Z"}
      })

    from(a in Agent, where: a.slug == "meeting-assistant")
    |> Repo.update_all(set: [slug: "meeting-assistant-old-#{n}", status: "paused"])

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "meeting-assistant",
        name: "Burrow",
        status: "active",
        color: "orange"
      })
      |> Repo.insert!()

    {:ok, conn: init_test_session(conn, current_user_id: viewer.id), agent: agent}
  end

  test "native unavailable releases its hold and reconnect opens a fresh native path", %{
    conn: conn,
    agent: agent
  } do
    {:ok, view, _} = live(conn, ~p"/voice")
    hook(view, "voice_native_ready", %{"available" => true, "test_build" => true})
    space_id = assigns(view).native_conn.space_id
    assert assigns(view).native_conn.agent_id == agent.id
    assert SpaceTopics.held_by?(socket(view), space_id, :voice)
    assert text(view, "#voice-native-caption") == "On device"

    hook(view, "voice_native_mic", %{"state" => "held"})
    assert assigns(view).mic_state == :listening
    hook(view, "voice_native_ready", %{"available" => false, "reason" => "assets_missing"})
    refute assigns(view).on_device?
    assert assigns(view).native_conn == nil
    assert assigns(view).native_replies == %{}
    assert assigns(view).native_voices == []
    refute SpaceTopics.held_by?(socket(view), space_id, :voice)
    refute has_element?(view, "#voice-native-caption")

    hook(view, "voice_native_ready", %{"available" => true, "route" => "Car"})
    assert assigns(view).native_conn.space_id == space_id
    assert SpaceTopics.held_by?(socket(view), space_id, :voice)
    assert assigns(view).native_route == "Car"
    assert assigns(view).on_device_caption == nil
    assert assigns(view).session == nil
  end

  test "desktop progress survives repeated probes and permission recovery clears the notice", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/voice")
    down = %{"available" => false, "host" => "macos", "reason" => "assets_missing"}
    hook(view, "voice_native_ready", Map.put(down, "initial", true))
    hook(view, "voice_desktop_progress", %{"percent" => 42})
    hook(view, "voice_native_ready", down)
    assert assigns(view).desktop_percent == 42
    assert assigns(view).desktop_live == "polite"
    assert text(view, "#voice-desktop-notice-text") == "Getting speech ready on this Mac…"
    assert text(view, "[data-role=voice-desktop-notice-percent]") == "42%"

    hook(view, "voice_desktop_progress", %{"percent" => 500})
    assert assigns(view).desktop_percent == 100
    hook(view, "voice_desktop_progress", %{"percent" => "private device name"})
    assert assigns(view).desktop_percent == 100
    hook(view, "voice_native_permission", %{"mic" => "denied"})
    assert assigns(view).desktop_percent == nil
    assert assigns(view).desktop_live == "assertive"

    assert text(view, "#voice-desktop-notice-text") ==
             "Burrow can't use the microphone. You can still type to Burrow."

    hook(view, "voice_native_permission", %{"mic" => "granted"})
    assert assigns(view).desktop_notice == nil
    assert text(view, "#voice-desktop-notice-text") == ""
    refute has_element?(view, "#voice-permission")
    hook(view, "voice_start", %{})
    assert_reply(view, %{ok: false})
    assert assigns(view).session == nil
  end

  test "Android fallback follows pick and reselect and announces readiness once per voice", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/voice")
    hook(view, "voice_native_ready", %{"available" => true})

    hook(view, "voice_native_voices", %{
      "voices" => [
        %{"id" => "pocket-tts:alba", "name" => "Pocket TTS (Alba)", "quality" => "neural"},
        %{"id" => "system", "name" => "System", "quality" => "default"}
      ],
      "selected" => "pocket-tts:alba"
    })

    fallback = %{
      "chosen" => "pocket-tts:alba",
      "speaking" => "system",
      "reason" => "model_not_ready"
    }

    hook(view, "voice_native_speaking_voice", fallback)
    notice = "Spoken replies are using the system voice until Pocket TTS (Alba) is ready."
    assert assigns(view).service_notice == notice
    assert text(view, "[data-role=voice-service-notice]") == notice
    hook(view, "voice_native_pick_voice", %{"voice" => "system"})
    assert_push_event(view, "voice_native_voice", %{id: "system"})
    assert assigns(view).service_notice == nil
    hook(view, "voice_native_pick_voice", %{"voice" => "pocket-tts:alba"})
    assert_push_event(view, "voice_native_voice", %{id: "pocket-tts:alba"})
    assert assigns(view).service_notice == notice

    hook(view, "voice_native_speaking_voice", %{
      "chosen" => "pocket-tts:alba",
      "speaking" => "pocket-tts:alba"
    })

    assert assigns(view).service_notice == nil
    assert assigns(view).native_announce == "Pocket TTS (Alba) is ready."
    assert assigns(view).native_ready_announced == MapSet.new(["pocket-tts:alba"])
    hook(view, "voice_native_speaking_voice", fallback)
    hook(view, "voice_native_speaking_voice", %{"chosen" => "pocket-tts:alba"})
    assert assigns(view).native_ready_announced == MapSet.new(["pocket-tts:alba"])
    assert assigns(view).native_announce == "Pocket TTS (Alba) is ready."
    hook(view, "voice_native_pick_voice", %{"voice" => "absent"})
    assert assigns(view).native_voice == "pocket-tts:alba"
    refute_push_event(view, "voice_native_voice", %{id: "absent"})
  end

  test "off-path and malformed events cannot inject private captions or change protected state",
       %{
         conn: conn
       } do
    {:ok, view, _} = live(conn, ~p"/voice")
    before = Map.take(assigns(view), [:mic_state, :native_voices, :native_voice, :native_route])

    for {event, params} <- [
          {"voice_native_mic", %{"state" => "held"}},
          {"voice_native_route", %{"label" => "Private car name"}},
          {"voice_native_permission", %{"mic" => "denied"}},
          {"voice_native_voices", %{"voices" => []}},
          {"voice_desktop_progress", %{"percent" => 80}}
        ] do
      hook(view, event, params)
    end

    assert Map.take(assigns(view), Map.keys(before)) == before
    hook(view, "voice_native_ready", %{"available" => true, "test_build" => true})
    hook(view, "voice_native_route", %{"label" => "Private car name"})
    assert text(view, "#voice-native-caption") == "On device"
    protected = Map.take(assigns(view), [:mic_state, :native_voices, :native_voice, :speaking_id])

    for {event, params} <- [
          {"voice_native_mic", %{"state" => "unknown"}},
          {"voice_native_speaking", %{"id" => 42, "state" => "started"}},
          {"voice_native_voices", %{"voices" => "not a list"}},
          {"voice_native_model", %{"state" => "not a model state"}},
          {"voice_native_pick_voice", %{"voice" => "missing"}}
        ] do
      hook(view, event, params)
    end

    assert Map.take(assigns(view), Map.keys(protected)) == protected
    refute has_element?(view, "#voice-screen", "Private car name")
    hook(view, "voice_native_ready", %{"available" => true, "test_build" => false})
    hook(view, "voice_native_route", %{"label" => "Bluetooth"})
    assert assigns(view).native_route == "Bluetooth"
    refute has_element?(view, "#voice-native-caption")
  end

  test "speaking completion for an old id cannot clear the active reply", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/voice")
    hook(view, "voice_native_ready", %{"available" => true})
    hook(view, "voice_native_speaking", %{"id" => "current", "state" => "started"})
    hook(view, "voice_native_speaking", %{"id" => "old", "state" => "finished"})
    hook(view, "voice_native_speaking", %{"id" => "old", "state" => "stopped"})
    assert assigns(view).speaking_id == "current"
    assert assigns(view).native_replies == %{}
    hook(view, "voice_native_speaking", %{"id" => "current", "state" => "finished"})
    assert assigns(view).speaking_id == nil
  end

  defp hook(view, event, params), do: view |> element("#voice-area") |> render_hook(event, params)
  defp socket(view), do: :sys.get_state(view.pid).socket
  defp assigns(view), do: socket(view).assigns

  defp text(view, selector),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.text()
      |> String.trim()
end
