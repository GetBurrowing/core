defmodule Platform.Hosting.AgentGuardTest do
  @moduledoc """
  The per-agent runaway-loop guard for metered agents (task 01a22e24 stage
  3): spend over the window and requests over the per-minute cap pause the
  agent in its metadata; only an install admin resumes it.
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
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

    # Mutant: a missing table lets a call through -> red.
    test "without the table no call is admitted, and nothing raises", %{agent: agent} do
      guard!()
      {:ok, before} = AgentGuard.admit(agent)

      # Its owner starts again, with a new table, only when it is stopped below.
      :ets.delete(AgentGuard)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
      refute AgentGuard.paused?(Platform.Repo.reload!(agent))
      assert AgentGuard.failed(before) == :ok
      assert AgentGuard.counted(before) == :ok
      assert AgentGuard.record(agent, 1) == :ok
      assert AgentGuard.window_spend(agent.id) == 0
      assert AgentGuard.clear(agent.id) == :ok

      pid = Process.whereis(AgentGuard)
      GenServer.stop(AgentGuard)
      wait_for_restart(pid)
      assert AgentGuard.failed(before) == :ok
      assert guard_count(agent) == nil
      assert {:ok, _} = AgentGuard.admit(agent)
      assert guard_count(agent) == 1
    end
  end

  # Mutants these name:
  #
  #   * pause the agent at the failed limit -> "at the limit the agent waits"
  #     goes red;
  #   * keep the failed counter when the wait begins -> the same test goes red;
  #   * let a refused call extend the wait, or count toward the 60 -> "calls
  #     during the wait" goes red;
  #   * look at the wait before the pause -> "an agent both paused and waiting"
  #     goes red;
  #   * count successful calls as failed ones -> "successful calls" goes red.
  describe "an agent whose calls keep failing" do
    test "the defaults: 1000 in 300 s, then 180 s; three people's 870 do not reach it", %{
      agent: agent
    } do
      Application.delete_env(:platform, AgentGuard)
      cfg = AgentGuard.config()
      assert {cfg[:max_failed], cfg[:failed_window_s], cfg[:failed_wait_s]} == {1_000, 300, 180}

      guard!()
      fail!(agent, 870)
      assert {:ok, _} = AgentGuard.admit(agent)

      fail!(agent, 129)
      assert {:ok, last} = AgentGuard.admit(agent)
      AgentGuard.failed(last)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
    end

    test "at the limit the agent waits, is never paused, and starts at 0 after it", %{
      agent: agent
    } do
      guard!(max_failed: 5)
      before = Repo.reload!(agent)

      log = capture_log(fn -> fail!(agent, 5, :out_of_credits) end)
      assert log =~ "agent_guard waiting agent=#{agent.id} failed=5 wait_s=180"
      assert AgentGuard.admit(agent) == {:error, {:waiting, :out_of_credits}}

      move_clock!(179)
      assert AgentGuard.admit(agent) == {:error, {:waiting, :out_of_credits}}
      assert Repo.reload!(agent) == before

      # Nobody resumed it. Still the same 5 minutes, and the count is at 0.
      move_clock!(180)
      fail!(agent, 4)
      assert {:ok, last} = AgentGuard.admit(agent)
      AgentGuard.failed(last)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
    end

    test "calls failed in the step before do not count", %{agent: agent} do
      guard!(max_failed: 5)
      fail!(agent, 4)
      move_clock!(300)
      fail!(agent, 4)
      assert {:ok, _} = AgentGuard.admit(agent)
    end

    test "calls during the wait do not make it longer and count nowhere", %{agent: agent} do
      guard!(max_failed: 5)
      {:ok, running} = AgentGuard.admit(agent)
      fail!(agent, 5)
      assert guard_count(agent) == 1

      for second <- 0..179 do
        move_clock!(second)
        for _ <- 1..3, do: assert({:error, {:waiting, nil}} = AgentGuard.admit(agent))
      end

      # One that was running when the wait began, and fails during it.
      AgentGuard.failed(running)
      for minute <- 1..2, do: assert(guard_count(agent, minute) == nil)
      move_clock!(180)
      assert {:ok, _} = AgentGuard.admit(agent)
      assert guard_count(agent, 3) == 1
    end

    test "calls failing at the same time start one wait and log it once", %{agent: agent} do
      guard!(max_failed: 10, max_requests_per_min: 1_000)

      for _round <- 1..50 do
        calls = for _ <- 1..40, do: elem(AgentGuard.admit(agent), 1)

        log =
          capture_log(fn ->
            tasks =
              for call <- calls do
                Task.async(fn ->
                  receive do: (:go -> AgentGuard.failed(call))
                end)
              end

            for task <- tasks, do: send(task.pid, :go)
            Task.await_many(tasks)
          end)

        assert length(String.split(log, "agent_guard waiting")) == 2
        assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
        AgentGuard.clear(agent.id)
      end
    end

    test "an agent both paused and waiting reads as paused, and stays so after the wait", %{
      agent: agent
    } do
      guard!(max_failed: 1)
      fail!(agent, 1)
      {:ok, paused} = AgentGuard.trip(agent, "requests")
      assert AgentGuard.admit(paused) == {:error, :agent_paused}

      move_clock!(180)
      assert AgentGuard.admit(Repo.reload!(agent)) == {:error, :agent_paused}
    end

    test "successful calls, and ones refused by the 60, are not failed calls", %{agent: agent} do
      guard!(max_failed: 1, max_requests_per_min: 3)

      for _ <- 1..3 do
        assert {:ok, call} = AgentGuard.admit(agent)
        AgentGuard.counted(call)
        AgentGuard.failed(call)
      end

      # `agent` as it was read before the pause: only a wait could refuse it
      # differently now.
      assert AgentGuard.admit(agent) == {:error, :agent_paused}
      assert AgentGuard.admit(agent) == {:error, :agent_paused}
    end

    test "clear/1, resume/2 and a restart of the guard end the wait", %{agent: agent} do
      guard!(max_failed: 1)
      waits = fn -> AgentGuard.admit(agent) == {:error, {:waiting, nil}} end

      fail!(agent, 1)
      assert waits.()
      AgentGuard.clear(agent.id)
      refute waits.()

      fail!(agent, 1)
      assert waits.()
      {:ok, _} = AgentGuard.resume(TenancyFixtures.root_admin!(), agent)
      refute waits.()

      fail!(agent, 1)
      assert waits.()
      pid = Process.whereis(AgentGuard)
      GenServer.stop(AgentGuard)
      wait_for_restart(pid)
      refute waits.()
    end

    test "clear/1 and the prune drop failed counts and waits that are over", %{agent: agent} do
      left = fn -> :ets.match(AgentGuard, {{:"$1", agent.id, :_}, :_}) |> List.flatten() end
      wait = fn -> :ets.lookup(AgentGuard, {:wait, agent.id}) end

      guard!(max_failed: 2)
      fail!(agent, 1)
      assert :failed in left.()
      AgentGuard.clear(agent.id)
      assert left.() == []

      fail!(agent, 3)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert [_] = wait.()
      move_clock!(180)
      fail!(agent, 1)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert :failed in left.()
      fail!(agent, 1)
      move_clock!(600)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      refute :failed in left.()
      assert wait.() == []
    end
  end

  # `count` calls of `agent` that failed; the ones refused while it waits do not
  # get that far.
  defp fail!(agent, count, code \\ nil) do
    for _ <- 1..count do
      with {:ok, call} <- AgentGuard.admit(agent), do: AgentGuard.failed(call, code)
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
