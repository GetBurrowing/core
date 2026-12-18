defmodule Platform.AgentHost.FakeAgentHostTest do
  @moduledoc """
  The test fake agent host's `require_start` (task 01a289c9 stage 1): like
  the real host, a Claude login start for an agent never started is answered
  `failed`, and the same start after `agent.start` (or a ref-less
  `agent.restart`) answers a URL. Off by default.

  Mutants this pins: ignore `require_start` (the first assertion gets a URL);
  never record a start (the URL after `agent.start` goes missing).
  """
  use Platform.DataCase, async: false

  alias Platform.Accounts.User
  alias Platform.AgentHost
  alias Platform.Agents.NativeAgents
  alias Platform.FakeAgentHost
  alias Platform.Repo

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a289c9-s1")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "fake-agent-host-#{n}@example.com",
        name: "Fake agent host #{n}",
        oidc_sub: "oidc-fake-agent-host-#{n}"
      })

    {:ok, agent, _runtime} =
      NativeAgents.create(owner.id, %{name: "Clio#{n}", harness: "claude_code"})

    %{owner: owner, agent: agent}
  end

  test "require_start: failed for an unstarted agent, a URL after agent.start", %{
    owner: owner,
    agent: agent
  } do
    host = start_supervised!({FakeAgentHost, require_start: true})

    assert {:error, :refused} = AgentHost.claude_login_start(owner, agent, timeout: 2_000)
    assert FakeAgentHost.started(host) == []

    send(host, {:agent_host_push, "agent.start", %{"agent_id" => agent.id}})

    assert {:ok, url} = AgentHost.claude_login_start(owner, agent, timeout: 2_000)
    assert %URI{scheme: "https"} = URI.parse(url)
    assert FakeAgentHost.started(host) == [agent.id]
  end

  test "a ref-less agent.restart counts as a start; a ref'd one does not", %{
    owner: owner,
    agent: agent
  } do
    host = start_supervised!({FakeAgentHost, require_start: true})

    send(host, {:agent_host_push, "agent.restart", %{"agent_id" => agent.id, "ref" => "r1"}})
    assert {:error, :refused} = AgentHost.claude_login_start(owner, agent, timeout: 2_000)

    send(host, {:agent_host_push, "agent.restart", %{"agent_id" => agent.id}})
    assert {:ok, _url} = AgentHost.claude_login_start(owner, agent, timeout: 2_000)
  end

  test "off by default, and switchable with set_require_start/2", %{owner: owner, agent: agent} do
    host = start_supervised!(FakeAgentHost)

    assert {:ok, _url} = AgentHost.claude_login_start(owner, agent, timeout: 2_000)

    :ok = FakeAgentHost.set_require_start(host, true)
    assert {:error, :refused} = AgentHost.claude_login_start(owner, agent, timeout: 2_000)
  end
end
