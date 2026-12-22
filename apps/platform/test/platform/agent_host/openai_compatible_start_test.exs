defmodule Platform.AgentHost.OpenaiCompatibleStartTest do
  @moduledoc """
  The `agent.start` push for the `openai_compatible` harness (task 01a2337d
  stage 1), and the regression guard that Claude Code and Codex start
  payloads did not change.

  `openai_compatible` adds `endpoint: %{base_url, model}` to its start and
  carries its endpoint key ONLY as an env entry, never in `files` or in the
  endpoint map. Claude Code and Codex payloads are compared byte for byte
  against goldens recorded on main before this change
  (`test/support/fixtures/agent_start_golden/`), after the values that are
  minted per run (ids, token) are replaced by placeholders.

  A METERED `openai_compatible` agent (Gemini) is
  `Platform.AgentHost.GeminiStartTest`'s.
  """
  use PlatformWeb.ChannelCase, async: false

  alias Platform.Accounts.User
  alias Platform.AgentHost
  alias Platform.Agents.{AgentRuntime, NativeAgents, NativeLogin}
  alias Platform.Repo

  @token "agent-host-token-01a2337d-start"
  @golden Path.expand("../../support/fixtures/agent_start_golden", __DIR__)
  @core_url "http://core.test:4000"

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    previous_url = Application.get_env(:platform, :agent_host_core_url)
    Application.put_env(:platform, :agent_host_token, @token)
    Application.put_env(:platform, :agent_host_core_url, @core_url)

    on_exit(fn ->
      restore(:agent_host_token, previous)
      restore(:agent_host_core_url, previous_url)
    end)

    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "start-#{n}@example.com",
        name: "Start #{n}",
        oidc_sub: "oidc-start-#{n}"
      })

    %{owner: owner}
  end

  defp restore(key, nil), do: Application.delete_env(:platform, key)
  defp restore(key, value), do: Application.put_env(:platform, key, value)

  defp join_host! do
    {:ok, socket} =
      connect(PlatformWeb.AgentHostSocket, %{},
        connect_info: %{x_headers: [{"x-agent-host-token", @token}]}
      )

    {:ok, _reply, channel} = subscribe_and_join(socket, "agent_host:control", %{})
    ref = push(channel, "host.inventory", %{"profile" => "contained", "agents" => []})
    assert_reply ref, :ok
    channel
  end

  defp started_payload!(owner, name, harness, setup_fun \\ fn _agent -> :ok end) do
    {:ok, agent, _runtime} = NativeAgents.create(owner.id, %{name: name, harness: harness})
    :ok = setup_fun.(agent)
    {:ok, _} = NativeAgents.set_desired_state(agent, "running")
    _channel = join_host!()
    agent_id = agent.id
    assert_push "agent.start", %{"agent_id" => ^agent_id} = payload
    {agent, payload}
  end

  defp put_endpoint!(agent, endpoint) do
    {:ok, _} =
      agent
      |> NativeAgents.get_managed_runtime()
      |> AgentRuntime.changeset(%{metadata: %{"endpoint" => endpoint}})
      |> Repo.update()

    :ok
  end

  defp put_endpoint_key!(agent, key) do
    {:ok, _} =
      Platform.Vault.put(NativeLogin.endpoint_key_slug(), :api_key, key,
        scope: {:agent, agent.id},
        name: "Endpoint key"
      )

    :ok
  end

  # The payload with every per-run value replaced, as deterministic JSON.
  # `files` is sorted by key here because start_files/1 orders by file_key in
  # SQL, and that order follows the database collation: a C-collated database
  # puts ".claude/settings.json" before "CLAUDE.md", an en_US one after it.
  defp canonical(agent, payload) do
    runtime = NativeAgents.get_managed_runtime(agent)

    payload
    |> Map.update!("files", fn files -> Enum.sort_by(files, & &1["key"]) end)
    |> Map.replace!("agent_id", "<agent_id>")
    |> Map.replace!("runtime_id", "<runtime_id>")
    |> Map.replace!("runtime_token", "<runtime_token>")
    |> Platform.Agents.Harness.encode_json()
    |> String.replace(agent.id, "<agent_id>")
    |> String.replace(runtime.runtime_id, "<runtime_id>")
  end

  describe "claude_code and codex start payloads are unchanged (regression)" do
    for harness <- ~w(claude_code codex) do
      @harness harness
      test "#{harness}: byte-identical to the golden recorded on main", %{owner: owner} do
        {agent, payload} = started_payload!(owner, "Golden", @harness)
        refute Map.has_key?(payload, "endpoint")

        path = Path.join(@golden, "#{@harness}.json")
        actual = canonical(agent, payload)

        unless File.exists?(path) do
          File.mkdir_p!(@golden)
          File.write!(path, actual)
          flunk("golden #{path} was missing and has been written; commit it")
        end

        assert actual == File.read!(path)
      end
    end
  end

  describe "openai_compatible start payload" do
    test "carries endpoint %{base_url, model}, and the key only as an env entry", %{owner: owner} do
      canary = "sk-canary-01a2337d-" <> Base.encode16(:crypto.strong_rand_bytes(12))
      endpoint = %{"base_url" => "http://10.9.8.7:8000/v1", "model" => "local-model"}

      {agent, payload} =
        started_payload!(owner, "Pia", "openai_compatible", fn agent ->
          :ok = put_endpoint!(agent, endpoint)
          put_endpoint_key!(agent, canary)
        end)

      assert payload["harness"] == "openai_compatible"
      # Exactly these two keys: `api` is only for a metered agent.
      assert payload["endpoint"] == endpoint
      assert payload["endpoint"] |> Map.keys() |> Enum.sort() == ["base_url", "model"]
      assert payload["env"] == %{NativeLogin.endpoint_key_env() => canary}

      refute inspect(payload["files"]) =~ canary
      refute inspect(payload["endpoint"]) =~ canary
      refute inspect(Map.delete(payload, "env")) =~ canary
      assert agent.id == payload["agent_id"]
    end

    test "with no endpoint saved it carries endpoint nil and an empty env", %{owner: owner} do
      {_agent, payload} = started_payload!(owner, "Bare", "openai_compatible")
      assert Map.fetch!(payload, "endpoint") == nil
      assert payload["env"] == %{}
    end

    test "an endpoint key saved for a claude_code agent never reaches its start", %{
      owner: owner
    } do
      canary = "sk-canary-cc-" <> Base.encode16(:crypto.strong_rand_bytes(12))

      {_agent, payload} =
        started_payload!(owner, "Cleo", "claude_code", fn agent ->
          put_endpoint_key!(agent, canary)
        end)

      refute inspect(payload) =~ canary
      refute Map.has_key?(payload, "endpoint")
    end
  end

  describe "login and hosted wiring" do
    test "the Claude login gate refuses openai_compatible with :unsupported_harness", %{
      owner: owner
    } do
      {:ok, agent, _} =
        NativeAgents.create(owner.id, %{name: "Nolog", harness: "openai_compatible"})

      assert {:error, :unsupported_harness} = AgentHost.claude_login_start(owner, agent)
      assert {:error, :unsupported_harness} = AgentHost.claude_logout(owner, agent)
    end

    test "no usage-gateway wire but Google's maps to openai_compatible (task 01a29ad3)" do
      for wire <- [
            nil,
            "anthropic_messages",
            "openai_responses",
            "openai_chat",
            "chat_completions"
          ] do
        refute Platform.Hosting.AgentUsage.harness_for(%{"wire" => wire}) ==
                 {:ok, "openai_compatible"}
      end
    end
  end
end
