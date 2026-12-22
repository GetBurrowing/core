defmodule Platform.Hosting.AgentGuardTest do
  @moduledoc """
  The per-agent runaway-loop guard for metered agents (task 01a22e24 stage
  3): spend over the window and requests over the per-minute cap pause the
  agent in its metadata; only an install admin resumes it.
  """
  use Platform.DataCase, async: false

  import Platform.AgentGuardFixtures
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

    assert {:ok, _call} = AgentGuard.admit(agent)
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

    for _ <- 1..3, do: assert({:ok, _call} = AgentGuard.admit(agent))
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
    assert {:ok, _call} = AgentGuard.admit(resumed)
  end

  # Task 01a29bff. Mutants these name:
  #
  #   * give back to the current minute -> "a call given back after its minute"
  #     goes red;
  #   * lower the count without taking the call's row -> "the first verdict is
  #     final" goes red;
  #   * `clear/1` leaves the call rows -> "resume/2 while a call is running"
  #     goes red.
  describe "a call's verdict" do
    test "61 counted calls in a minute pause the agent; the refused one is not counted", %{
      agent: agent
    } do
      guard!()

      for _ <- 1..60 do
        assert {:ok, call} = AgentGuard.admit(agent)
        assert AgentGuard.counted(call) == :ok
      end

      # The guard is full now, and still not past its limit.
      assert guard_count(agent) == 60
      refute AgentGuard.paused?(Repo.reload!(agent))
      assert AgentGuard.admit(agent) == {:error, :agent_paused}
      assert %{"paused_reason" => "requests"} = Repo.reload!(agent).metadata["usage"]
      # The refused call was never sent.
      assert guard_count(agent) == 60
    end

    test "160 failed calls leave no count", %{agent: agent} do
      guard!()

      for _ <- 1..160 do
        assert {:ok, call} = AgentGuard.admit(agent)
        assert AgentGuard.failed(call) == :ok
      end

      assert guard_count(agent) == 0
      refute AgentGuard.paused?(Repo.reload!(agent))
    end

    test "a call given back after its minute lowers that minute, not the new one", %{agent: agent} do
      guard!()
      {:ok, early} = AgentGuard.admit(agent)
      {:ok, _} = AgentGuard.admit(agent)

      guard!(at_minute: 1)
      {:ok, _} = AgentGuard.admit(agent)
      AgentGuard.failed(early)
      assert guard_count(agent, 0) == 1
      assert guard_count(agent, 1) == 1
    end

    test "a call given back after the prune changes nothing and makes no counter", %{agent: agent} do
      guard!()
      {:ok, late} = AgentGuard.admit(agent)

      guard!(at_minute: 2)
      {:ok, _} = AgentGuard.admit(agent)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert guard_count(agent, 0) == nil
      assert AgentGuard.failed(late) == :ok
      assert guard_count(agent, 0) == nil
      assert guard_count(agent, 2) == 1
    end

    test "the prune drops a call nobody gave a verdict after an hour", %{agent: agent} do
      guard!()
      {:ok, _} = AgentGuard.admit(agent)
      calls = fn -> :ets.match(AgentGuard, {{:call, agent.id, :_}, :"$1"}) end

      guard!(at_minute: 60)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert length(calls.()) == 1

      guard!(at_minute: 61)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert calls.() == []
    end

    test "the first verdict is final", %{agent: agent} do
      guard!()
      [failed, counted, _running] = for _ <- 1..3, do: elem(AgentGuard.admit(agent), 1)

      AgentGuard.failed(failed)
      assert guard_count(agent) == 2
      AgentGuard.failed(failed)
      AgentGuard.counted(failed)
      assert guard_count(agent) == 2

      AgentGuard.counted(counted)
      AgentGuard.failed(counted)
      assert guard_count(agent) == 2
    end

    test "resume/2 while a call is running: its failure does not lower the new count", %{
      agent: agent
    } do
      guard!(max_requests_per_min: 1)
      {:ok, before} = AgentGuard.admit(agent)
      assert AgentGuard.admit(agent) == {:error, :agent_paused}
      {:ok, agent} = AgentGuard.resume(TenancyFixtures.root_admin!(), Repo.reload!(agent))

      {:ok, _} = AgentGuard.admit(agent)
      assert guard_count(agent) == 1
      AgentGuard.failed(before)
      assert guard_count(agent) == 1
    end

    test "without the table a call is admitted and its verdicts do nothing", %{agent: agent} do
      guard!()
      {:ok, before} = AgentGuard.admit(agent)

      # Its owner starts again, with a new table, only when it is stopped below.
      :ets.delete(AgentGuard)
      assert {:ok, call} = AgentGuard.admit(agent)
      assert AgentGuard.failed(call) == :ok
      assert AgentGuard.counted(call) == :ok

      pid = Process.whereis(AgentGuard)
      GenServer.stop(AgentGuard)
      wait_for_restart(pid)
      assert AgentGuard.failed(before) == :ok
      assert guard_count(agent) == nil
      assert {:ok, _} = AgentGuard.admit(agent)
      assert guard_count(agent) == 1
    end
  end

  defp wait_for_restart(old, tries \\ 200) do
    pid = Process.whereis(AgentGuard)

    cond do
      is_pid(pid) and pid != old and :ets.whereis(AgentGuard) != :undefined ->
        :ok

      tries > 0 ->
        Process.sleep(10)
        wait_for_restart(old, tries - 1)
    end
  end
end
