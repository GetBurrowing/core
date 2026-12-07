defmodule Platform.Social.DbStallSupervisionTest do
  @moduledoc """
  A database that is unreachable for a few seconds must not take Social's
  supervisor down (task 01a2522c stage 1).

  The fault is the REAL Repo, not a mock: this case is a plain
  `ExUnit.Case` that never checks out a sandbox connection, so every Repo
  call a worker makes raises `DBConnection.OwnershipError` (the sandbox is
  in `:manual` mode, see core's `test_helper.exs`). Nothing global is
  stubbed, so nothing leaks to other async tests.

  Each case starts its own `:one_for_one` supervisor with DEFAULT restart
  limits (3 restarts in 5 s), mirroring `Platform.Social.Application.start/2`,
  around one uniquely named worker, then watches it for 5 s. A worker whose
  boot sweep hits the Repo unrescued crashes on every (re)start, spends the
  budget in milliseconds, and the supervisor exits `shutdown`: that is the
  production failure, and these cases are RED on a tree that still has it.

  The `boot_delay_ms`, `retry_base_ms`, `boot_sweep`, `interval_ms` and
  `notify` options are the names the fix introduces; a tree without the fix
  ignores the ones it does not know. Once the fix lands, each case must ALSO
  assert the fault was exercised (at least 4
  `{:background_sweep_failed, worker, exception_module}` notifications in
  5 s), so a green cannot come from a worker that simply never swept. That
  assertion is added by the stage that lands the fix, not here: on a tree
  without the fix it would be red for a reason other than the one this file
  exists to prove.
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Platform.Social.{AnalyticsSync, EpisodeDiscovery, WeeklyNoteSweep}
  alias Platform.Social.Trends.Refresher

  @window_ms 5_000

  # The fix's option names; ignored by a tree that does not know them.
  @fast [boot_delay_ms: 10, retry_base_ms: 50]

  test "EpisodeDiscovery survives a DB that refuses every call" do
    name = unique(:episode_discovery)

    opts =
      [name: name, profile_ids: [], boot_sweep: true, interval_ms: 3_600_000, notify: self()] ++
        @fast

    assert_supervisor_survives(
      {EpisodeDiscovery, opts},
      name,
      EpisodeDiscovery,
      DBConnection.OwnershipError,
      0
    )
  end

  test "AnalyticsSync survives a DB that refuses every call" do
    name = unique(:analytics_sync)
    opts = [name: name, start: true, boot_sweep: true, notify: self()] ++ @fast

    assert_supervisor_survives(
      {AnalyticsSync, opts},
      name,
      AnalyticsSync,
      DBConnection.OwnershipError,
      0
    )
  end

  test "WeeklyNoteSweep survives a DB that refuses every call" do
    name = unique(:weekly_note_sweep)
    opts = [name: name, start: true, boot_sweep: true, notify: self()] ++ @fast

    assert_supervisor_survives(
      {WeeklyNoteSweep, opts},
      name,
      WeeklyNoteSweep,
      DBConnection.OwnershipError,
      0
    )
  end

  # NOT RED-provable on a tree without the fix: `Trends.Refresher.start_link/1`
  # drops its options there, registers the fixed name `Trends.Refresher` (which
  # the running Social application already holds) and refreshes only under the
  # GLOBAL `config :social, :trends, enabled: true`, which an async test cannot
  # set without leaking into every other test. The stage that gives
  # `start_link/1` its options (`:name`, `:notify`, `:boot_delay_ms`, `:sweep`)
  # removes the skip and makes this case reach the Repo per instance.
  @tag :refresher_after_seam
  @tag skip: "needs the per-instance Trends.Refresher options the fix adds"
  test "Trends.Refresher survives a DB that refuses every call" do
    name = unique(:trends_refresher)

    opts =
      [
        name: name,
        notify: self(),
        sweep: fn -> Platform.Repo.all(Platform.Social.Profile) end
      ] ++ @fast

    assert_supervisor_survives(
      {Refresher, opts},
      name,
      Refresher,
      DBConnection.OwnershipError,
      0
    )
  end

  # T2: the failure the incident log shows, a pool checkout timeout, injected
  # through the per-instance `:sweep` seam (never app env).
  @checkout_timeout "connection not available and request was dropped from queue after 15000ms"

  defp connection_error, do: fn -> raise DBConnection.ConnectionError, @checkout_timeout end

  test "EpisodeDiscovery keeps retrying through a pool checkout timeout" do
    name = unique(:episode_discovery_conn)

    opts =
      [name: name, profile_ids: [], boot_sweep: true, interval_ms: 3_600_000, notify: self()] ++
        @fast ++ [sweep: connection_error()]

    assert_supervisor_survives(
      {EpisodeDiscovery, opts},
      name,
      EpisodeDiscovery,
      DBConnection.ConnectionError,
      4
    )
  end

  test "AnalyticsSync keeps retrying through a pool checkout timeout" do
    name = unique(:analytics_sync_conn)

    opts =
      [name: name, start: true, boot_sweep: true, notify: self()] ++
        @fast ++ [sweep: connection_error()]

    assert_supervisor_survives(
      {AnalyticsSync, opts},
      name,
      AnalyticsSync,
      DBConnection.ConnectionError,
      4
    )
  end

  defp unique(tag), do: :"#{inspect(__MODULE__)}.#{tag}.#{System.unique_integer([:positive])}"

  # Default limits on purpose: the same `Supervisor.start_link(children,
  # strategy: :one_for_one, ...)` call `Platform.Social.Application.start/2`
  # makes, without a name so async cases cannot collide. The worker is added
  # with `start_child/2` so its FIRST pid is known exactly, even if it crashes
  # before this process could look its name up. `min_failures` is the number
  # of `{:background_sweep_failed, worker, exception}` notifications the
  # window must deliver, so a green cannot come from a worker that never swept.
  defp assert_supervisor_survives(spec, worker_name, worker, exception, min_failures) do
    Process.flag(:trap_exit, true)
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    on_exit(fn -> stop_quietly(sup) end)

    {:ok, first} = Supervisor.start_child(sup, spec)
    worker_ref = Process.monitor(first)

    deadline = System.monotonic_time(:millisecond) + @window_ms
    failures = watch(sup, worker, deadline, [])

    assert Process.alive?(sup), "supervisor is dead after #{@window_ms} ms"

    refute_received {:DOWN, ^worker_ref, :process, ^first, _},
                    "worker #{inspect(worker_name)} (#{inspect(first)}) died and was restarted"

    assert Process.whereis(worker_name) == first

    assert length(failures) >= min_failures,
           "expected >= #{min_failures} failed sweeps in #{@window_ms} ms " <>
             "(the fault was not exercised), got #{length(failures)}"

    assert Enum.all?(failures, &(&1 == exception)),
           "unexpected failure kinds: #{inspect(Enum.uniq(failures))}"
  end

  # Collects failure notifications until the deadline; flunks if the
  # supervisor exits first.
  defp watch(sup, worker, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:EXIT, ^sup, reason} ->
        flunk(
          "supervisor died within #{@window_ms} ms of a DB fault: ** (EXIT) #{inspect(reason)}"
        )

      {:background_sweep_failed, ^worker, exception} ->
        watch(sup, worker, deadline, [exception | acc])
    after
      remaining -> acc
    end
  end

  defp stop_quietly(sup) do
    if Process.alive?(sup), do: Supervisor.stop(sup, :shutdown)
  catch
    :exit, _ -> :ok
  end
end
