defmodule Platform.Hosting.AgentGuardTest do
  @moduledoc """
  The per-agent runaway-loop guard for metered agents (task 01a22e24 stage
  3): spend over the window and requests over the per-minute cap pause the
  agent in its metadata; only an install admin resumes it.
  """
  use Platform.DataCase, async: false

  import Platform.AgentUsageFixtures

  alias Platform.Hosting.AgentGuard
  alias Platform.TenancyFixtures

  setup do
    previous = Application.get_env(:platform, AgentGuard)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, AgentGuard, previous),
        else: Application.delete_env(:platform, AgentGuard)
    end)

    link!()
    {agent, _} = metered_agent!(user!("owner"))
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    %{agent: agent}
  end

  test "defaults are 600 s, 5000 millicredits, 60 requests a minute" do
    Application.delete_env(:platform, AgentGuard)
    cfg = AgentGuard.config()
    assert cfg[:window_s] == 600
    assert cfg[:max_millicredits] == 5_000
    assert cfg[:max_requests_per_min] == 60
  end

  test "spend past the window maximum pauses the agent; the next call is refused", %{agent: agent} do
    Application.put_env(:platform, AgentGuard, max_millicredits: 100)

    assert AgentGuard.admit(agent) == :ok
    assert AgentGuard.record(agent, 60) == :ok
    refute AgentGuard.paused?(Repo.reload!(agent))
    assert AgentGuard.window_spend(agent.id) == 60

    assert {:paused, paused} = AgentGuard.record(agent, 60)
    assert AgentGuard.paused?(paused)

    assert %{"paused_at" => _, "paused_reason" => "spend", "mode" => "metered"} =
             Repo.reload!(agent).metadata["usage"]

    assert AgentGuard.admit(Repo.reload!(agent)) == {:error, :agent_paused}
  end

  test "requests past the per-minute cap pause the agent", %{agent: agent} do
    Application.put_env(:platform, AgentGuard, max_requests_per_min: 3)

    for _ <- 1..3, do: assert(AgentGuard.admit(agent) == :ok)
    assert AgentGuard.admit(agent) == {:error, :agent_paused}
    assert %{"paused_reason" => "requests"} = Repo.reload!(agent).metadata["usage"]
  end

  test "only an install admin resumes; resume clears the pause and the window", %{agent: agent} do
    Application.put_env(:platform, AgentGuard, max_millicredits: 10)
    {:paused, _} = AgentGuard.record(agent, 50)
    agent = Repo.reload!(agent)

    assert AgentGuard.resume(user!("member"), agent) == {:error, :forbidden}
    assert AgentGuard.paused?(Repo.reload!(agent))

    assert {:ok, resumed} = AgentGuard.resume(TenancyFixtures.root_admin!(), agent)
    refute AgentGuard.paused?(resumed)
    assert resumed.metadata["usage"]["model"] == "fake-claude"
    assert AgentGuard.window_spend(agent.id) == 0
    assert AgentGuard.admit(resumed) == :ok
  end
end
