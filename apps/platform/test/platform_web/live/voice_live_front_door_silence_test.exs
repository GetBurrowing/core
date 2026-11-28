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

    viewer = user!()
    agent = front_door!()
    {:ok, conn: init_test_session(conn, current_user_id: viewer.id), viewer: viewer, agent: agent}
  end

  test "a failed built-in reply shows at once instead of thinking for 60 s",
       %{conn: conn, viewer: viewer, agent: agent} do
    {:ok, view, _html} = live(conn, ~p"/voice")
    hook(view, "voice_native_ready", %{"available" => true, "locale" => "en-US"})
    assert assigns(view).on_device?
    assert assigns(view).partner.agent.id == agent.id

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
    assert has_element?(view, "#voice-declined", "Burrow couldn't reply to this message.")
    assert has_element?(view, "#listen-text", "Burrow couldn't reply to this message.")
    assert_push_event(view, "voice_native_stop_speaking", %{})
    refute has_element?(view, "#mic[disabled]")
  end

  # ── helpers ───────────────────────────────────────────────────────────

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
      oidc_sub: "oidc-voice-front-door-#{n}"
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
