defmodule Platform.AgentHost.FakeHostMeteredTest do
  @moduledoc """
  A metered Claude Code agent's start env, read where the host reads it
  (task 01a290c5 stage 2, replacing task 01a22e24 stage 5's presence check).

  Claude Code turns channels off ("Channels are not currently available")
  when `ANTHROPIC_AUTH_TOKEN` is set, alone or together with
  `ANTHROPIC_API_KEY`; a metered agent started that way never hears a DM. The
  FakeHost now enforces that rule, so the real start path
  (`AgentHost.start_agent/1` -> Reconciler -> `NativeLogin.start_env/1` ->
  `agent.start` push) is checked against it, not just the env's keys.

  The pushes are read off the FakeHost's mailbox with an Erlang receive
  trace; no key value is ever put in an assertion message.

  Mutants these name:

    * emit `ANTHROPIC_AUTH_TOKEN` alongside `ANTHROPIC_API_KEY` in
      `claude_metered_env/1` (m1) -> "the real start path" goes red (the
      exact-name assertion, and the agent never reads running);
    * emit `ANTHROPIC_AUTH_TOKEN` only (m2) -> the same test goes red;
    * revert the FakeHost rule to `API_KEY or (AUTH_TOKEN and BASE_URL)`
      (m3) -> "AUTH_TOKEN alone" and "both set" go red.
  """
  use Platform.DataCase, async: false

  import Platform.AgentUsageFixtures, only: [link!: 0, metered_agent!: 2, user!: 1]

  alias Platform.AgentHost
  alias Platform.AgentHost.FakeHost
  alias Platform.Agents.NativeLogin
  alias Platform.Hosting.AgentUsage.RelayKey

  @channels_off "Channels are not currently available"

  describe "the real start path" do
    setup do
      link!()
      n = System.unique_integer([:positive])
      pid = start_supervised!({FakeHost, name: :"fake_host_metered_#{n}", report_after_ms: 10})
      assert_eventually(fn -> AgentHost.Reconciler.host_pid() == pid end)
      :erlang.trace(pid, true, [:receive, {:tracer, self()}])
      on_exit(fn -> if Process.alive?(pid), do: :erlang.trace(pid, false, [:receive]) end)

      {agent, _runtime} = metered_agent!(user!("owner"), "Meter#{n}")
      %{agent: agent, pid: pid}
    end

    test "the host gets ANTHROPIC_API_KEY (a brk_ relay key), no ANTHROPIC_AUTH_TOKEN, and the agent runs",
         %{agent: agent, pid: pid} do
      assert AgentHost.start_agent(agent) == :ok
      env = pushed_env(pid, agent.id)

      # Names only, so a failure never prints a key.
      names = env |> Map.keys() |> Enum.sort()
      assert "ANTHROPIC_API_KEY" in names
      refute "ANTHROPIC_AUTH_TOKEN" in names

      key = env["ANTHROPIC_API_KEY"]
      brk? = is_binary(key) and String.starts_with?(key, "brk_")
      assert brk?, "ANTHROPIC_API_KEY is not a brk_ relay key"
      verified_id = with {:ok, %{id: id}} <- RelayKey.verify(key), do: id
      assert verified_id == agent.id, "the pushed key does not verify as this agent"

      assert String.ends_with?(env["ANTHROPIC_BASE_URL"], "/api/agents/llm")
      assert env["ANTHROPIC_MODEL"] == "fake-claude"
      # Task 01a2951d: the pushed env carries deferred tool loading, literal "true".
      assert env["ENABLE_TOOL_SEARCH"] == "true"
      # Task 01a29bbf: the output cap, as a string.
      assert env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] == "32000"

      assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)
    end

    # Task 01a2ac7c.
    test "a start names its settings, and never its key", %{agent: agent, pid: pid} do
      assert AgentHost.start_agent(agent) == :ok
      payload = pushed(pid, agent.id)
      assert payload["settings"] == NativeLogin.setting_names(payload["env"])
      assert "CLAUDE_CODE_MAX_OUTPUT_TOKENS" in payload["settings"]
      refute "ANTHROPIC_API_KEY" in payload["settings"]
    end

    test "a restart pushes a new key; the previous one stops verifying",
         %{agent: agent, pid: pid} do
      :ok = AgentHost.start_agent(agent)
      first_env = pushed_env(pid, agent.id)
      first = first_env["ANTHROPIC_API_KEY"]
      assert first_env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] == "32000"
      assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)

      :ok = AgentHost.restart_agent(agent)
      env = pushed_env(pid, agent.id)
      second = env["ANTHROPIC_API_KEY"]
      refute "ANTHROPIC_AUTH_TOKEN" in Map.keys(env)
      assert env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"] == "32000"

      assert is_binary(first) and is_binary(second)
      same? = first == second
      refute same?, "the restart re-sent the same key"
      assert RelayKey.verify(first) == :error, "the previous key still verifies"
      assert match?({:ok, _}, RelayKey.verify(second)), "the new key does not verify"
      assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)
    end

    # Task 01a29bbf: the caller's struct still names the old model, as a page
    # opened before the change would.
    test "a restart after the model changed pushes the new model and its output cap",
         %{agent: agent, pid: pid} do
      old = set_model!(agent, "claude-sonnet-5-5")
      :ok = AgentHost.start_agent(old)
      env = pushed_env(pid, agent.id)

      assert {env["ANTHROPIC_MODEL"], env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"]} ==
               {"claude-sonnet-5-5", "16384"}

      assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)

      set_model!(agent, "claude-opus-5-5")
      :ok = AgentHost.restart_agent(old)
      env = pushed_env(pid, agent.id)

      assert {env["ANTHROPIC_MODEL"], env["CLAUDE_CODE_MAX_OUTPUT_TOKENS"]} ==
               {"claude-opus-5-5", "32000"}
    end
  end

  describe "Claude Code's rule in the FakeHost" do
    @key "brk_" <> String.duplicate("x", 43)
    @base %{
      "ANTHROPIC_BASE_URL" => "http://core.test/api/agents/llm",
      "ANTHROPIC_MODEL" => "fake-claude"
    }

    test "ANTHROPIC_API_KEY alone, with or without a base URL, reads running" do
      assert start(Map.put(@base, "ANTHROPIC_API_KEY", @key)) ==
               %{"agent_id" => id(), "state" => "running"}

      assert start(%{"ANTHROPIC_API_KEY" => "sk-ant-api03-k"})["state"] == "running"
    end

    test "AUTH_TOKEN alone does not run: channels are unavailable" do
      obs = start(Map.put(@base, "ANTHROPIC_AUTH_TOKEN", @key))
      refute obs["state"] == "running"
      assert obs["state"] == "needs_login"
      assert obs["detail"] =~ @channels_off
    end

    test "both set does not run: channels are unavailable (Moore's mutant)" do
      env = @base |> Map.put("ANTHROPIC_AUTH_TOKEN", @key) |> Map.put("ANTHROPIC_API_KEY", @key)
      obs = start(env)
      refute obs["state"] == "running"
      assert obs["detail"] =~ @channels_off
    end

    test "no credential still reads needs_login at the login step" do
      assert start(%{})["detail"] == "login"
    end
  end

  defp set_model!(agent, model) do
    agent = Repo.reload!(agent)
    metadata = put_in(agent.metadata, ["usage", "model"], model)
    agent |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  # The env of the next agent.start / agent.restart this agent's host got.
  # Never prints the payload: a timeout fails with a fixed message.
  defp pushed_env(pid, agent_id), do: pushed(pid, agent_id)["env"] || %{}

  defp pushed(pid, agent_id) do
    receive do
      {:trace, ^pid, :receive, {:agent_host_push, event, %{"agent_id" => ^agent_id} = payload}}
      when event in ["agent.start", "agent.restart"] ->
        payload
    after
      3_000 -> flunk("no agent.start or agent.restart reached the fake host")
    end
  end

  defp id, do: "01a290c5-0000-7000-8000-000000000002"

  defp start(env) do
    state = %{
      agents: %{},
      completed: MapSet.new(),
      claude_logged_in: MapSet.new(),
      claude_login: :ok,
      conditions: %{},
      report_after_ms: 60_000,
      endpoint: nil,
      features: ["claude_login"],
      reconciler: nil
    }

    payload = %{"agent_id" => id(), "harness" => "claude_code", "env" => env}
    {:noreply, state} = FakeHost.handle_info({:agent_host_push, "agent.start", payload}, state)
    FakeHost.observation(id(), state.agents[id()], state)
  end
end
