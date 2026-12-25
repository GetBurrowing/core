defmodule Platform.Social.WorkersDatabaseTest do
  @moduledoc """
  Social's own timer workers while the database is away (task 01a2aa81), in the
  three real faults of `Platform.DatabaseFaults`: the same process afterwards, one
  line logged, its timer armed, and its next turn asks the database again.
  """
  use Platform.DataCase, async: false

  import Platform.DatabaseFaults

  alias Platform.Social.{AnalyticsSync, ClipPublish, EpisodeDiscovery, PublishRetry}
  alias Platform.Social.WeeklyNoteSweep
  alias Platform.Social.Trends.Refresher

  @moduletag :capture_log

  # They wait for their regular turn (`BackgroundSweep.turn/2`).
  @regular [
    {PublishRetry, [interval_ms: 60_000]},
    {ClipPublish, [interval_ms: 60_000, boot_sweep: false, timers: true]}
  ]

  # They have a retry of their own (`BackgroundSweep.run/3`).
  @retrying [
    {EpisodeDiscovery, [boot_sweep: false, interval_ms: 60_000], :sweep},
    {AnalyticsSync, [start: true, boot_sweep: false, interval_ms: 60_000], :sweep},
    {WeeklyNoteSweep, [start: true, boot_sweep: false, interval_ms: 60_000], :sweep},
    {Refresher, [], :refresh}
  ]

  # They work when they are asked to, not by a timer.
  @not_by_timer [Platform.Social.RenderTaskSupervisor, Platform.Social.RenderQueue]

  defp start!(worker, arg) do
    {:ok, pid} = GenServer.start(worker, arg)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  test "every background child is covered here, or doesn't work by a timer" do
    covered = Enum.map(@regular, &elem(&1, 0)) ++ Enum.map(@retrying, &elem(&1, 0))

    assert Enum.sort(covered ++ @not_by_timer) ==
             Enum.sort(Platform.Social.Application.background_ids())
  end

  for {worker, arg} <- @regular, fault <- [:refused, :shut_down, :pool_gone] do
    test "#{inspect(worker)} outlives #{fault}" do
      pid = start!(unquote(worker), unquote(arg))
      turn = turn!(pid, :sweep, unquote(fault))

      assert turn.down == nil
      assert turn.state == turn.before
      assert turn.timers == [{:sweep, 60_000}]
      assert [{:warning, line}] = turn.lines
      assert line =~ "[#{inspect(unquote(worker))}] database away"
      assert turn!(pid, :sweep).queries > 0
    end
  end

  for {worker, arg, message} <- @retrying, fault <- [:refused, :shut_down, :pool_gone] do
    test "#{inspect(worker)} outlives #{fault}" do
      arg = [sweep: fn -> Platform.Repo.query!("SELECT 1") end] ++ unquote(arg)
      pid = start!(unquote(worker), arg)
      turn = turn!(pid, unquote(message), unquote(fault))

      assert turn.down == nil
      assert [{unquote(message), _ms}] = turn.timers
      assert [{:warning, line}] = turn.lines
      assert line =~ "[#{inspect(unquote(worker))}] sweep failed exception="
      assert turn!(pid, unquote(message)).queries > 0
    end
  end

  # The regular sweep finds the window that closed in the outage.
  test "a window that closes while the database is away ends nothing" do
    pid = start!(ClipPublish, interval_ms: 60_000, boot_sweep: false, timers: true)
    turn = turn!(pid, {:window_closed, DateTime.utc_now()}, :pool_gone)
    assert turn.down == nil
    assert turn.state.armed == nil
    assert [{:warning, _}] = turn.lines
  end
end
