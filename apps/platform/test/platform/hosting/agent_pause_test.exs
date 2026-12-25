defmodule Platform.Hosting.AgentPauseTest do
  @moduledoc """
  How long the spending guard's pause lasts and who ends it (task 01a2ad97): 10
  minutes, then 60, then until an install admin resumes the agent.

  Mutants these name: a pause without a step up -> "a loop"; the count lost at a
  restart -> "a restart"; every call that passes the limit takes a step -> "calls that
  pass the limit together"; the clock time alone -> "a clock that is set".
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures

  alias Platform.Hosting.{AgentGuard, AgentPause}
  alias Platform.TenancyFixtures

  @minute 60

  setup do
    link!()
    guard!()
    {agent, runtime} = metered_agent!(user!("owner"), "Ada")
    on_exit(fn -> forget!(agent) end)
    %{agent: agent, runtime: runtime}
  end

  defp fresh(agent), do: Repo.reload!(agent)
  defp status(agent), do: agent |> fresh() |> AgentPause.status()
  defp usage(agent), do: fresh(agent).metadata["usage"]

  # One call of a loop: it goes on as long as the guard lets it.
  defp loop(agent, calls \\ 0) do
    case AgentGuard.admit(fresh(agent)) do
      {:ok, call} ->
        AgentGuard.counted(call)
        loop(agent, calls + 1)

      {:error, :agent_paused} ->
        calls
    end
  end

  describe "the steps" do
    test "10 minutes, then 60, then until an admin", %{agent: agent} do
      {:ok, _} = AgentGuard.trip(agent, "requests")
      assert status(agent) == {:until, 10 * @minute * 1000}

      move_clock!(10 * @minute - 1)
      assert AgentGuard.admit(fresh(agent)) == {:error, :agent_paused}
      move_clock!(10 * @minute)
      assert {:ok, _} = AgentGuard.admit(fresh(agent))
      assert status(agent) == :none

      {:ok, _} = AgentGuard.trip(agent, "spend")
      assert status(agent) == {:until, 60 * @minute * 1000}
      move_clock!(70 * @minute)
      assert {:ok, _} = AgentGuard.admit(fresh(agent))

      {:ok, _} = AgentGuard.trip(agent, "spend")
      assert status(agent) == :until_admin
      move_clock!(30 * 24 * 60 * @minute)
      assert AgentGuard.admit(fresh(agent)) == {:error, :agent_paused}
    end

    test "a loop gets through the limit three times, and no more, before an admin must act",
         %{agent: agent} do
      # Every 5 seconds for a whole day.
      calls =
        for second <- 0..(24 * 3600)//5, reduce: 0 do
          calls ->
            move_clock!(second)
            calls + loop(agent)
        end

      assert calls == 3 * 60
      assert status(agent) == :until_admin
    end

    test "spend counts from 0 after a pause, and is bounded the same way", %{agent: agent} do
      spent =
        for second <- 0..(6 * 3600)//30, reduce: 0 do
          spent ->
            move_clock!(second)

            case AgentGuard.admit(fresh(agent)) do
              {:ok, call} ->
                AgentGuard.counted(call)
                AgentGuard.record(fresh(agent), 1_000)
                spent + 1_000

              _ ->
                spent
            end
        end

      # Each time the call that passes the 5000.
      assert spent == 3 * 6_000
    end

    test "after an hour without a pause it starts at the first step again", %{agent: agent} do
      for {gap, minutes} <- [{60 * @minute, 10}, {60 * @minute - 1, 60}] do
        forget!(agent)
        {:ok, _} = AgentPause.resume(agent)
        move_clock!(0)
        {:ok, _} = AgentGuard.trip(agent, "requests")
        # Counted from the END of the pause.
        move_clock!(10 * @minute + gap)
        assert {:ok, _} = AgentGuard.admit(fresh(agent))
        {:ok, _} = AgentGuard.trip(agent, "requests")
        assert status(agent) == {:until, minutes * @minute * 1000}, inspect(gap)
      end
    end

    test "an admin can end any of them, and the next is a first one", %{agent: agent} do
      admin = TenancyFixtures.root_admin!()

      for step <- 1..3 do
        for earlier <- 1..step//1, earlier < step do
          {:ok, _} = AgentGuard.trip(agent, "requests")
          move_clock!(earlier * 70 * @minute)
          :ok = AgentPause.finish(agent.id)
        end

        {:ok, _} = AgentGuard.trip(agent, "requests")
        assert usage(agent)["pause"]["step"] == step
        assert AgentGuard.resume(user!("member"), fresh(agent)) == {:error, :forbidden}
        assert {:ok, resumed} = AgentGuard.resume(admin, fresh(agent))
        assert AgentPause.status(resumed) == :none

        {:ok, _} = AgentGuard.trip(agent, "requests")
        assert usage(agent)["pause"]["step"] == 1
        {:ok, _} = AgentGuard.resume(admin, fresh(agent))
        move_clock!(0)
      end
    end

    test "calls that pass the limit together begin one pause", %{agent: agent} do
      stale = fresh(agent)
      log = capture_log(fn -> for _ <- 1..5, do: {:ok, _} = AgentGuard.trip(stale, "spend") end)

      assert usage(agent)["pause"]["step"] == 1
      assert length(String.split(log, "agent_guard paused")) == 2
      # The exact reason is for the log.
      assert log =~ "reason=spend step=1"
    end

    test "a call from before the pause that ends just after it takes no step", %{agent: agent} do
      {:ok, _} = AgentGuard.trip(agent, "spend")
      move_clock!(9 * @minute)
      # A long call admitted before the pause, charged during it.
      _ = AgentGuard.record(fresh(agent), 6_000)
      move_clock!(10 * @minute)
      _ = AgentGuard.record(fresh(agent), 1)

      assert status(agent) == :none
      assert AgentGuard.window_spend(agent.id) == 0
      assert usage(agent)["last_pause"]["step"] == 1
    end

    test "two agents don't count towards each other", %{agent: agent} do
      {other, _} = metered_agent!(user!("owner"), "Bo")
      on_exit(fn -> forget!(other) end)

      {:ok, _} = AgentGuard.trip(agent, "requests")
      move_clock!(10 * @minute)
      :ok = AgentPause.finish(agent.id)

      assert loop(other) == 60
      assert usage(other)["pause"]["step"] == 1
      assert status(agent) == :none
    end

    test "an agent that left credits isn't paused", %{agent: agent} do
      metadata = put_in(agent.metadata, ["usage", "mode"], "subscription")
      agent |> Platform.Agents.Agent.changeset(%{metadata: metadata}) |> Repo.update!()
      assert AgentGuard.trip(agent, "spend") == {:error, :not_on_credits}
      refute Map.has_key?(usage(agent), "paused_at")
    end

    test "a pause from before this rule still needs an admin", %{agent: agent} do
      metadata = put_in(agent.metadata, ["usage", "paused_at"], "2026-12-01T10:00:00Z")
      agent |> Platform.Agents.Agent.changeset(%{metadata: metadata}) |> Repo.update!()
      assert status(agent) == :until_admin
      assert AgentPause.finish(agent.id) == :ok
      assert AgentGuard.admit(fresh(agent)) == {:error, :agent_paused}
    end
  end

  describe "a restart and the clocks" do
    test "a restart keeps the pause, its end and the count", %{agent: agent} do
      {:ok, _} = AgentGuard.trip(agent, "requests")
      move_clock!(4 * @minute)
      forget!(agent)
      assert status(agent) == {:until, 6 * @minute * 1000}

      move_clock!(10 * @minute)
      :ok = AgentPause.finish(agent.id)
      move_clock!(20 * @minute)
      forget!(agent)
      {:ok, _} = AgentGuard.trip(agent, "requests")
      assert status(agent) == {:until, 60 * @minute * 1000}

      # Down for longer than the pause and the hour after it.
      forget!(agent)
      move_clock!((20 + 60 + 61) * @minute)
      assert loop(agent) == 60
      assert usage(agent)["pause"]["step"] == 1
    end

    test "a clock that is set while core runs changes nothing", %{agent: agent} do
      start = Application.fetch_env!(:platform, AgentGuard)[:now_ms].()

      clocks = fn wall_minutes, real_minutes ->
        guard!(
          at_minute: wall_minutes,
          monotonic_ms: fn -> start + real_minutes * 60_000 end
        )
      end

      for jump <- [-300, 300] do
        clocks.(0, 0)
        {:ok, _} = AgentGuard.trip(agent, "requests")
        clocks.(jump + 9, 9)
        assert status(agent) == {:until, 60_000}, inspect(jump)
        clocks.(jump + 10, 10)
        assert {:ok, _} = AgentGuard.admit(fresh(agent))

        # Nor does it make the agent look rested, or not.
        clocks.(jump * 2, 30)
        {:ok, _} = AgentGuard.trip(agent, "requests")
        assert usage(agent)["pause"]["step"] == 2, inspect(jump)
        {:ok, _} = AgentPause.resume(agent)
        forget!(agent)
      end
    end

    test "a clock set back over a restart makes a pause at most as long as it was given",
         %{agent: agent} do
      {:ok, _} = AgentGuard.trip(agent, "requests")
      forget!(agent)
      guard!(at_minute: -600)
      assert status(agent) == {:until, 10 * @minute * 1000}
    end

    test "every node reads the same end from the row", %{agent: agent} do
      {:ok, _} = AgentGuard.trip(agent, "requests")
      assert usage(agent)["pause"]["until"] =~ "T12:10:30"
      move_clock!(3 * @minute)
      here = status(agent)
      # Another node has never seen this pause.
      :ets.delete(AgentGuard, {:pause_end, agent.id})
      assert status(agent) == here
    end
  end

  describe "the install's admins" do
    setup do
      previous = Application.fetch_env(:platform, :usage_notices_async)
      test_pid = self()
      Application.put_env(:platform, :usage_notices_async, false)

      Application.put_env(:platform, :agent_paused_notify, fn user_id, note ->
        send(test_pid, {:notified, user_id, note})
      end)

      on_exit(fn ->
        Application.delete_env(:platform, :agent_paused_notify)

        case previous do
          {:ok, value} -> Application.put_env(:platform, :usage_notices_async, value)
          :error -> Application.delete_env(:platform, :usage_notices_async)
        end
      end)
    end

    test "get one notification for the third pause, and none before", %{agent: agent} do
      admin = TenancyFixtures.root_admin!()
      _member = user!("member")

      for minutes <- [70, 140] do
        {:ok, _} = AgentGuard.trip(agent, "spend")
        move_clock!(minutes * @minute)
        :ok = AgentPause.finish(agent.id)
      end

      refute_received {:notified, _, _}

      for _ <- 1..3, do: {:ok, _} = AgentGuard.trip(agent, "spend")
      assert status(agent) == :until_admin

      admin_id = admin.id
      assert_received {:notified, ^admin_id, note}
      assert note.body == "Ada is paused until you resume it."
      assert note.url == "/admin#agent-usage"
      refute_received {:notified, _, _}
    end
  end

  test "the admin page's row says when it goes on", %{agent: agent} do
    {:ok, _} = AgentGuard.trip(agent, "spend")
    move_clock!(2 * @minute + 5)

    assert AgentPause.admin_line(fresh(agent)) ==
             "Ada is paused: it did a lot in a short time. It goes on by itself in about 8 minutes."

    move_clock!(9 * @minute + 30)
    assert AgentPause.admin_line(fresh(agent)) =~ "in about 1 minute."

    for minutes <- [70, 140] do
      move_clock!(minutes * @minute)
      :ok = AgentPause.finish(agent.id)
      {:ok, _} = AgentGuard.trip(agent, "spend")
    end

    assert AgentPause.admin_line(fresh(agent)) ==
             "Ada is paused: it did a lot in a short time. It goes on when you resume it."
  end

  describe "the alarm that an agent doesn't react" do
    setup %{agent: agent, runtime: runtime} do
      now = Application.fetch_env!(:platform, AgentGuard)[:now_ms].()
      at = fn minutes -> DateTime.from_unix!(now + minutes * 60_000, :millisecond) end

      deadline = fn sent, deadline ->
        AgentPause.alarm_deadline(runtime.runtime_id, at.(sent), at.(deadline))
      end

      %{agent: agent, at: at, deadline: deadline}
    end

    test "stands still during a pause", %{agent: agent, at: at, deadline: deadline} do
      assert deadline.(-3, 2) == at.(2)
      {:ok, _} = AgentGuard.trip(agent, "spend")

      # Sent 3 minutes before the pause: 2 of its 5 are left, but never less than 5.
      assert deadline.(-3, 2) == at.(15)
      # 80 of 90 minutes gone: the other 10 after the pause.
      assert deadline.(-80, 10) == at.(20)
      # Sent during the pause.
      move_clock!(4 * @minute)
      assert deadline.(4, 9) == at.(15)

      # The same once it is over, written down or not.
      move_clock!(10 * @minute)
      assert deadline.(-80, 10) == at.(20)
      :ok = AgentPause.finish(agent.id)
      assert deadline.(-80, 10) == at.(20)

      # What was sent or answered after it, and what was due before it, is as before.
      assert deadline.(11, 16) == at.(16)
      assert deadline.(-90, -1) == at.(-1)
    end

    test "waits while nobody can say when it ends", %{agent: agent, deadline: deadline} do
      for minutes <- [70, 140] do
        {:ok, _} = AgentGuard.trip(agent, "spend")
        move_clock!(minutes * @minute)
        :ok = AgentPause.finish(agent.id)
      end

      {:ok, _} = AgentGuard.trip(agent, "spend")
      assert deadline.(141, 146) == :paused
    end

    test "knows nothing of a runtime without an agent", %{at: at} do
      assert AgentPause.alarm_deadline(nil, at.(0), at.(5)) == at.(5)
      assert AgentPause.alarm_deadline("nobody", at.(0), at.(5)) == at.(5)
    end
  end
end
