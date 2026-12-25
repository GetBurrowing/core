defmodule Platform.Agents.NativeLoginTest do
  @moduledoc """
  A native agent's login (task 01a10322 stage 6): an Anthropic API key in
  the Vault, scoped to the agent, delivered only in that agent's
  `agent.start`, and the login state the detail pane shows.

  The host is a real `PlatformWeb.AgentHostSocket` connection joined from the
  test, so the key is asserted in the push the daemon would receive.

  Mutants these name:

    * drop the `can_manage?/2` check in `NativeLogin.put_api_key/3` → "a
      non-manager cannot save a key" goes red (a Vault row appears);
    * make `start_env/1` read the key at `{:platform, nil}` or by slug alone →
      "the key reaches only its own agent's start" goes red;
    * return `%{}` from `start_env/1` → the positive control in the same test
      goes red;
    * accept any string in `api_key_shape/1` → the login-code case goes red;
    * let `start_env/1` return the saved key in operator mode → "operator
      mode carries no API key" goes red (task 01a17b10 stage 1);
    * default `login_mode/0` to `:operator` → "the default is api_key" goes
      red;
    * put the held bgw_ (or the Vault's ANTHROPIC_API_KEY) into `start_env/1`
      for a metered agent → "metered start_env never carries a gateway token
      or key" goes red (task 01a22e24 stage 3; compared by sha256 prefix and
      by containment, never printed).
  """
  use PlatformWeb.ChannelCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Accounts.User
  alias Platform.Agents.{NativeAgents, NativeLogin}
  alias Platform.Repo
  alias Platform.Vault

  @token "agent-host-token-01a10322-s6-login"
  @key "sk-ant-api03-" <> String.duplicate("k", 60) <> "OWNKEY01a10322s6tail"

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, @token)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    %{owner: user!("owner"), stranger: user!("stranger")}
  end

  defp user!(label) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "native-login-#{label}-#{n}@example.com",
      name: "Native login #{label} #{n}",
      oidc_sub: "oidc-native-login-#{label}-#{n}"
    })
  end

  defp native!(owner, name) do
    {:ok, agent, runtime} = NativeAgents.create(owner.id, %{name: name, harness: "claude_code"})
    {agent, runtime}
  end

  defp join_host! do
    {:ok, socket} =
      connect(PlatformWeb.AgentHostSocket, %{},
        connect_info: %{x_headers: [{"x-agent-host-token", @token}]}
      )

    {:ok, _reply, channel} = subscribe_and_join(socket, "agent_host:control", %{})
    channel
  end

  describe "storing the key" do
    test "the owner's key is stored encrypted, scoped to the agent", %{owner: owner} do
      {agent, _} = native!(owner, "Ada")
      refute NativeLogin.api_key_set?(agent)

      assert :ok = NativeLogin.put_api_key(owner.id, agent, "  " <> @key <> "\n")
      assert NativeLogin.api_key_set?(agent)

      [cred] = Vault.list(scope: {:agent, agent.id})
      assert cred.slug == "anthropic-api-key"
      assert cred.scope_type == "agent"
      assert cred.provider == "anthropic"
      # Metadata only: no value in the listing.
      refute inspect(cred) =~ @key

      # The agent reads its own key; another agent cannot.
      {other, _} = native!(owner, "Bea")

      assert {:ok, @key} =
               Vault.get("anthropic-api-key",
                 scope: {:agent, agent.id},
                 accessor: {:agent, agent.id}
               )

      assert {:error, :access_denied} =
               Vault.get("anthropic-api-key",
                 scope: {:agent, agent.id},
                 accessor: {:agent, other.id}
               )
    end

    test "saving again replaces the key; one row per agent", %{owner: owner} do
      {agent, _} = native!(owner, "Cy")
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      second = "sk-ant-api03-" <> String.duplicate("z", 60) <> "SECONDKEY01a10322s6t"
      :ok = NativeLogin.put_api_key(owner.id, agent, second)

      assert [_one] = Vault.list(scope: {:agent, agent.id})
      assert %{"ANTHROPIC_API_KEY" => ^second} = NativeLogin.start_env(agent)
    end

    test "a non-manager cannot save a key (positive control: the owner can)", %{
      owner: owner,
      stranger: stranger
    } do
      {agent, _} = native!(owner, "Dee")

      assert {:error, :forbidden} = NativeLogin.put_api_key(stranger.id, agent, @key)
      assert {:error, :forbidden} = NativeLogin.put_api_key(nil, agent, @key)
      assert Vault.list(scope: {:agent, agent.id}) == []

      assert :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      assert NativeLogin.api_key_set?(agent)

      assert {:error, :forbidden} = NativeLogin.remove_api_key(stranger.id, agent)
      assert NativeLogin.api_key_set?(agent)
    end

    test "only an Anthropic API key is accepted: never a login code", %{owner: owner} do
      {agent, _} = native!(owner, "Eve")

      for bad <- [
            # The shape of the code claude.ai shows after a subscription login.
            "AbCdEf0123456789AbCdEf0123456789#AbCdEf0123456789AbCdEf0123",
            "sk-ant-short",
            "sk-ant-api03-has a space in it 0123456789",
            "sk-proj-" <> String.duplicate("a", 40),
            "",
            nil,
            123
          ] do
        assert {:error, :invalid_api_key} = NativeLogin.put_api_key(owner.id, agent, bad),
               "accepted #{inspect(bad)}"
      end

      assert Vault.list(scope: {:agent, agent.id}) == []
    end

    test "a federated (not install-managed) agent has no key path", %{owner: owner} do
      {:ok, agent, _runtime, _token} =
        Platform.Federation.provision_agent_runtime(
          owner.id,
          %{slug: "fed-#{System.unique_integer([:positive])}", name: "Fed", status: "active"},
          %{
            runtime_id: "fed-#{System.unique_integer([:positive])}",
            display_name: "Fed",
            transport: "websocket"
          }
        )

      assert {:error, :not_managed} = NativeLogin.put_api_key(owner.id, agent, @key)
      assert NativeLogin.start_env(agent) == %{}
    end

    test "remove deletes the key and the next start carries none", %{owner: owner} do
      {agent, _} = native!(owner, "Fay")
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      assert :ok = NativeLogin.remove_api_key(owner.id, agent)
      refute NativeLogin.api_key_set?(agent)
      assert NativeLogin.start_env(agent) == %{}
      # Idempotent.
      assert :ok = NativeLogin.remove_api_key(owner.id, agent)
    end
  end

  describe "delivery" do
    test "the key reaches only its own agent's start, and is never logged", %{owner: owner} do
      {ada, _} = native!(owner, "Gil")
      {bea, _} = native!(owner, "Hal")
      :ok = NativeLogin.put_api_key(owner.id, ada, @key)

      _channel = join_host!()

      log =
        capture_log(fn ->
          {:ok, _} = NativeAgents.set_desired_state(ada, "running")
          {:ok, _} = NativeAgents.set_desired_state(bea, "running")
          :ok = Platform.AgentHost.Reconciler.converge(ada.id)
          :ok = Platform.AgentHost.Reconciler.converge(bea.id)

          ada_id = ada.id
          bea_id = bea.id
          assert_push "agent.start", %{"agent_id" => ^ada_id, "env" => ada_env}
          assert_push "agent.start", %{"agent_id" => ^bea_id, "env" => bea_env}

          # Positive control: the key IS delivered to its own agent.
          assert ada_env == %{"ANTHROPIC_API_KEY" => @key}
          assert bea_env == %{}
        end)

      refute log =~ @key
      refute log =~ String.slice(@key, -20, 20)
    end

    test "a restart carries the key too", %{owner: owner} do
      {agent, _} = native!(owner, "Ivy")
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      _channel = join_host!()

      :ok = Platform.AgentHost.restart_agent(agent)
      agent_id = agent.id

      assert_push "agent.restart", %{
        "agent_id" => ^agent_id,
        "env" => %{"ANTHROPIC_API_KEY" => @key}
      }
    end
  end

  describe "login mode (task 01a17b10 stage 1)" do
    setup do
      previous = Application.fetch_env(:platform, :native_agent_login)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:platform, :native_agent_login, value)
          :error -> Application.delete_env(:platform, :native_agent_login)
        end
      end)

      :ok
    end

    test "the default is api_key, and a saved key is delivered", %{owner: owner} do
      Application.delete_env(:platform, :native_agent_login)
      assert NativeLogin.login_mode() == :api_key
      refute NativeLogin.operator?()
      assert hd(NativeLogin.login_modes()) == :api_key

      {agent, _} = native!(owner, "Kit")
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      assert NativeLogin.start_env(agent) == %{"ANTHROPIC_API_KEY" => @key}

      # Only exactly `operator` opts in; anything else is the default.
      for value <- ["api_key", "", "Operator ", "subscription", nil, :api_key] do
        Application.put_env(:platform, :native_agent_login, value)
        assert NativeLogin.login_mode() == :api_key, inspect(value)
      end
    end

    test "operator mode carries no API key, even with one saved", %{owner: owner} do
      {agent, _} = native!(owner, "Lux")
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      # Positive control: in api_key mode this agent's start carries the key.
      Application.put_env(:platform, :native_agent_login, "api_key")
      assert NativeLogin.start_env(agent) == %{"ANTHROPIC_API_KEY" => @key}

      Application.put_env(:platform, :native_agent_login, "operator")
      assert NativeLogin.login_mode() == :operator
      assert NativeLogin.start_env(agent) == %{}
    end

    test "operator mode: the agent.start push carries an empty env", %{owner: owner} do
      Application.put_env(:platform, :native_agent_login, "operator")
      {agent, _} = native!(owner, "Mae")
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      _channel = join_host!()

      log =
        capture_log(fn ->
          {:ok, _} = NativeAgents.set_desired_state(agent, "running")
          :ok = Platform.AgentHost.Reconciler.converge(agent.id)
          agent_id = agent.id
          assert_push "agent.start", %{"agent_id" => ^agent_id, "env" => env}
          assert env == %{}
        end)

      refute log =~ @key
    end

    test "the attach command is a template: placeholders, no host or id" do
      cmd = NativeLogin.attach_command_template()
      assert cmd =~ "tmux attach -t suite-agent"
      assert cmd =~ "TMUX_TMPDIR=/run/burrow-agents/<agent id>"
      assert cmd =~ "agent-<12 hex>"
      refute cmd =~ ~r/[0-9a-f]{8}-[0-9a-f]{4}/
      refute cmd =~ ".com"
    end

    test "step/3 in operator mode never asks for a key" do
      assert NativeLogin.step(%{state: :needs_login}, false, :operator) == :needs_operator
      assert NativeLogin.step(%{state: :needs_login}, true, :operator) == :needs_operator
      assert NativeLogin.step(%{state: :starting}, false, :operator) == :waiting
      assert NativeLogin.step(%{state: :running}, false, :operator) == :logged_in
      assert NativeLogin.step(%{state: :stopped}, true, :operator) == :idle
      assert NativeLogin.step(nil, false, :operator) == :idle
      # api_key mode is unchanged.
      assert NativeLogin.step(%{state: :needs_login}, false, :api_key) == :needs_key
    end
  end

  describe "login state transitions" do
    test "step/2 from the observed state and whether a key is saved" do
      assert NativeLogin.step(%{state: :needs_login}, false) == :needs_key
      assert NativeLogin.step(%{state: :needs_login}, true) == :key_refused
      assert NativeLogin.step(%{state: :starting}, true) == :waiting
      assert NativeLogin.step(%{state: :running}, true) == :logged_in
      assert NativeLogin.step(%{state: :running}, false) == :idle
      assert NativeLogin.step(%{state: :starting}, false) == :idle
      assert NativeLogin.step(%{state: :stopped}, true) == :idle
      assert NativeLogin.step(%{state: :crashed}, true) == :idle
      assert NativeLogin.step(nil, true) == :idle
    end
  end

  describe "metered agents (task 01a22e24 stage 3)" do
    import Platform.AgentUsageFixtures, only: [link!: 0, fp: 1]

    alias Platform.Hosting.AgentUsage.RelayKey

    # Counts env values that equal or contain `secret`, without ever putting
    # a value or the secret into an assertion message.
    defp leaks(env, secret) do
      Enum.count(Map.values(env), fn value ->
        fp(value) == fp(secret) or String.contains?(value, secret)
      end)
    end

    test "metered start_env never carries a gateway token or key", %{owner: owner} do
      link = link!()

      {:ok, agent, _} =
        NativeAgents.create(owner.id, %{name: "Meter", usage: :metered, model: "fake-claude"})

      # A Vault key saved for the agent anyway must not reach a metered start.
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)

      for mode <- ["api_key", "operator"] do
        Application.put_env(:platform, :native_agent_login, mode)
        env = NativeLogin.start_env(Repo.reload!(agent))

        assert Map.keys(env) |> Enum.sort() == [
                 "ANTHROPIC_API_KEY",
                 "ANTHROPIC_BASE_URL",
                 "ANTHROPIC_DEFAULT_FABLE_MODEL",
                 "ANTHROPIC_DEFAULT_HAIKU_MODEL",
                 "ANTHROPIC_DEFAULT_OPUS_MODEL",
                 "ANTHROPIC_DEFAULT_SONNET_MODEL",
                 "ANTHROPIC_MODEL",
                 "ANTHROPIC_SMALL_FAST_MODEL",
                 "CLAUDE_CODE_AUTO_COMPACT_WINDOW",
                 "CLAUDE_CODE_MAX_OUTPUT_TOKENS",
                 "ENABLE_TOOL_SEARCH"
               ]

        # Task 01a2951d ruling 1: the literal "true", never "auto".
        assert env["ENABLE_TOOL_SEARCH"] == "true"

        # Task 01a29bbf: a string, the agent host refuses any other env value.
        # "fake-claude" is not in the table, so it gets the default.
        assert env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] == "32000"

        # Task 01a2ac7d: history is shortened early, only on credits.
        assert env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] == "100000"

        # Task 01a2ac7c: everything but the key and the relay's address is a setting.
        assert Map.keys(env) -- NativeLogin.setting_names(env) ==
                 ["ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL"]

        assert leaks(env, link.token) == 0
        assert leaks(env, @key) == 0
        assert leaks(env, "bgw_") == 0
        # Task 01a290c5: Claude Code turns channels off when
        # ANTHROPIC_AUTH_TOKEN is set, alone or with ANTHROPIC_API_KEY.
        refute "ANTHROPIC_AUTH_TOKEN" in Map.keys(env)

        assert env["ANTHROPIC_BASE_URL"] ==
                 String.trim_trailing(Platform.AgentHost.core_url(), "/") <> "/api/agents/llm"

        # Task 01a29a85: every name Claude Code reads a model from, so no
        # alias (opus, sonnet, haiku, fable) resolves to a model not sold.
        for name <- [
              "ANTHROPIC_MODEL",
              "ANTHROPIC_DEFAULT_OPUS_MODEL",
              "ANTHROPIC_DEFAULT_SONNET_MODEL",
              "ANTHROPIC_DEFAULT_HAIKU_MODEL",
              "ANTHROPIC_DEFAULT_FABLE_MODEL",
              "ANTHROPIC_SMALL_FAST_MODEL"
            ] do
          assert {name, env[name]} == {name, "fake-claude"}
        end

        brk? = String.starts_with?(env["ANTHROPIC_API_KEY"] || "", "brk_")
        assert brk?, "ANTHROPIC_API_KEY is not a brk_ relay key"
        assert {:ok, %{id: id}} = RelayKey.verify(env["ANTHROPIC_API_KEY"])
        assert id == agent.id
      end

      Application.delete_env(:platform, :native_agent_login)
    end

    # Task 01a29bbf. Literals, so a wrong table goes red.
    test "the output cap follows the model, at every start", %{owner: owner} do
      link!()

      {:ok, agent, _} =
        NativeAgents.create(owner.id, %{name: "Meter", usage: :metered, model: "fake-claude"})

      # One agent, its model changed before each start: no value may stay
      # behind from the start before.
      for {model, cap} <- [
            {"claude-opus-5-5", "32000"},
            {"claude-sonnet-5-5", "16384"},
            {"claude-opus-5-5", "32000"},
            {"claude-haiku-5-5", "16384"},
            {"claude-fable-5-2", "32000"},
            # Not in the table: the default.
            {"claude-opus-5-6", "32000"},
            {"claude-not-released-yet", "32000"},
            {"claude-sonnet-5-5-20990101", "32000"}
          ] do
        agent = Repo.reload!(agent)
        metadata = put_in(agent.metadata, ["usage", "model"], model)
        agent = agent |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
        env = NativeLogin.start_env(agent)

        assert env["ANTHROPIC_MODEL"] == model
        assert {model, env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"]} == {model, cap}
      end
    end

    test "connecting an agent again on another model gives it that model's output cap",
         %{owner: owner} do
      link!()
      models = for id <- ["claude-sonnet-5-5", "claude-opus-5-5"], do: %{"model" => id}

      Req.Test.stub(Platform.Hosting.AgentUsage, fn conn ->
        Req.Test.json(conn, %{"models" => models})
      end)

      Platform.Hosting.AgentUsage.reset_cache()

      {:ok, agent, _} =
        NativeAgents.create(owner.id, %{
          name: "Meter",
          usage: :metered,
          model: "claude-sonnet-5-5"
        })

      cap = fn agent -> NativeLogin.start_env(agent)["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] end
      assert cap.(agent) == "16384"

      {:ok, agent, _} =
        NativeAgents.connect(agent, owner.id, %{usage: :metered, model: "claude-opus-5-5"})

      assert cap.(agent) == "32000"
      assert cap.(Repo.reload!(agent)) == "32000"
    end

    test "every start mints a fresh relay key and retires the previous one", %{owner: owner} do
      link!()

      {:ok, agent, _} =
        NativeAgents.create(owner.id, %{name: "Meter", usage: :metered, model: "fake-claude"})

      first_env = NativeLogin.start_env(agent)
      second_env = NativeLogin.start_env(Repo.reload!(agent))
      first = first_env["ANTHROPIC_API_KEY"]
      second = second_env["ANTHROPIC_API_KEY"]

      # Both starts carry the key under the exact name Claude Code reads for
      # channels, and neither carries ANTHROPIC_AUTH_TOKEN (task 01a290c5).
      refute "ANTHROPIC_AUTH_TOKEN" in Map.keys(first_env)
      refute "ANTHROPIC_AUTH_TOKEN" in Map.keys(second_env)
      assert is_binary(first) and is_binary(second)
      refute fp(first) == fp(second)
      assert RelayKey.verify(first) == :error
      assert {:ok, _} = RelayKey.verify(second)
    end

    test "a non-metered agent's start env is unchanged", %{owner: owner} do
      link!()
      {agent, _} = native!(owner, "Plain")
      :ok = NativeLogin.put_api_key(owner.id, agent, @key)
      refute NativeLogin.metered?(agent)
      assert NativeLogin.start_env(agent) == %{"ANTHROPIC_API_KEY" => @key}
    end
  end

  # Task 01a2ac7c. The agent host guards every value core does not mark.
  describe "setting_names/1" do
    test "names on the fixed list, whatever their value; anything else is a secret" do
      for value <- ["1", "40", "true", ""] do
        env = %{"ENABLE_TOOL_SEARCH" => value, "SOMETHING" => value, "ANTHROPIC_API_KEY" => value}
        assert NativeLogin.setting_names(env) == ["ENABLE_TOOL_SEARCH"]
      end

      assert NativeLogin.setting_names(%{}) == []
    end

    test "no credential any start carries can be marked" do
      for name <- [
            "ANTHROPIC_API_KEY",
            "ANTHROPIC_AUTH_TOKEN",
            "CODEX_RELAY_KEY",
            "ANTHROPIC_BASE_URL",
            "CODEX_RELAY_BASE_URL",
            NativeLogin.endpoint_key_env()
          ] do
        assert NativeLogin.setting_names(%{name => "x"}) == []
      end
    end
  end
end
