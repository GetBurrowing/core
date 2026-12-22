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

    * M1 leave `metadata["usage"]` in place -> T1;
    * M2 do not revoke the relay key -> T1, T3;
    * M3 leave credits in `NativeAgents.connect/3` instead of in
      `Federation.provision_agent_runtime/3` -> T3;
    * M4 link the caller's agent, not the one that left credits -> T3;
    * M5 ask whether credits are available before leaving them -> T1;
    * M6 let `RelayKey.verify/1` skip the credits check -> T6;
    * M7 mint without the credits check -> T7;
    * M8 write a guard pause without the credits check -> T7;
    * M9 always `AgentHost.start_agent/1` after connecting -> T8;
    * M10 do not write the setting again when credits are chosen -> T4;
    * leave credits outside the connect's transaction -> T5.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.AgentUsageFixtures

  alias Platform.AgentHost
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.{Agent, AgentRuntime, Character, NativeAgents, NativeLogin, StartState}
  alias Platform.Hosting.AgentGuard
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo
  alias Platform.Vault
  alias Platform.WaitingMessageFixtures, as: Waiting

  @own_key "sk-ant-api03-" <> String.duplicate("a", 60)
  @anthropic_routes [
    {:post, "/api/agents/llm/v1/messages"},
    {:post, "/api/agents/llm/v1/messages/count_tokens"},
    {:get, "/api/agents/llm/v1/models"}
  ]
  @codex_route {:post, "/api/agents/llm/openai/v1/responses"}
  @routes @anthropic_routes ++ [@codex_route]

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a29eec")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    test_pid = self()

    Req.Test.stub(PlatformWeb.AgentLlmRelayController, fn conn ->
      send(test_pid, {:gateway_call, conn.request_path})

      Req.Test.json(conn, %{
        "type" => "message",
        "content" => [],
        "usage" => %{"input_tokens" => 2000, "output_tokens" => 1000}
      })
    end)

    :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
    credits_on!()
    %{admin: Platform.TenancyFixtures.root_admin!()}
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

    assert NativeLogin.put_api_key(admin.id, Repo.reload!(agent), @own_key) == :ok
    assert AgentHost.restart_agent(Repo.reload!(agent)) == :ok
    env = pushed_env("agent.restart", agent)
    refute Map.has_key?(env, "ANTHROPIC_BASE_URL")
    refute Map.has_key?(env, "ANTHROPIC_MODEL")
    assert env == %{"ANTHROPIC_API_KEY" => @own_key}
  end

  test "T2 the old relay key is refused after the switch", %{conn: conn, admin: admin} do
    agent = credits_character!(admin)
    old_key = start_and_stop!(agent)
    for route <- @anthropic_routes, do: assert(relay(route, old_key).status == 200)
    # The key is good here too; the route is for Codex agents only.
    assert relay(@codex_route, old_key).status == 403
    assert AgentGuard.window_spend(agent.id) > 0
    AgentGuard.clear(agent.id)

    credits_off!()
    connect_on_page(conn, admin, agent, "install")
    assert_refused_everywhere(old_key)

    credits_on!()
    assert_refused_everywhere(old_key)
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
    assert relay(hd(@routes), old_key).status == 200
  end

  test "T9 a Codex credits agent moved to own login drops credits", %{conn: conn, admin: admin} do
    agent = credits_character!(admin, "fake-gpt")
    old_key = start_and_stop!(agent)
    assert %{status: 200, gateway_calls: [_]} = relay(@codex_route, old_key)
    AgentGuard.clear(agent.id)

    credits_off!()
    connect_on_page(conn, admin, agent, "install")
    assert_off_credits(agent)
    assert pushed_env("agent.start", agent) == %{}

    assert NativeLogin.put_api_key(admin.id, Repo.reload!(agent), @own_key) == :ok
    assert NativeLogin.start_env(Repo.reload!(agent)) == %{"ANTHROPIC_API_KEY" => @own_key}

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

    assert %{status: 200, gateway_calls: [_one]} = relay(hd(@routes), new_key)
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
      assert pushed_env("agent.restart", agent) == %{"ANTHROPIC_API_KEY" => @own_key}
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

    :ok =
      Reconciler.agent_state(self(), %{
        "agent_id" => agent.id,
        "state" => "needs_login",
        "detail" => "login"
      })

    assert [notice] = Waiting.notices(space)
    assert notice.metadata["message_id"] == message.id

    assert notice.content ==
             "#{agent.name} couldn't reply to this message.\n" <>
               "#{agent.name}'s Claude login has expired."
  end

  # ── Counting agents left behind by releases before the fix ──────────

  # Read only, one number: agents still on credits that show a sign their owner
  # chose something else. An upper bound (an agent connected again on credits
  # on purpose counts too), and blind to a Claude plan sign-in, which core does
  # not record.
  @count_left_behind """
  SELECT count(*) FROM agents a WHERE a.status <> 'archived' AND a.metadata->'usage'->>'mode' = 'metered' AND (EXISTS (SELECT 1 FROM agent_runtimes r WHERE r.metadata->>'revoked_agent_id' = a.id::text) OR NOT EXISTS (SELECT 1 FROM agent_runtimes r WHERE r.id = a.runtime_id AND r.managed_by = 'install') OR EXISTS (SELECT 1 FROM agent_runtimes r WHERE r.id = a.runtime_id AND r.metadata ? 'endpoint') OR EXISTS (SELECT 1 FROM vault_credentials v WHERE v.scope_type = 'agent' AND v.scope_id = a.id AND v.slug IN ('anthropic-api-key','openai-compatible-endpoint-key')));
  """

  test "the release count finds each kind of agent left behind, and no healthy one",
       %{admin: admin} do
    # A healthy credits agent, and one that left credits.
    _healthy = credits_character!(admin)
    left = credits_character!(admin)
    {:ok, _} = Character.connect(left, %{id: admin.id}, :native)
    assert left_behind() == 0

    # Each as an older release leaves it: the setting still there.
    reconnected = credits_character!(admin)
    {:ok, _} = Character.connect(reconnected, %{id: admin.id}, :native)
    put_setting_back!(reconnected)
    assert left_behind() == 1

    federated = credits_character!(admin)
    runtime(federated) |> Ecto.Changeset.change(managed_by: nil) |> Repo.update!()
    assert left_behind() == 2

    endpoint = credits_character!(admin)

    runtime(endpoint)
    |> Ecto.Changeset.change(metadata: %{"endpoint" => %{"model" => "fake"}})
    |> Repo.update!()

    assert left_behind() == 3

    with_key = credits_character!(admin)
    own_key_in_vault!(with_key)
    assert left_behind() == 4

    with_key |> Repo.reload!() |> Ecto.Changeset.change(status: "archived") |> Repo.update!()
    assert left_behind() == 3
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp credits_on!, do: link_codex!()
  defp credits_off!, do: link!(%{agent_credits: false}, %{})

  defp credits_character!(admin, model \\ "fake-claude") do
    {:ok, %{agent: agent}} =
      Character.create(
        %{Character.new("scout") | n: "Wren #{System.unique_integer([:positive])}"},
        admin,
        way: {:native, :metered, model}
      )

    on_exit(fn -> AgentGuard.clear(agent.id) end)
    Repo.reload!(agent)
  end

  # Start it for real; the relay key its process holds.
  defp start!(agent) do
    :ok = AgentHost.start_agent(agent)
    env = pushed_env("agent.start", agent)
    key = env["ANTHROPIC_API_KEY"] || env["CODEX_RELAY_KEY"]
    works? = match?({:ok, _}, RelayKey.verify(key))
    assert works?, "the credits agent was started without a working relay key"
    key
  end

  # Stopped before it ever connected, which is when its page offers Connect.
  defp start_and_stop!(agent) do
    key = start!(agent)
    :ok = AgentHost.stop_agent(Repo.reload!(agent))
    report!(agent, "stopped")
    assert StartState.of(Repo.reload!(agent)) == :unconnected
    key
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

  defp report!(agent, state),
    do: :ok = Reconciler.agent_state(self(), %{"agent_id" => agent.id, "state" => state})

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

  defp pushed_env(event, %{id: id}) do
    receive do
      {:agent_host_push, ^event, %{"agent_id" => ^id, "env" => env}} -> env
    after
      3_000 -> flunk("no #{event} reached the agent host")
    end
  end

  # The names only on a failure, never a key.
  defp assert_off_credits(agent) do
    refute Map.has_key?(Repo.reload!(agent).metadata, "usage")
    refute relay_key_stored?(agent)
  end

  defp relay_key_stored?(agent),
    do: Enum.any?(Vault.list(scope: {:agent, agent.id}), &(&1.slug == RelayKey.slug()))

  defp own_key_in_vault!(agent) do
    {:ok, _} =
      Vault.put("anthropic-api-key", :api_key, @own_key,
        scope: {:agent, agent.id},
        provider: "anthropic",
        name: "Anthropic API key"
      )
  end

  defp assert_refused_everywhere(key) do
    for {_method, path} = route <- @routes do
      answer = relay(route, key)
      assert {path, answer.status} == {path, 401}
      assert answer.gateway_calls == []

      if route == @codex_route,
        do: assert(answer.body["error"]["code"] == "invalid_api_key"),
        else: assert(answer.body["error"]["message"] == "Invalid relay key.")
    end
  end

  # One call as an engine makes it, and the gateway calls it caused.
  defp relay({method, path}, key) do
    conn = put_req_header(build_conn(), "x-api-key", key)

    body = %{"model" => "any", "max_tokens" => 10, "messages" => [], "input" => []}

    conn =
      case method do
        :get ->
          get(conn, path)

        :post ->
          conn
          |> put_req_header("content-type", "application/json")
          |> post(path, Jason.encode!(body))
      end

    %{status: conn.status, body: decoded(conn.resp_body), gateway_calls: gateway_calls()}
  end

  defp decoded(body) do
    case Jason.decode(body) do
      {:ok, map} -> map
      _ -> body
    end
  end

  defp gateway_calls do
    receive do
      {:gateway_call, path} -> [path | gateway_calls()]
    after
      0 -> []
    end
  end

  defp runtime(agent),
    do: Repo.one!(from(r in AgentRuntime, where: r.agent_id == ^agent.id))

  defp put_setting_back!(agent) do
    row = Repo.reload!(agent)
    metadata = Map.put(row.metadata, "usage", agent.metadata["usage"])
    row |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  defp left_behind do
    %{rows: rows} = Repo.query!(@count_left_behind)
    [[count]] = rows
    count
  end
end
