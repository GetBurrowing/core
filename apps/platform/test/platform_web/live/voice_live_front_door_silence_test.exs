defmodule PlatformWeb.VoiceLiveFrontDoorSilenceTest do
  @moduledoc """
  The silent default (task 01a2239d stage 1), reproduced as the iPhone hits
  it: the Voice tab on the on-device path, the default partner kept (the
  built-in `meeting-assistant`), and a fresh install with no provider
  credentials for QuickAgent.

  The turn is a plain DM message, routed `:directed` to
  `Platform.Chat.AgentResponder`, which falls through to the built-in
  dispatch, calls QuickAgent and fails. `ReplyFailure.notify/2` posts its
  notice as the space's system participant. Before the fix the tab ignored
  that notice and sat on "thinking" until the 60 s answer timer, then read
  "Didn't get an answer.". Now the notice is the turn's answer: the tab
  shows its line at once, the phone stops speaking and the mic stays usable.

  `AttentionRouter` is not started in tests, so the test calls
  `AgentResponder.respond/1` with the signal the router builds for a DM.

  Since stage 2 the front door itself never reaches QuickAgent (it routes,
  `Platform.Meetings.VoiceFrontDoor`), so the repro now picks another
  built-in agent: the same fall-through and the same notice, for any
  partner.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.AgentResponder
  alias Platform.Chat.Message
  alias Platform.Chat.ReplyFailure
  alias Platform.Repo

  defmodule FailingProvider do
    def chat(_credentials, _messages, _opts), do: {:error, :missing_access_token}
  end

  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: tmp_dir} do
    keys = [
      :quick_agent_provider_module,
      :codex_auth_file,
      :agent_workspace_path,
      :chat_agent_module,
      :voice_native_answer_timeout_ms
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:platform, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    # A token file so QuickAgent reaches the provider, which then refuses:
    # the same outcome as the fresh install's missing file, one step later.
    auth = Path.join(tmp_dir, "auth.json")
    File.write!(auth, Jason.encode!(%{"tokens" => %{"access_token" => "test-only"}}))
    Application.put_env(:platform, :codex_auth_file, auth)
    Application.put_env(:platform, :agent_workspace_path, tmp_dir)
    Application.put_env(:platform, :quick_agent_provider_module, FailingProvider)
    Application.delete_env(:platform, :chat_agent_module)

    # The front door answers by relaying (task 01a23353): it can talk only
    # while another agent can answer, so every test here has one, an
    # external agent with a live runtime (independent of the credentials).
    Platform.AgentCapabilityFixtures.ensure_presence!()
    Platform.AgentCapabilityFixtures.external_agent!()

    viewer = user!()
    agent = front_door!()
    {:ok, conn: init_test_session(conn, current_user_id: viewer.id), viewer: viewer, agent: agent}
  end

  test "a failed built-in reply shows at once instead of thinking for 60 s",
       %{conn: conn, viewer: viewer} do
    agent = agent!("ada-#{System.unique_integer([:positive])}", "Ada")
    view = ready!(conn)
    view |> element("#partner-opt-#{agent.id}") |> render_click()
    assert assigns(view).partner.agent.id == agent.id
    refute has_element?(view, "#mic[disabled]")

    hook(view, "voice_native_turn", %{"text" => "what is on today", "client_turn_id" => "fd-1"})
    assert_reply(view, %{ok: true, message_id: message_id})
    assert has_element?(view, "#voice-thinking")

    conn_state = assigns(view).native_conn

    assert {:error, _reason} =
             AgentResponder.respond(%{
               reason: :directed,
               participant_id: conn_state.agent_participant_id,
               message_id: message_id,
               space_id: conn_state.space_id
             })

    # The notice exists, from the system participant, naming this agent.
    [notice] =
      viewer
      |> dm_rows(agent)
      |> Enum.filter(&ReplyFailure.notice?/1)

    assert notice.metadata["agent_id"] == agent.id
    assert notice.metadata["message_id"] == message_id
    refute notice.participant_id == conn_state.agent_participant_id

    # The tab took it as the answer: no thinking, no 60 s wait.
    _ = render(view)
    refute has_element?(view, "#voice-thinking")
    refute has_element?(view, "#voice-failed")
    assert assigns(view).mic_state == :declined
    assert assigns(view).answer_ref == nil
    assert has_element?(view, "#voice-declined", "Ada couldn't reply to this message.")
    assert has_element?(view, "#listen-text", "Ada couldn't reply to this message.")
    assert_push_event(view, "voice_native_stop_speaking", %{})
    refute has_element?(view, "#mic[disabled]")
  end

  # Stage 6 (review finding 2): the per-agent notice window must not leave a
  # second person's Voice turn waiting 60 s.
  test "two people failing the same agent a second apart both see it at once",
       %{conn: conn} do
    agent = agent!("ada-#{System.unique_integer([:positive])}", "Ada")
    second = Phoenix.ConnTest.build_conn() |> init_test_session(current_user_id: user!().id)

    for {c, n} <- [{conn, 1}, {second, 2}] do
      if n == 2, do: Process.sleep(1_000)
      view = ready!(c)
      view |> element("#partner-opt-#{agent.id}") |> render_click()

      hook(view, "voice_native_turn", %{
        "text" => "what is on today",
        "client_turn_id" => "two-#{n}"
      })

      assert_reply(view, %{ok: true, message_id: message_id})
      conn_state = assigns(view).native_conn
      started = System.monotonic_time(:millisecond)

      assert {:error, _} =
               AgentResponder.respond(%{
                 reason: :directed,
                 participant_id: conn_state.agent_participant_id,
                 message_id: message_id,
                 space_id: conn_state.space_id
               })

      _ = render(view)
      assert assigns(view).mic_state == :declined, "person #{n} was left thinking"
      assert System.monotonic_time(:millisecond) - started < 2_000
      assert has_element?(view, "#voice-declined", "Ada couldn't reply to this message.")
    end
  end

  test "a notice for another agent, or one that lands after the turn ended, changes nothing",
       %{conn: conn, agent: agent} do
    view = ready!(conn)
    hook(view, "voice_native_turn", %{"text" => "hello", "client_turn_id" => "fd-2"})
    assert_reply(view, %{ok: true, message_id: message_id})
    conn_state = assigns(view).native_conn

    {:ok, _} = notice(conn_state.space_id, Ecto.UUID.generate(), message_id)
    _ = render(view)
    assert assigns(view).mic_state == :thinking
    assert has_element?(view, "#voice-thinking")

    # The user presses the mic again before any notice: a late one leaves
    # the new turn alone.
    hook(view, "voice_native_mic", %{"state" => "held"})
    assert assigns(view).mic_state == :listening
    {:ok, _} = notice(conn_state.space_id, agent.id, message_id)
    _ = render(view)
    assert assigns(view).mic_state == :listening
    refute has_element?(view, "#voice-declined")
  end

  test "after a declined turn the mic works and the next turn thinks again",
       %{conn: conn, agent: agent} do
    view = ready!(conn)
    hook(view, "voice_native_turn", %{"text" => "hello", "client_turn_id" => "fd-3"})
    assert_reply(view, %{ok: true, message_id: message_id})
    {:ok, _} = notice(assigns(view).native_conn.space_id, agent.id, message_id)
    _ = render(view)
    assert assigns(view).mic_state == :declined
    refute has_element?(view, "#mic[disabled]")

    hook(view, "voice_native_turn", %{"text" => "again", "client_turn_id" => "fd-4"})
    assert_reply(view, %{ok: true})
    assert assigns(view).mic_state == :thinking
    assert has_element?(view, "#voice-thinking")
    refute has_element?(view, "#voice-declined")
  end

  # ── the answerable? gate on the device ─────────────────────────────────

  test "on the device a built-in agent with no credentials can't talk before the user speaks",
       %{conn: conn, agent: front_door, tmp_dir: tmp_dir} do
    Application.put_env(:platform, :codex_auth_file, Path.join(tmp_dir, "absent.json"))
    other = agent!("helper-#{System.unique_integer([:positive])}", "Helper")

    view = ready!(conn)

    # Since task 01a23353 an agent that can never answer (a built-in agent
    # with no credentials) is not offered at all, so it cannot be picked.
    refute has_element?(view, "#partner-opt-#{other.id}")

    # The front door stays answerable: it relays to the live external agent.
    assert assigns(view).partner.agent.id == front_door.id
    refute has_element?(view, "#mic[disabled]")
  end

  # Since task 01a23353 stage 5 an external agent with no runtime has never
  # connected (`:not_connected`), so it is not offered at all; one whose
  # runtime connected before and dropped is V4.
  test "on the device an external agent whose runtime is offline can't talk", %{conn: conn} do
    never = Platform.AgentCapabilityFixtures.external_agent!(online: false, never_connected: true)
    other = Platform.AgentCapabilityFixtures.external_agent!(name: "Remote", online: false)
    view = ready!(conn)
    refute has_element?(view, "#partner-opt-#{never.id}")

    view |> element("#partner-opt-#{other.id}") |> render_click()

    # Since task 01a23353 stage 4 this is V4: its own copy and an
    # aria-disabled mic, not the red "can't talk right now." line.
    assert has_element?(
             view,
             "[data-role=voice-state-heading]",
             "Remote isn't reachable right now"
           )

    assert has_element?(view, ~s(#mic[aria-disabled="true"]))
    refute has_element?(view, "#listen-text")
  end

  test "off the device the LiveKit reachability is unchanged", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/voice")
    # The front door here has no voice runtime, so off the device it is V4
    # with an aria-disabled mic (task 01a23353 stage 5); on the device it
    # answers text, so V0 with a live mic.
    assert has_element?(view, ~s(#mic[aria-disabled="true"]))
    hook(view, "voice_native_ready", %{"available" => true})
    refute has_element?(view, "#mic[disabled]")
    refute has_element?(view, ~s(#mic[aria-disabled="true"]))
    hook(view, "voice_native_ready", %{"available" => false, "reason" => "assets_missing"})
    assert has_element?(view, ~s(#mic[aria-disabled="true"]))
  end

  # ── helpers ───────────────────────────────────────────────────────────

  defp ready!(conn) do
    {:ok, view, _html} = live(conn, ~p"/voice")
    hook(view, "voice_native_ready", %{"available" => true, "locale" => "en-US"})
    assert assigns(view).on_device?
    view
  end

  defp notice(space_id, agent_id, message_id) do
    {:ok, system} = Platform.Orchestration.ExecutionSpace.ensure_system_participant(space_id)

    Chat.post_message(%{
      space_id: space_id,
      participant_id: system.id,
      content_type: "system",
      content:
        "Burrow couldn't reply to this message.\nSomething went wrong before Burrow could reply.",
      metadata: %{
        "kind" => "reply_failure",
        "agent_id" => agent_id,
        "message_id" => message_id,
        "cause" => "unknown"
      }
    })
  end

  defp agent!(slug, name) do
    %Agent{}
    |> Agent.changeset(%{slug: slug, name: name, status: "active", color: "orange"})
    |> Repo.insert!()
  end

  defp hook(view, event, params), do: view |> element("#voice-area") |> render_hook(event, params)

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp dm_rows(user, agent) do
    {:ok, dm} = Chat.find_or_create_dm(user.id, "agent", agent.id)
    from(m in Message, where: m.space_id == ^dm.id, order_by: [asc: m.id]) |> Repo.all()
  end

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      name: "Voice viewer #{n}",
      email: "voice_front_door_#{n}@example.com",
      oidc_sub: "oidc-voice-front-door-#{n}",
      # Past the AI disclosure (task 01a1934d): this file is not about it.
      preferences: %{Platform.Chat.AiDisclosure.preference_key() => "2026-01-01T00:00:00Z"}
    })
  end

  # The default partner as a fresh install has it: built-in, no runtime.
  defp front_door! do
    from(a in Agent, where: a.slug == "meeting-assistant")
    |> Repo.update_all(
      set: [slug: "meeting-assistant-old-#{System.unique_integer([:positive])}", status: "paused"]
    )

    %Agent{}
    |> Agent.changeset(%{
      slug: "meeting-assistant",
      name: "Burrow",
      status: "active",
      color: "orange"
    })
    |> Repo.insert!()
  end
end
