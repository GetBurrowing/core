defmodule Platform.Goals.WorkersDatabaseTest do
  @moduledoc """
  Goals' own timer worker while the database is away (task 01a2aa81), in the three
  real faults of `Platform.DatabaseFaults`.
  """
  use Platform.DataCase, async: false

  import Platform.DatabaseFaults
  import Platform.GoalsFixtures

  alias Platform.Goals.Clock.Scheduler

  @moduletag :capture_log

  test "every background child is covered here" do
    assert Platform.Goals.Application.background_ids() == [Scheduler]
  end

  test "core says where it hangs, without naming it" do
    places = Platform.BackgroundWorkers.places([:goals])

    running =
      for {id, _, _, _} <- Supervisor.which_children(Platform.Goals.Application.Supervisor),
          do: id

    assert for({:goals, id, "its module's own" <> _} <- places, do: id) == running
  end

  for fault <- [:refused, :shut_down, :pool_gone] do
    test "the clock's scheduler outlives #{fault}" do
      enable_goals!()
      {:ok, pid} = GenServer.start(Scheduler, interval_ms: 60_000)
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      turn = turn!(pid, :tick, unquote(fault))
      assert turn.down == nil
      assert turn.state == turn.before
      assert turn.timers == [{:tick, 60_000}]
      assert [{:warning, line}] = turn.lines
      assert line =~ "[#{inspect(Scheduler)}] database away"
      assert turn!(pid, :tick).queries > 0
    end
  end
end
