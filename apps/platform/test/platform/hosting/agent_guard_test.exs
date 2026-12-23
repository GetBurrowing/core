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

  # Task 01a29e21. Mutants these name:
  #
  #   * never wait after a silent call -> "calls given up after 260 s" goes red;
  #   * an answer does not end the run -> "an answer in another conversation" goes red;
  #   * an answer that began while the call waited is not looked at -> "an answer while
  #     the call waited" goes red;
  #   * quick failures are silent calls -> "ten quick failures" goes red;
  #   * the run never ends by itself -> "a quiet minute" goes red;
  #   * the run begins with the last silent call -> "calls given up after 120 s" goes
  #     red;
  #   * the call counts toward the 60 -> "a silent call costs nothing" goes red.
  describe "an agent whose calls get no answer" do
    test "the defaults: 5 s is silent, a line within 300 s, 60 s of quiet end a run" do
      Application.delete_env(:platform, AgentGuard)
      cfg = AgentGuard.config()

      assert {cfg[:silent_ms], cfg[:silent_line_ms], cfg[:silent_quiet_ms]} ==
               {5_000, 300_000, 60_000}
    end

    test "calls given up after 260 s: the agent waits after one, 180 s, not paused", %{
      agent: agent
    } do
      guard!()
      before = Repo.reload!(agent)
      log = capture_log(fn -> silent!(agent, 0, 260) end)
      assert log =~ "agent_guard waiting agent=#{agent.id} silent_ms=260000 wait_s=180"
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}

      move_clock!(260 + 179)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}

      # It ends by itself, and with it the run: an answered call, then a short one.
      move_clock!(260 + 180)
      assert {:ok, call} = AgentGuard.admit(agent)
      AgentGuard.counted(call)
      silent!(agent, 440, 100)
      assert {:ok, _} = AgentGuard.admit(agent)
      assert Repo.reload!(agent) == before
    end

    test "the wait has the code the gateway gave", %{agent: agent} do
      guard!()
      silent!(agent, 0, 260, :gateway_provider_unavailable)
      assert AgentGuard.admit(agent) == {:error, {:waiting, :gateway_provider_unavailable}}
    end

    test "calls given up after 120 s: the agent waits after two", %{agent: agent} do
      guard!()
      silent!(agent, 0, 120)
      assert {:ok, _} = AgentGuard.admit(agent)
      silent!(agent, 121, 120)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
    end

    test "an answer in another conversation between two of them: no wait", %{agent: agent} do
      guard!()
      silent!(agent, 0, 120)
      answered!(agent, 121)
      silent!(agent, 122, 120)
      assert {:ok, _} = AgentGuard.admit(agent)

      # Control: the answer began a new run, and one more call is too many.
      silent!(agent, 243, 120)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
    end

    test "an answer while the call waited: no wait after this one, but after the next", %{
      agent: agent
    } do
      guard!()
      {:ok, call} = AgentGuard.admit(agent)
      answered!(agent, 100)
      move_clock!(260)
      AgentGuard.unanswered(call, 260_000)
      assert {:ok, _} = AgentGuard.admit(agent)

      silent!(agent, 261, 260)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
    end

    test "ten quick failures are no silent calls; one of 5 s is", %{agent: agent} do
      guard!(silent_line_ms: 9_000)
      for second <- 0..45//5, do: silent!(agent, second, 4)
      assert {:ok, _} = AgentGuard.admit(agent)

      silent!(agent, 50, 5)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
    end

    test "failed/2 is never a silent call", %{agent: agent} do
      guard!(silent_ms: 0, silent_line_ms: 0)
      fail!(agent, 10)
      assert {:ok, call} = AgentGuard.admit(agent)
      AgentGuard.unanswered(call, 1)
      assert AgentGuard.admit(agent) == {:error, {:waiting, nil}}
    end

    test "a quiet minute between two of them begins a new run", %{agent: agent} do
      for {gap, waits?} <- [{61, false}, {60, true}] do
        AgentGuard.clear(agent.id)
        guard!()
        silent!(agent, 0, 120)
        silent!(agent, 120 + gap, 120)
        assert match?({:error, {:waiting, _}}, AgentGuard.admit(agent)) == waits?, inspect(gap)
      end
    end

    test "a silent call that ends during the wait does not start another", %{agent: agent} do
      guard!()
      {:ok, late} = AgentGuard.admit(agent)
      silent!(agent, 0, 260)
      move_clock!(300)
      AgentGuard.unanswered(late, 300_000)
      move_clock!(440)
      assert {:ok, _} = AgentGuard.admit(agent)
    end

    test "a silent call costs nothing: not one of the 60 a minute, but a failed one", %{
      agent: agent
    } do
      guard!(max_failed: 200)

      for _ <- 1..160 do
        {:ok, call} = AgentGuard.admit(agent)
        assert AgentGuard.unanswered(call, 100) == :ok
        # The first verdict is final.
        AgentGuard.unanswered(call, 260_000)
      end

      assert {guard_count(agent), failed_count(agent)} == {0, 160}
      refute AgentGuard.paused?(Repo.reload!(agent))
      assert {:ok, _} = AgentGuard.admit(agent)
    end

    test "clear/1 and the prune drop the run and the last answer", %{agent: agent} do
      rows = fn ->
        for what <- [:silent, :answered], do: length(:ets.lookup(AgentGuard, {what, agent.id}))
      end

      guard!()
      answered!(agent, 0)
      silent!(agent, 1, 100)
      assert rows.() == [1, 1]
      AgentGuard.clear(agent.id)
      assert rows.() == [0, 0]

      answered!(agent, 0)
      silent!(agent, 1, 100)
      move_clock!(3_600)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert rows.() == [1, 1]
      move_clock!(3_702)
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert rows.() == [0, 0]
    end

    test "without the table nothing crashes", %{agent: agent} do
      guard!()
      {:ok, call} = AgentGuard.admit(agent)
      :ets.delete(AgentGuard)

      try do
        assert AgentGuard.answering(call) == :ok
        assert AgentGuard.unanswered(call, 260_000) == :ok
      after
        pid = Process.whereis(AgentGuard)
        GenServer.stop(AgentGuard)
        wait_for_restart(pid)
      end
    end

    # One call from `second` on that nobody answered for `seconds`.
    defp silent!(agent, second, seconds, code \\ nil) do
      move_clock!(second)
      {:ok, call} = AgentGuard.admit(agent)
      move_clock!(second + seconds)
      assert AgentGuard.unanswered(call, seconds * 1_000, code) == :ok
    end

    defp answered!(agent, second) do
      move_clock!(second)
      {:ok, call} = AgentGuard.admit(agent)
      assert AgentGuard.answering(call) == :ok
      AgentGuard.counted(call)
    end
  end

  # Task 01a29e90. Mutants these name:
  #
  #   * read, add up and write back one list -> "charges that end together" goes
  #     red;
  #   * no reference in the row's key -> the same test goes red with the clock
  #     standing still;
  #   * add up before the row is in -> "the last of the charges" goes red;
  #   * the prune leaves the rows -> "rows older than the window" goes red;
  #   * `clear/1` leaves them -> "clear/1 and resume/2" goes red.
  describe "one row per charge" do
    @charges Platform.Hosting.AgentGuard.Charges
    @no_limit 1_000_000_000

    test "charges that end together all stay in the window", %{agent: agent} do
      for clock <- [:running, :still], count <- [60, 200], run <- 1..10 do
        AgentGuard.clear(agent.id)

        if clock == :still,
          do: guard!(max_millicredits: @no_limit),
          else: Application.put_env(:platform, AgentGuard, max_millicredits: @no_limit)

        # All different, so a lost one cannot be hidden by another.
        amounts = Enum.map(1..count, &(&1 * &1 + run))
        assert charge_together(agent, amounts) == List.duplicate(:ok, count)

        assert AgentGuard.window_spend(agent.id) == Enum.sum(amounts),
               inspect({clock, count, run})
      end

      refute AgentGuard.paused?(Repo.reload!(agent))
    end

    @tag :capture_log
    test "the last of the charges that pass the limit together pauses the agent", %{agent: agent} do
      for count <- [60, 200], _run <- 1..10 do
        amounts = Enum.to_list(1..count)
        guard!(max_millicredits: Enum.sum(amounts) - 1)

        assert Enum.any?(charge_together(agent, amounts), &match?({:paused, _}, &1))
        assert %{"paused_reason" => "spend"} = Repo.reload!(agent).metadata["usage"]

        {:ok, _} = AgentGuard.resume(TenancyFixtures.root_admin!(), Repo.reload!(agent))
        assert AgentGuard.window_spend(agent.id) == 0
      end
    end

    test "rows older than the window do not count, and the prune drops them", %{agent: agent} do
      {other, _} = metered_agent!(user!("other"), "Bea")
      on_exit(fn -> AgentGuard.clear(other.id) end)

      guard!()
      AgentGuard.record(agent, 7)
      AgentGuard.record(other, 11)
      move_clock!(300)
      AgentGuard.record(agent, 20)

      move_clock!(600)
      assert AgentGuard.window_spend(agent.id) == 27
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      assert charges(agent) == [7, 20]

      move_clock!(601)
      assert AgentGuard.window_spend(agent.id) == 20
      assert charges(agent) == [7, 20]
      {:noreply, _} = AgentGuard.handle_info(:prune, %{})
      # Also of an agent that makes no more calls.
      assert {charges(agent), charges(other)} == {[20], []}
      assert AgentGuard.window_spend(agent.id) == 20
    end

    test "clear/1 and resume/2 remove an agent's rows, and nobody else's", %{agent: agent} do
      {other, _} = metered_agent!(user!("other"), "Bea")
      on_exit(fn -> AgentGuard.clear(other.id) end)
      guard!()
      AgentGuard.record(other, 11)

      for amount <- [1, 2], do: AgentGuard.record(agent, amount)
      assert charges(agent) == [1, 2]
      AgentGuard.clear(agent.id)
      assert charges(agent) == []

      AgentGuard.record(agent, 3)
      assert {:ok, _} = AgentGuard.resume(TenancyFixtures.root_admin!(), agent)
      assert {charges(agent), charges(other)} == {[], [11]}
    end

    test "a charge of nothing leaves no row, and a limit already passed still pauses", %{
      agent: agent
    } do
      guard!(max_millicredits: 10)
      assert AgentGuard.record(agent, 0) == :ok
      assert charges(agent) == []
      assert {:paused, _} = AgentGuard.record(agent, 11)
      assert {:paused, _} = AgentGuard.record(agent, 0)
      assert charges(agent) == [11]
    end

    test "10,000 charges of one agent add up", %{agent: agent} do
      guard!(max_millicredits: @no_limit)
      for amount <- 1..10_000, do: assert(AgentGuard.record(agent, amount) == :ok)
      assert AgentGuard.window_spend(agent.id) == 50_005_000
    end

    test "without the table, and after a restart of the guard, nothing crashes", %{agent: agent} do
      guard!(max_millicredits: 10)
      AgentGuard.record(agent, 5)

      :ets.delete(@charges)
      assert AgentGuard.window_spend(agent.id) == 0
      assert AgentGuard.record(agent, 9) == :ok
      assert AgentGuard.record(agent, 9) == :ok
      assert {:paused, _} = AgentGuard.record(agent, 11)
      assert AgentGuard.clear(agent.id) == :ok

      pid = Process.whereis(AgentGuard)
      GenServer.stop(AgentGuard)
      wait_for_restart(pid)
      assert AgentGuard.window_spend(agent.id) == 0
      assert AgentGuard.record(agent, 9) == :ok
      assert charges(agent) == [9]
      assert AgentGuard.window_spend(agent.id) == 9
    end

    defp charges(agent),
      do: @charges |> :ets.match({{agent.id, :_, :_}, :"$1"}) |> List.flatten()

    # `record/2` of every amount at the same moment, each in its own process.
    defp charge_together(agent, amounts) do
      tasks =
        for amount <- amounts do
          Task.async(fn ->
            receive do: (:go -> AgentGuard.record(agent, amount))
          end)
        end

      for task <- tasks, do: send(task.pid, :go)
      Task.await_many(tasks, 60_000)
    end
  end

  test "first_this_minute?/1 is true once a minute, and the prune drops its rows" do
    guard!()
    :ets.match_delete(AgentGuard, {{:logged, :_, :_}, :_})
    logged = fn -> length(:ets.match(AgentGuard, {{:logged, :test, :"$1"}, :_})) end

    assert AgentGuard.first_this_minute?(:test)
    refute AgentGuard.first_this_minute?(:test)
    move_clock!(60)
    assert AgentGuard.first_this_minute?(:test)
    assert logged.() == 2
    move_clock!(180)
    {:noreply, _} = AgentGuard.handle_info(:prune, %{})
    assert logged.() == 0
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
