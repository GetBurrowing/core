defmodule PlatformWeb.ControlCenter.LeaveCreditsLiveTest do
  @moduledoc """
  An agent connected on its owner's own login leaves agent credits (task
  01a29eec): the setting is gone, its relay key is revoked, and it starts
  without the relay. One that chooses credits keeps them.

  Everything goes through the agent's page where the page offers it. The agent
  host is this test process (`Reconciler.host_joined/2`), so every push to it
  lands in the mailbox. The gateway is a `Req.Test` stub that reports each
  call. All keys are fake.

  Mutants these name:

    * M1 leave `metadata["usage"]` in place -> T1, T2;
    * M2 do not revoke the relay key -> T1, T3;
    * M3 leave credits in `NativeAgents.connect/3` instead of in
      `Federation.provision_agent_runtime/3` -> T3;
    * M4 link the caller's agent, not the one that left credits -> T3, T5;
    * M5 ask whether credits are available before leaving them -> T1;
    * M6 let `RelayKey.verify/1` skip the credits check -> T6;
    * M7 mint without the credits check -> T7;
    * M8 write a guard pause without the credits check -> T7;
    * M9 always `AgentHost.start_agent/1` after connecting -> T8;
    * M10 do not write the setting again when credits are chosen -> T4;
    * leave credits outside the connect's transaction -> T5;
    * M11 save an own key without leaving credits -> T10, T18;
    * M12 leave credits before the key's shape is checked -> T11;
    * M13 start, not restart, after a sign-in -> T12;
    * M14 leave credits when a sign-in link is asked for -> T13;
    * M15 always restart after a sign-in -> T14;
    * M18 preselect a provider for a credits agent -> T17;
    * M19 the card asks whether a key is saved -> T19;
    * M20 `Burrow.ensure/2` keeps a running credits agent -> T17.

  M16 and M17 are in `Platform.Agents.LeaveCreditsTest`.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions
  import Platform.LeaveCreditsFixtures

  alias Platform.Access.Scope
  alias Platform.AgentHost
  alias Platform.AgentHost.FakeHost

  alias Platform.Agents.{
    Agent,
    AgentRuntime,
    Burrow,
    Character,
    NativeAgents,
    NativeLogin,
    StartState
  }

  alias Platform.Hosting.AgentGuard
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo
  alias Platform.WaitingMessageFixtures, as: Waiting
  alias PlatformWeb.ControlCenter.CharacterWays

  setup do
    leave_credits_setup()
  end

  # ── Leaving credits ─────────────────────────────────────────────────

  test "T1 own login through the Connect button drops credits", %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    _old_key = start_and_stop!(agent)
    credits_off!()

    assert connect_on_page(conn, admin, agent, "install") =~ "uses your subscription"

    assert_off_credits(agent)
    # Never signed in and no key yet, so there is nothing to start it on.
    assert pushed_env("agent.start", agent) == %{}

    assert NativeLogin.put_api_key(admin.id, Repo.reload!(agent), own_key()) == :ok
    assert AgentHost.restart_agent(Repo.reload!(agent)) == :ok
    env = pushed_env("agent.restart", agent)
    refute Map.has_key?(env, "ANTHROPIC_BASE_URL")
    refute Map.has_key?(env, "ANTHROPIC_MODEL")
    assert env == %{"ANTHROPIC_API_KEY" => own_key()}
  end

  test "T2 the old relay key is refused after the switch", %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    old_key = start_and_stop!(agent)
    for route <- anthropic_routes(), do: assert(relay(route, old_key).status == 200)
    # The key is good here too; the route is for Codex agents only.
    assert relay(codex_route(), old_key).status == 403
    assert AgentGuard.window_spend(agent.id) > 0
    AgentGuard.clear(agent.id)

    credits_off!()
    connect_on_page(conn, admin, agent, "install")
    assert_refused_everywhere(old_key)

    # Nor does it hold another one: any key it was started with counts.
    started_with = pushed_env("agent.start", agent)["ANTHROPIC_API_KEY"]

    credits_on!()
    for key <- [old_key, started_with], key, do: assert_refused_everywhere(key)
    assert AgentGuard.window_spend(agent.id) == 0
  end

  test "T3 connect an agent you run, then own login: gone after the first step",
       %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    old_key = start_and_stop!(agent)

    connect_on_page(conn, admin, agent, "federate")
    assert_off_credits(agent)
    assert_refused_everywhere(old_key)

    credits_off!()
    connect_on_page(conn, admin, agent, "install")
    assert_off_credits(agent)
    assert pushed_env("agent.start", agent) == %{}
  end

  test "T3 the connected agent handed back no longer has the setting", %{admin: admin} do
    for way <- [:federate, :native] do
      agent = credits_character!(admin)
      assert NativeLogin.metered?(agent)
      assert {:ok, %{agent: connected}} = Character.connect(agent, %{id: admin.id}, way)
      refute Map.has_key?(connected.metadata, "usage")
      assert connected.metadata["character"] == agent.metadata["character"]
    end
  end

  test "T5 a failed connect changes nothing", %{admin: admin} do
    agent = credits_character!(admin)
    old_key = start_and_stop!(agent)
    before = Repo.reload!(agent)

    # The locked row no longer validates, so linking it to the new runtime
    # fails, after credits were left.
    Repo.update_all(from(a in Agent, where: a.id == ^agent.id), set: [name: ""])

    for way <- [:native, :federate] do
      assert {:error, %Ecto.Changeset{data: %Agent{}, errors: [name: _]}} =
               Character.connect(before, %{id: admin.id}, way)
    end

    now = Repo.reload!(agent)
    assert now.metadata == before.metadata
    assert now.runtime_id == before.runtime_id
    assert relay(hd(routes()), old_key).status == 200
  end

  test "T9 a Codex credits agent moved to own login drops credits", %{conn: conn, admin: admin} do
    agent = credits_character!(admin, "fake-gpt")
    old_key = start_and_stop!(agent)
    assert %{status: 200, gateway_calls: [_]} = relay(codex_route(), old_key)
    AgentGuard.clear(agent.id)

    credits_off!()
    connect_on_page(conn, admin, agent, "install")
    assert_off_credits(agent)
    assert pushed_env("agent.start", agent) == %{}

    assert NativeLogin.put_api_key(admin.id, Repo.reload!(agent), own_key()) == :ok
    assert NativeLogin.start_env(Repo.reload!(agent)) == %{"ANTHROPIC_API_KEY" => own_key()}

    credits_on!()
    assert_refused_everywhere(old_key)
    assert AgentGuard.window_spend(agent.id) == 0
  end

  # ── Choosing credits ────────────────────────────────────────────────

  test "T4 a credits agent connected again on credits keeps credits",
       %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    old_key = start_and_stop!(agent)

    view = open_chooser(conn, admin, agent)
    view |> form("#character-connect-form", %{"way" => "metered"}) |> render_submit()
    _ = render_async(view)

    view
    |> form("#character-connect-model-form", %{"model" => "fake-claude"})
    |> render_submit()

    env = pushed_env("agent.start", agent)
    assert env["ANTHROPIC_MODEL"] == "fake-claude"
    assert String.ends_with?(env["ANTHROPIC_BASE_URL"], "/api/agents/llm")
    new_key = env["ANTHROPIC_API_KEY"]

    assert %{"mode" => "metered", "model" => "fake-claude"} =
             Repo.reload!(agent).metadata["usage"]

    assert %{status: 200, gateway_calls: [_one]} = relay(hd(routes()), new_key)
    assert AgentGuard.window_spend(agent.id) > 0
    assert_refused_everywhere(old_key)
  end

  # ── What must not bring credits back ────────────────────────────────

  test "T6 a leftover key cannot spend", %{admin: admin} do
    agent = credits_character!(admin)
    key = start_and_stop!(agent)
    row = Repo.reload!(agent)
    usage = Map.delete(row.metadata["usage"], "mode")

    row
    |> Ecto.Changeset.change(metadata: Map.put(row.metadata, "usage", usage))
    |> Repo.update!()

    assert is_binary(usage["key_id"])
    assert relay_key_stored?(agent)
    assert_refused_everywhere(key)
    assert AgentGuard.window_spend(agent.id) == 0

    # Leaving removes such a leftover too, though the agent was not on credits.
    assert {:ok, :not_on_credits, _} = NativeAgents.leave_credits(agent)
    assert_off_credits(agent)
  end

  test "T7 a mint or a guard trip after the switch does not bring credits back",
       %{admin: admin} do
    agent = credits_character!(admin)
    # Read before the switch, as a start or a relayed call under way holds it.
    before = Repo.reload!(agent)
    assert {:ok, :left, _} = NativeAgents.leave_credits(before)

    assert RelayKey.mint(before) == {:error, :not_on_credits}
    assert_off_credits(agent)

    assert AgentGuard.trip(before, "spend") == {:error, :not_on_credits}
    assert_off_credits(agent)

    assert AgentGuard.resume(admin, before) == {:error, :not_on_credits}
    assert_off_credits(agent)
  end

  # ── An agent whose process is still there ───────────────────────────

  for state <- [:crashed, :starting] do
    test "T8 connecting an agent that did not start replaces its process (#{state})",
         %{conn: conn, admin: admin} do
      agent = credits_character!(admin)
      _old_key = start!(agent)
      did_not_start!(agent, unquote(state))
      own_key_in_vault!(agent)
      credits_off!()

      connect_on_page(conn, admin, agent, "install", "?connect=1")
      assert pushed_env("agent.restart", agent) == %{"ANTHROPIC_API_KEY" => own_key()}
    end
  end

  test "a message left waiting by the switch gets the sign-in line", %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    old_key = start!(agent)
    did_not_start!(agent, :starting)
    {space, message} = Waiting.waiting_message!(Repo.reload!(agent))
    credits_off!()

    connect_on_page(conn, admin, agent, "install", "?connect=1")
    assert pushed_env("agent.restart", agent) == %{}
    # The old process may still call; its refusal tells nobody.
    assert_refused_everywhere(old_key)
    assert Waiting.notices(space) == []

    report!(agent, "needs_login", %{"detail" => "login"})

    assert [notice] = Waiting.notices(space)
    assert notice.metadata["message_id"] == message.id

    assert notice.content ==
             "#{agent.name} couldn't reply to this message.\n" <>
               "#{agent.name}'s Claude login has expired."
  end

  # ── The agent's own page ────────────────────────────────────────────

  test "T10 own key saved on the page of a running credits agent", %{conn: conn, admin: admin} do
    {agent, old_key} = running_credits_agent!(admin)

    view = agent_page(conn, admin, agent)
    assert save_key(view, own_key()) =~ "Saved the API key. Restarting #{agent.name}."

    assert_off_credits(agent)
    assert pushed_starts(agent) == [{"agent.restart", %{"ANTHROPIC_API_KEY" => own_key()}}]
    assert_refused_everywhere(old_key)
  end

  test "T11 a refused own key leaves credits alone", %{conn: conn, admin: admin} do
    {agent, key} = running_credits_agent!(admin)
    {codex, codex_key} = running_credits_agent!(admin, "fake-gpt")
    stranger = Platform.AgentUsageFixtures.user!("stranger")

    view = agent_page(conn, admin, agent)
    assert save_key(view, "not a key") =~ "That is not an Anthropic API key."
    assert NativeLogin.put_api_key(stranger.id, agent, own_key()) == {:error, :forbidden}
    assert NativeLogin.put_api_key(admin.id, codex, own_key()) == {:error, :unsupported_harness}

    assert_on_credits(agent, key)
    assert_on_credits(codex, codex_key)
    assert pushed_starts(agent) == []
  end

  test "T12 a Claude plan sign-in leaves credits and restarts with a clean environment",
       %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    old_key = start_and_stop!(agent)

    view = sign_in_page(conn, admin, agent)
    submit_code(view, FakeHost.claude_login_code())
    assert_eventually(fn -> has_element?(view, "#connect-ai-claude-connected") end, 3_000)

    assert_off_credits(agent)
    assert List.last(pushed_starts(agent)) == {"agent.restart", %{}}
    assert_refused_everywhere(old_key)
  end

  test "T13 opening the sign-in page, a bad code and a timeout keep credits",
       %{conn: conn, admin: admin} do
    put_env!(PlatformWeb.ConnectAiLive, claude_login_timeout_ms: 300)
    agent = credits_character!(admin)
    key = start_and_stop!(agent)

    view = sign_in_page(conn, admin, agent)
    assert_on_credits(agent, key)

    for {mode, code, reason} <- [
          {:ok, "not-the-code-" <> String.duplicate("x", 20), "bad_code"},
          {:no_subscription, FakeHost.claude_login_code(), "no_subscription"}
        ] do
      sign_in!(mode)
      submit_code(view, code)
      error = "#connect-ai-claude-error[data-reason=#{reason}]"
      assert_eventually(fn -> has_element?(view, error) end, 3_000)
      assert_on_credits(agent, key)
      assert_eventually(fn -> has_element?(view, "a#connect-ai-claude-open") end, 3_000)
    end

    sign_in!(:timeout)
    submit_code(view, FakeHost.claude_login_code())
    timeout = "#connect-ai-claude-error[data-reason=timeout]"
    assert_eventually(fn -> has_element?(view, timeout) end, 3_000)
    assert_on_credits(agent, key)

    sign_in!(:ok)
    assert AgentHost.claude_logout(admin, agent) == :ok
    assert_on_credits(agent, key)
    assert pushed_starts(agent) == []
  end

  test "T14 an own-login agent signs in again after its login expired",
       %{conn: conn, admin: admin} do
    {:ok, agent, runtime} = NativeAgents.create(admin.id, %{name: "Wren", harness: "claude_code"})
    {:ok, _} = NativeAgents.set_desired_state(runtime, "running")
    report!(agent, "needs_login", %{"detail" => "auth_error"})

    view = sign_in_page(conn, admin, agent)
    submit_code(view, FakeHost.claude_login_code())
    assert_eventually(fn -> has_element?(view, "#connect-ai-claude-connected") end, 3_000)

    assert_off_credits(agent)
    assert pushed_starts(agent) == []
  end

  test "T18 an agent that never connected: own key", %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    old_key = start_and_stop!(agent)

    view = agent_page(conn, admin, agent)
    assert save_key(view, own_key()) =~ "will use it the next time it starts."

    assert_off_credits(agent)
    assert pushed_starts(agent) == []
    assert_refused_everywhere(old_key)

    :ok = AgentHost.start_agent(Repo.reload!(agent))
    assert pushed_env("agent.start", agent) == %{"ANTHROPIC_API_KEY" => own_key()}
  end

  test "T18 an agent that never started: a Claude plan sign-in", %{conn: conn, admin: admin} do
    agent = credits_character!(admin)

    view = sign_in_page(conn, admin, agent)
    submit_code(view, FakeHost.claude_login_code())
    assert_eventually(fn -> has_element?(view, "#connect-ai-claude-connected") end, 3_000)

    assert_off_credits(agent)
    assert List.last(pushed_starts(agent)) == {"agent.restart", %{}}
  end

  for mode <- [:api_key, :operator] do
    test "T19 the card says credits exactly when the start environment is the credits one (#{mode})",
         %{conn: conn, admin: admin} do
      put_env!(:native_agent_login, unquote(mode))
      {agent, _key} = running_credits_agent!(admin)
      # An own key from before the credits changes neither.
      own_key_in_vault!(agent)

      for state <- ~w(running starting stopped) do
        report!(agent, state)
        text = card(conn, admin, agent)
        assert credits_env?(agent)
        assert text =~ "Claude login #{CharacterWays.credits_line(agent.name)}"

        for other <- ["is logged in", "Waiting for", "logs in", "No API key"],
            do: refute(text =~ other)
      end

      {:ok, :left, _} = NativeAgents.leave_credits(agent)

      for state <- ~w(running starting stopped) do
        report!(agent, state)
        refute credits_env?(agent)
        refute card(conn, admin, agent) =~ "credits"
      end
    end
  end

  test "T19 an own-login agent without a key never reads as on credits",
       %{conn: conn, admin: admin} do
    {:ok, agent, _} = NativeAgents.create(admin.id, %{name: "Wren", harness: "claude_code"})
    text = card(conn, admin, agent)
    assert text =~ "No API key saved. Wren will ask for a login when it starts."
    refute text =~ "credits"
  end

  # ── Connect your AI ─────────────────────────────────────────────────

  for {model, option} <- [
        {"fake-claude", "claude_subscription"},
        {"fake-claude", "codex"},
        {"fake-gpt", "codex"},
        {"fake-gpt", "claude_subscription"}
      ] do
    test "T17 opening Connect your AI changes nothing on a credits agent; choosing a provider does (#{model}, #{option})",
         %{conn: conn, admin: admin} do
      {agent, key} = running_credits_agent!(admin, unquote(model), "Burrow")
      assert agent.id == Burrow.get().id

      # Not running: the page offers the choices, none of them selected.
      report!(agent, "stopped")
      view = connect_ai_page(conn, admin)
      refute has_element?(view, "#connect-ai-options input[checked]")
      report!(agent, "crashed")
      report!(agent, "stopped")
      view |> element("#connect-ai-api-key-link") |> render_click()
      assert_on_credits(agent, key)
      assert pushed_starts(agent) == []

      view |> form("#connect-ai-options") |> render_change(%{"provider" => unquote(option)})
      assert_moved_to(agent, unquote(option), key)
    end

    test "T17 the same for a running credits agent (#{model}, #{option})",
         %{conn: conn, admin: admin} do
      {agent, key} = running_credits_agent!(admin, unquote(model), "Burrow")

      view = connect_ai_page(conn, admin)
      assert_on_credits(agent, key)
      assert pushed_starts(agent) == []

      # A page from before it ran still shows the choices.
      render_change(view, "select", %{"provider" => unquote(option)})
      assert_moved_to(agent, unquote(option), key)
    end
  end

  test "an own key saved on Connect your AI drops credits", %{conn: conn, admin: admin} do
    {agent, old_key} = running_credits_agent!(admin, "fake-gpt", "Burrow")
    report!(agent, "stopped")
    view = connect_ai_page(conn, admin)
    view |> element("#connect-ai-api-key-link") |> render_click()

    form = form(view, "#connect-ai-api-key-form", %{"api_key" => %{"value" => "not a key"}})
    render_submit(form)
    assert has_element?(view, "#connect-ai-api-key-error")
    assert_on_credits(agent, old_key)

    form = form(view, "#connect-ai-api-key-form", %{"api_key" => %{"value" => own_key()}})
    render_submit(form)
    assert_off_credits(agent)

    assert List.last(pushed_starts(agent)) ==
             {"agent.restart", %{"ANTHROPIC_API_KEY" => own_key()}}

    assert_refused_everywhere(old_key)
  end

  # ── Staying on credits ──────────────────────────────────────────────

  for model <- ["fake-claude", "fake-gpt"] do
    test "T20 a credits agent stopped, started, restarted and rejoined by its host keeps credits (#{model})",
         %{admin: admin} do
      {agent, _key} = running_credits_agent!(admin, unquote(model))

      :ok = AgentHost.stop_agent(agent)
      report!(agent, "stopped")
      assert_on_credits(agent, start!(agent))

      :ok = AgentHost.restart_agent(agent)
      assert_on_credits(agent, relay_key(pushed_env("agent.restart", agent)))

      host_rejoins!([agent])
      assert_on_credits(agent, relay_key(pushed_env("agent.start", agent)))
    end
  end

  test "T20 a credits agent that did not start keeps credits when it is retried",
       %{admin: admin} do
    agent = credits_character!(admin)
    _key = start!(agent)
    did_not_start!(agent, :crashed)

    assert StartState.retry(Scope.for_user(admin), Repo.reload!(agent)) == :ok
    assert_on_credits(agent, relay_key(pushed_env("agent.restart", agent)))
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp agent_page(conn, user, agent) do
    conn = init_test_session(conn, current_user_id: user.id)
    {:ok, view, _html} = live(conn, "/control/#{agent.slug}")
    view
  end

  defp save_key(view, value) do
    view |> form("#native-api-key-form", %{"api_key" => %{"value" => value}}) |> render_submit()
  end

  defp card(conn, user, agent) do
    conn
    |> agent_page(user, agent)
    |> element("#native-login-summary")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp credits_env?(agent),
    do: Map.has_key?(NativeLogin.start_env(Repo.reload!(agent)), "ANTHROPIC_BASE_URL")

  # The agent's sign-in page, once its link is there.
  defp sign_in_page(conn, user, agent) do
    conn = init_test_session(conn, current_user_id: user.id)
    {:ok, view, _html} = live(conn, "/control/#{agent.slug}/claude-login")
    assert_eventually(fn -> has_element?(view, "a#connect-ai-claude-open") end, 3_000)
    view
  end

  defp submit_code(view, code) do
    view |> element("a#connect-ai-claude-open") |> render_click()
    view |> form("#connect-ai-claude-form", %{"code" => code}) |> render_submit()
  end

  defp connect_ai_page(conn, user) do
    conn = init_test_session(conn, current_user_id: user.id)
    {:ok, view, _html} = live(conn, "/setup/connect-ai")
    view
  end

  defp assert_moved_to(agent, option, old_key) do
    assert_off_credits(agent)
    harness = if option == "codex", do: "codex", else: "claude_code"
    assert NativeAgents.get_managed_runtime(Repo.reload!(agent)).harness == harness
    assert [{"agent.restart", %{}}] = pushed_starts(agent)
    assert pushed_starts(agent) == []
    assert_refused_everywhere(old_key)
  end

  defp did_not_start!(agent, :crashed) do
    report!(agent, "crashed")
    assert StartState.of(Repo.reload!(agent)) == :startfail
  end

  # Still starting when the start limit passed.
  defp did_not_start!(agent, :starting) do
    long_ago =
      DateTime.add(DateTime.utc_now(), -StartState.start_limit_ms() - 60_000, :millisecond)

    Repo.update_all(from(r in AgentRuntime, where: r.agent_id == ^agent.id),
      set: [inserted_at: long_ago]
    )

    assert %{state: :starting} = AgentHost.status(agent)
    assert StartState.of(Repo.reload!(agent)) == :startfail
  end

  defp open_chooser(conn, user, agent, query \\ "") do
    conn = init_test_session(conn, current_user_id: user.id)
    {:ok, view, _html} = live(conn, "/control/#{agent.slug}#{query}")
    if query == "", do: view |> element("#character-connect-open") |> render_click()
    assert has_element?(view, "#character-connect-form")
    view
  end

  # Returns the chooser as it was when `way` was submitted.
  defp connect_on_page(conn, user, agent, way, query \\ "") do
    view = open_chooser(conn, user, agent, query)
    html = render(view)
    view |> form("#character-connect-form", %{"way" => way}) |> render_submit()

    case way do
      "install" -> assert_redirect(view, "/control/#{agent.slug}/claude-login")
      "federate" -> assert has_element?(view, "#character-connect-federate-runtime-id")
    end

    html
  end
end
