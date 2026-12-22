defmodule Platform.AgentHost.DeletedAgentsTest do
  @moduledoc """
  Task 01a29e24 stage 1: deleting an agent tells the agent host to stop it.

  The host is a real `PlatformWeb.AgentHostSocket` connection joined from the
  test, so a stop is asserted as the push the daemon would receive.
  """
  use PlatformWeb.ChannelCase, async: false

  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Repo
  alias PlatformWeb.ControlCenter.AgentData

  @token "agent-host-token-01a29e24-deleted"

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, @token)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "deleted-agents-#{n}@example.com",
        name: "Deleted agents #{n}",
        oidc_sub: "oidc-deleted-agents-#{n}"
      })

    %{owner: owner}
  end

  defp native!(owner, harness \\ "claude_code") do
    n = System.unique_integer([:positive])
    {:ok, agent, runtime} = NativeAgents.create(owner.id, %{name: "Hosted #{n}", harness: harness})
    {agent, runtime}
  end

  defp join_host!(agents) do
    {:ok, socket} =
      connect(PlatformWeb.AgentHostSocket, %{},
        connect_info: %{x_headers: [{"x-agent-host-token", @token}]}
      )

    {:ok, _reply, channel} = subscribe_and_join(socket, "agent_host:control", %{})
    ref = push(channel, "host.inventory", %{"profile" => "contained", "agents" => agents})
    assert_reply ref, :ok
    channel
  end

  defp reported(%Agent{id: id}, state), do: %{"agent_id" => id, "state" => state}

  describe "deleting an agent this install runs" do
    for harness <- ["claude_code", "codex", "openai_compatible"],
        state <- ["running", "starting", "crashed", "stopped"] do
      test "a delete sends agent.stop for a #{state} #{harness} agent", %{owner: owner} do
        {agent, _runtime} = native!(owner, unquote(harness))
        join_host!([reported(agent, unquote(state))])
        # The join itself stops an agent that is up and should not be.
        if unquote(state) != "stopped", do: assert_push("agent.stop", _, 1_000)

        assert :ok = AgentData.delete_agent(agent)

        assert_push "agent.stop", %{"agent_id" => stopped}, 1_000
        assert stopped == agent.id
        refute_push "agent.stop", _
        assert Repo.get(Agent, agent.id) == nil
      end
    end
  end
end
