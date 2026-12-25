defmodule Platform.Hosting.AgentUsageCodexTest do
  @moduledoc """
  Metered Codex agents in core (task 01a22e45 stage 3): the gateway's new
  model fields, the harness taken from the model's wire, the Codex start
  env, and `openai_base_url` surviving core's config round trip.

  Remaining hole, not closed here: hosted agents have `%burrow-agents
  NOPASSWD:ALL` (research 01a22e44); a root agent can read the install's
  bgw_ or imitate the relay; the per-install monthly limit bounds spend.

  Mutants these name:

    * put the held bgw_ in a metered codex agent's start_env -> "metered
      codex start_env never carries a gateway token or key" goes red;
    * offer codex in the own-login `available_harnesses/0` -> "the
      non-metered form is byte-identical to main" goes red.
  """
  use PlatformWeb.ChannelCase, async: false

  import Ecto.Query
  import Platform.AgentUsageFixtures

  alias Platform.Agents.{NativeAgents, NativeLogin}
  alias Platform.Agents.Harness.Codex
  alias Platform.Hosting.AgentUsage
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo
  alias PlatformWeb.ControlCenter.NativeAgentEvents

  @vault_key "sk-ant-api03-" <> String.duplicate("v", 60) <> "VAULT01a22e45s3tail"

  # Counts env values that equal or contain `secret`, never printing either.
  defp leaks(env, secret) do
    Enum.count(Map.values(env), fn value ->
      fp(value) == fp(secret) or String.contains?(value, secret)
    end)
  end

  describe "AgentUsage.models/0 (item 1)" do
    test "passes the gateway's provider, provider_label, wire, lab and typical through" do
      link_codex!()
      assert {:ok, models} = AgentUsage.models()

      assert %{
               "provider" => "openai",
               "provider_label" => "OpenAI",
               "wire" => "openai_responses",
               "typical" => false
             } = Enum.find(models, &(&1["model"] == "fake-gpt"))

      assert %{"provider_label" => "OpenRouter", "lab" => "Fakelab", "typical" => true} =
               Enum.find(models, &(&1["model"] == "fakelab/fake-model"))
    end
  end

  describe "AgentUsage.harness_for/1 (item 2)" do
    test "anthropic_messages (or a step-3 row with no wire) is Claude Code, openai_responses is Codex, anything else is refused" do
      assert AgentUsage.harness_for(%{"wire" => "anthropic_messages"}) == {:ok, "claude_code"}
      assert AgentUsage.harness_for(%{"model" => "fake-claude"}) == {:ok, "claude_code"}
      assert AgentUsage.harness_for(%{"wire" => "openai_responses"}) == {:ok, "codex"}
      assert AgentUsage.harness_for(%{"wire" => "carrier_pigeon"}) == {:error, :unsupported_wire}
      assert AgentUsage.harness_for(nil) == {:error, :unsupported_wire}
    end

    test "estimate_responses_millicredits prices cached input at the cache price and takes the larger of tokens and cost" do
      model = %{
        "price_per_million_micros" => %{
          "input_token" => "1250000",
          "cache_read_token" => "125000",
          "output_token" => "5000000"
        }
      }

      usage = %{
        "input_tokens" => 10_000,
        "input_tokens_details" => %{"cached_tokens" => 4_000},
        "output_tokens" => 2_000
      }

      assert AgentUsage.estimate_responses_millicredits(usage, model, 1_000_000) == 18
      # cached never exceeds input
      assert AgentUsage.estimate_responses_millicredits(
               %{"input_tokens" => 10, "input_tokens_details" => %{"cached_tokens" => 99}},
               model,
               1_000_000
             ) == 1

      assert AgentUsage.estimate_responses_millicredits(
               Map.put(usage, "cost", 0.05),
               model,
               1_000_000
             ) == 50

      assert AgentUsage.estimate_responses_millicredits(
               Map.put(usage, "cost", 0.001),
               model,
               1_000_000
             ) == 18
    end
  end

  describe "NativeAgents.create/3, metered (item 2)" do
    test "the harness comes from the model's wire, not the form" do
      link_codex!()
      owner = user!("owner")

      {gpt, gpt_rt} = metered_codex_agent!(owner, "Gpt", "fake-gpt")
      assert gpt_rt.harness == "codex"
      assert gpt.metadata["usage"]["model"] == "fake-gpt"

      {lab, lab_rt} = metered_codex_agent!(owner, "Lab", "fakelab/fake-model")
      assert lab_rt.harness == "codex"
      assert lab.metadata["usage"]["mode"] == "metered"

      {_ada, ada_rt} = metered_agent!(owner, "Ada")
      assert ada_rt.harness == "claude_code"

      # A wire core has no harness for, or a form harness that disagrees
      # with the model's, is refused and creates nothing.
      assert NativeAgents.create(owner.id, %{name: "Weird", usage: :metered, model: "fake-weird"}) ==
               {:error, :unsupported_harness}

      assert NativeAgents.create(owner.id, %{
               name: "Mixed",
               usage: :metered,
               model: "fake-gpt",
               harness: "claude_code"
             }) == {:error, :unsupported_harness}

      assert NativeAgents.create(owner.id, %{
               name: "Mixed2",
               usage: :metered,
               model: "fake-claude",
               harness: "codex"
             }) == {:error, :unsupported_harness}

      refute Repo.exists?(
               from(a in Platform.Agents.Agent, where: a.name in ["Weird", "Mixed", "Mixed2"])
             )
    end

    test "self-hosted (unlinked) installs get no metered codex path and make no gateway call" do
      unlink!()
      owner = user!("owner")

      assert NativeAgents.create(owner.id, %{name: "Gpt", usage: :metered, model: "fake-gpt"}) ==
               {:error, :metered_unavailable}

      refute_received {:gateway_get, _, _}
    end

    test "the non-metered form is byte-identical to main" do
      # The own-login form offers Claude Code only; codex is reached only
      # through a metered model.
      assert NativeAgentEvents.available_harnesses() == ["claude_code"]
    end
  end

  describe "NativeLogin.start_env/1, metered codex (item 5)" do
    test "metered codex start_env never carries a gateway token or key" do
      link = link_codex!()
      owner = user!("owner")
      {agent, _} = metered_codex_agent!(owner, "Gpt")

      on_exit(fn -> Application.delete_env(:platform, :native_agent_login) end)

      # The Vault refuses an API key for a Codex agent, so no own key can
      # exist for this one; the scan below still checks none is present.
      assert {:error, :unsupported_harness} =
               NativeLogin.put_api_key(owner.id, agent, @vault_key)

      for mode <- ["api_key", "operator"] do
        Application.put_env(:platform, :native_agent_login, mode)
        env = NativeLogin.start_env(Repo.reload!(agent))

        assert env |> Map.keys() |> Enum.sort() ==
                 ["CODEX_RELAY_BASE_URL", "CODEX_RELAY_KEY", "CODEX_RELAY_MODEL"]

        # Task 01a2951d: tool search is a Claude Code setting; Codex never gets it.
        refute Map.has_key?(env, "ENABLE_TOOL_SEARCH")

        assert leaks(env, link.token) == 0
        assert leaks(env, @vault_key) == 0
        assert leaks(env, "bgw_") == 0

        assert env["CODEX_RELAY_BASE_URL"] ==
                 String.trim_trailing(Platform.AgentHost.core_url(), "/") <>
                   "/api/agents/llm/openai/v1"

        assert env["CODEX_RELAY_MODEL"] == "fake-gpt"
        assert "brk_" <> _ = env["CODEX_RELAY_KEY"]
        assert {:ok, %{id: id}} = RelayKey.verify(env["CODEX_RELAY_KEY"])
        assert id == agent.id
      end
    end

    # Its agent host switches Codex's web search off: the relay has none (task 01a2ac68).
    test "a Codex agent on credits is told that it can't search the web, and only that one" do
      link_codex!()
      owner = user!("owner")
      {codex, _} = metered_codex_agent!(owner, "Gpt")
      {claude, _} = metered_agent!(owner, "Ada")
      {:ok, own, _} = NativeAgents.create(owner.id, %{name: "Own", harness: "codex"})

      line = "You can't search the web here. Say so if somebody asks for it."

      told = fn agent ->
        for f <- NativeAgents.start_files(agent), f["content"] =~ line, do: f["key"]
      end

      assert told.(codex) == ["AGENTS.md"]
      assert told.(claude) == []
      assert told.(own) == []

      # Not in the stored file, so it is gone once the agent leaves credits.
      refute Enum.any?(NativeAgents.list_files(codex), &(&1.content =~ line))
      left = %{codex | metadata: Map.delete(codex.metadata, "usage")}
      assert told.(left) == []
    end

    test "a metered Claude Code agent's env is step 3's, with no CODEX_RELAY_ names" do
      link_codex!()
      owner = user!("owner")
      {agent, _} = metered_agent!(owner, "Ada")

      assert NativeLogin.start_env(agent) |> Map.keys() |> Enum.sort() == [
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
    end

    test "a non-metered codex agent's env has no relay names" do
      link_codex!()
      owner = user!("owner")
      {:ok, agent, _} = NativeAgents.create(owner.id, %{name: "Own", harness: "codex"})
      env = NativeLogin.start_env(agent)
      refute Enum.any?(Map.keys(env), &String.starts_with?(&1, "CODEX_RELAY"))
    end
  end

  describe "Harness.Codex keeps the runner's openai_base_url (item 7)" do
    test "parse then render keeps openai_base_url and model as the runner wrote them" do
      # What the agent-host runner writes (setRelayConfig), plus an owner key.
      toml = """
      openai_base_url = "https://core.example/api/agents/llm/openai/v1"
      model = "fake-gpt"
      approval_policy = "never"

      [mcp_servers.docs]
      command = "docs-mcp"
      """

      {:ok, config} = Codex.parse([{".codex/config.toml", toml}])
      rendered = config |> Codex.render() |> Map.new()
      assert {:ok, decoded} = Toml.decode(rendered[".codex/config.toml"])
      assert decoded["openai_base_url"] == "https://core.example/api/agents/llm/openai/v1"
      assert decoded["model"] == "fake-gpt"
      assert decoded["approval_policy"] == "never"
      assert decoded["mcp_servers"]["docs"]["command"] == "docs-mcp"

      # A second round trip is stable.
      {:ok, again} = Codex.parse([{".codex/config.toml", rendered[".codex/config.toml"]}])
      assert Map.new(Codex.render(again)) == rendered
    end
  end
end
