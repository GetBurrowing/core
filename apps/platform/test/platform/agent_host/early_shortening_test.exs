defmodule Platform.AgentHost.EarlyShorteningTest do
  @moduledoc """
  Who starts with `CLAUDE_CODE_AUTO_COMPACT_WINDOW` (task 01a2ac7d): a Claude
  agent on credits, and only on a host whose hello says that it hands the agent
  its unanswered messages afterwards (`compact_catch_up`). Without that, a
  history shortened in the middle of an answer loses the reply.

  This test process is the agent host.
  """
  use Platform.DataCase, async: false

  import Platform.AgentUsageFixtures

  alias Platform.AgentHost
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.{NativeAgents, NativeLogin}

  @window "CLAUDE_CODE_AUTO_COMPACT_WINDOW"

  setup do
    link_codex!()
    %{owner: user!("owner")}
  end

  defp started(agent, features) do
    :ok = Reconciler.host_joined(self(), %{"profile" => "contained", "features" => features})
    :ok = AgentHost.start_agent(agent)
    agent_id = agent.id
    assert_receive {:agent_host_push, "agent.start", %{"agent_id" => ^agent_id} = payload}
    payload
  end

  test "on a host with the hook, as a setting and not as a secret", %{owner: owner} do
    {agent, _} = metered_agent!(owner, "Ada")
    payload = started(agent, ["claude_login", "compact_catch_up"])
    assert payload["env"][@window] == "100000"
    assert @window in payload["settings"]
  end

  test "not on an older host", %{owner: owner} do
    {agent, _} = metered_agent!(owner, "Ada")
    payload = started(agent, ["claude_login"])
    refute is_map_key(payload["env"], @window)
    refute @window in payload["settings"]
    # Control: the rest of a credits agent's start is there.
    assert payload["env"]["ENABLE_TOOL_SEARCH"] == "true"
  end

  test "not for Codex on credits, nor for an agent on a person's own plan", %{owner: owner} do
    {codex, _} = metered_codex_agent!(owner, "Cy")
    refute is_map_key(started(codex, ["compact_catch_up"])["env"], @window)

    # With a key of the person's own saved, and used.
    Application.put_env(:platform, :native_agent_login, "api_key")
    on_exit(fn -> Application.delete_env(:platform, :native_agent_login) end)
    {:ok, own, _} = NativeAgents.create(owner.id, %{name: "Own", harness: "claude_code"})
    key = "sk-ant-api03-CANARY01a2ac7d" <> String.duplicate("x", 40)
    :ok = NativeLogin.put_api_key(owner.id, own, key)
    assert started(own, ["compact_catch_up"])["env"] == %{"ANTHROPIC_API_KEY" => key}
  end
end
