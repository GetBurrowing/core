defmodule Platform.AgentHost.GeminiStartTest do
  @moduledoc """
  A metered Gemini agent: offered, created and started (task 01a29ad3 stage 4).

  Mutants these name:

    * delete the `openai_compatible` clause of `NativeLogin.metered_env/1` ->
      "each metered harness gets exactly its own env" goes red;
    * ignore the host's features in `AgentUsage.harness_for/1` -> "a Gemini
      model is offered only while a host that can run it is connected" goes red;
    * send `api` for an own-endpoint agent -> the golden in
      `OpenaiCompatibleStartTest` and "an owner's own endpoint agent" go red;
    * drop the start check in the reconciler -> "a host without the feature is
      never told to start one" goes red.
  """
  use Platform.DataCase, async: false

  import Platform.AgentUsageFixtures

  alias Platform.AgentHost
  alias Platform.AgentHost.Condition
  alias Platform.Agents.{AgentRuntime, NativeAgents, NativeLogin}
  alias Platform.Hosting.AgentUsage
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo

  @wire "gemini_generate_content"
  @core_url "http://core.test:4000"
  @old_host ["claude_login"]

  setup do
    previous = Application.get_env(:platform, :agent_host_core_url)
    # A trailing slash must not reach the endpoint.
    Application.put_env(:platform, :agent_host_core_url, @core_url <> "/")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_core_url, previous),
        else: Application.delete_env(:platform, :agent_host_core_url)
    end)

    link = link_gemini!()
    %{owner: user!("owner"), link: link}
  end

  # A Gemini agent that should be running, made while a capable host was there.
  defp gemini_agent!(owner, model \\ "gemini-4-carbon") do
    host = agent_host!()
    {agent, runtime} = metered_gemini_agent!(owner, "Gem", model)
    assert runtime.harness == "openai_compatible"
    disconnect_host!(host)
    {:ok, _} = NativeAgents.set_desired_state(agent, "running")
    Repo.reload!(agent)
  end

  describe "the offer" do
    test "a Gemini model is offered only while a host that can run it is connected", %{
      owner: owner
    } do
      create = fn name ->
        NativeAgents.create(owner.id, %{name: name, usage: :metered, model: "gemini-4-neon"})
      end

      assert AgentUsage.harness_for(%{"wire" => @wire}) == {:error, :unsupported_wire}
      assert create.("None") == {:error, :unsupported_harness}

      old = agent_host!(@old_host)
      assert AgentUsage.harness_for(%{"wire" => @wire}) == {:error, :unsupported_wire}
      assert create.("Old") == {:error, :unsupported_harness}
      # The other wires never ask the host.
      assert AgentUsage.harness_for(%{"wire" => "anthropic_messages"}) == {:ok, "claude_code"}
      assert AgentUsage.harness_for(%{"wire" => "openai_responses"}) == {:ok, "codex"}
      disconnect_host!(old)

      _new = agent_host!()
      assert AgentUsage.harness_for(%{"wire" => @wire}) == {:ok, "openai_compatible"}

      assert {:ok, agent, %{harness: "openai_compatible"} = runtime} = create.("New")
      assert %{"mode" => "metered", "model" => "gemini-4-neon"} = agent.metadata["usage"]
      # Nothing about the endpoint is saved.
      refute Map.has_key?(runtime.metadata || %{}, "endpoint")
    end

    test "the host's features survive its inventory, and nothing is a feature with no host" do
      refute AgentHost.feature?("gemini_wire")
      _host = agent_host!()
      assert AgentHost.feature?("gemini_wire")
      refute AgentHost.feature?("something_else")
    end
  end

  describe "the start env" do
    test "each metered harness gets exactly its own env", %{owner: owner, link: link} do
      _host = agent_host!()
      {claude, _} = metered_agent!(owner)
      {codex, _} = metered_codex_agent!(owner)
      {gemini, _} = metered_gemini_agent!(owner)

      # An endpoint key saved for it anyway is not what a metered agent gets.
      canary = "sk-canary-01a29ad3-" <> Base.encode16(:crypto.strong_rand_bytes(12))
      :ok = NativeLogin.put_endpoint_key(owner.id, gemini, canary)

      assert claude |> NativeLogin.start_env() |> Map.keys() |> Enum.sort() == [
               "ANTHROPIC_API_KEY",
               "ANTHROPIC_BASE_URL",
               "ANTHROPIC_DEFAULT_FABLE_MODEL",
               "ANTHROPIC_DEFAULT_HAIKU_MODEL",
               "ANTHROPIC_DEFAULT_OPUS_MODEL",
               "ANTHROPIC_DEFAULT_SONNET_MODEL",
               "ANTHROPIC_MODEL",
               "ANTHROPIC_SMALL_FAST_MODEL",
               "CLAUDE_CODE_MAX_OUTPUT_TOKENS",
               "ENABLE_TOOL_SEARCH"
             ]

      assert codex |> NativeLogin.start_env() |> Map.keys() |> Enum.sort() == [
               "CODEX_RELAY_BASE_URL",
               "CODEX_RELAY_KEY",
               "CODEX_RELAY_MODEL"
             ]

      env = NativeLogin.start_env(Repo.reload!(gemini))
      assert Map.keys(env) == ["OPENAI_COMPATIBLE_API_KEY"]
      key = env["OPENAI_COMPATIBLE_API_KEY"]
      assert String.starts_with?(key, "brk_")
      refute fp(key) == fp(canary)
      refute String.contains?(key, link.token)
      assert {:ok, %{id: id}} = RelayKey.verify(key)
      assert id == gemini.id

      # Fresh at every start: the earlier key is dead.
      assert %{"OPENAI_COMPATIBLE_API_KEY" => next} = NativeLogin.start_env(Repo.reload!(gemini))
      assert {:ok, _} = RelayKey.verify(next)
      assert RelayKey.verify(key) == :error
    end
  end

  describe "the start payload" do
    test "names core's own relay, the agent's model and Google's wire", %{owner: owner} do
      agent = gemini_agent!(owner, "gemini-helium")
      _host = agent_host!()

      assert_receive {:host_push, "agent.start", %{"agent_id" => id} = payload}
      assert id == agent.id
      assert payload["harness"] == "openai_compatible"

      assert payload["endpoint"] == %{
               "base_url" => @core_url <> "/api/agents/llm/google/v1beta",
               "model" => "gemini-helium",
               "api" => "google-generative-ai"
             }

      assert Map.keys(payload["env"]) == ["OPENAI_COMPATIBLE_API_KEY"]
      key = payload["env"]["OPENAI_COMPATIBLE_API_KEY"]
      # The key is in the env and nowhere else.
      refute inspect(Map.delete(payload, "env")) =~ key
      # And not saved with the runtime.
      refute Map.has_key?(NativeAgents.get_managed_runtime(agent).metadata || %{}, "endpoint")
    end

    test "an owner's own endpoint agent is started on any host, with no wire named", %{
      owner: owner
    } do
      {:ok, agent, _} =
        NativeAgents.create(owner.id, %{name: "Own", harness: "openai_compatible"})

      endpoint = %{"base_url" => "http://10.9.8.7:8000/v1", "model" => "local-model"}

      {:ok, _} =
        agent
        |> NativeAgents.get_managed_runtime()
        |> AgentRuntime.changeset(%{metadata: %{"endpoint" => endpoint}})
        |> Repo.update()

      {:ok, _} = NativeAgents.set_desired_state(agent, "running")
      _host = agent_host!(@old_host)
      assert_receive {:host_push, "agent.start", payload}
      assert payload["endpoint"] == endpoint
      assert payload["env"] == %{}
    end
  end

  describe "a host that cannot run the wire" do
    test "a host without the feature is never told to start one; the next that has it is", %{
      owner: owner
    } do
      agent = gemini_agent!(owner)
      {:ok, key, _} = RelayKey.mint(agent)
      token_hash = NativeAgents.get_managed_runtime(agent).auth_token_hash

      old = agent_host!(@old_host)
      refute_receive {:host_push, "agent.start", _}, 200

      # A clear state, not a crash.
      status = AgentHost.status(agent)
      assert %{state: :stopped, detail: "host_outdated"} = status
      assert Condition.of(status) == {:host_outdated, nil}

      # A person pressing Start or Restart is told so, and nothing is sent.
      assert AgentHost.start_agent(agent) == {:error, :host_outdated}
      assert AgentHost.restart_agent(agent) == {:error, :host_outdated}
      assert AgentHost.restart_with_tools(agent, timeout: 200) == {:error, :host_outdated}
      refute_receive {:host_push, _, _}, 200

      # No token or key was minted for a start that did not happen.
      assert NativeAgents.get_managed_runtime(agent).auth_token_hash == token_hash
      assert {:ok, _} = RelayKey.verify(key)

      # Still meant to run, so a host that can starts it with nobody asking.
      assert NativeAgents.get_managed_runtime(agent).desired_state == "running"
      disconnect_host!(old)
      _new = agent_host!()
      assert_receive {:host_push, "agent.start", %{"endpoint" => %{"api" => _}}}
      assert %{state: :starting, detail: nil} = AgentHost.status(agent)
    end

    test "one it reports as up, after a rollback, is stopped and says why", %{owner: owner} do
      agent = gemini_agent!(owner)
      up = [%{"agent_id" => agent.id, "state" => "running", "detail" => nil}]
      host = agent_host!(@old_host, up)

      assert_receive {:host_push, "agent.stop", %{"agent_id" => id}}
      assert id == agent.id

      # The host's own report of the stop carries no reason; ours is kept.
      assert host_reports!(host, agent.id, "stopped") == :ok
      assert %{state: :stopped, detail: "host_outdated"} = AgentHost.status(agent)
      refute_receive {:host_push, "agent.start", _}, 100
    end

    test "every other metered agent starts on it as before", %{owner: owner} do
      {claude, _} = metered_agent!(owner)
      {codex, _} = metered_codex_agent!(owner)
      for a <- [claude, codex], do: {:ok, _} = NativeAgents.set_desired_state(a, "running")

      _host = agent_host!(@old_host)

      for _ <- 1..2 do
        assert_receive {:host_push, "agent.start", payload}
        refute Map.has_key?(payload, "endpoint")
      end
    end

    test "an agent its owner stopped stays plainly stopped", %{owner: owner} do
      agent = gemini_agent!(owner)
      {:ok, _} = NativeAgents.set_desired_state(agent, "stopped")
      host = agent_host!(@old_host, [%{"agent_id" => agent.id, "state" => "stopped"}])
      assert host_reports!(host, agent.id, "stopped") == :ok
      assert %{state: :stopped, detail: nil} = AgentHost.status(agent)
    end
  end
end
