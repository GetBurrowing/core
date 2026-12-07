defmodule Platform.Social.DbStallSupervisionTest do
  @moduledoc """
  A database that is unreachable for a few seconds must not take Social's
  supervisor down (task 01a2522c).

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

  Each case also asserts the fault was exercised: at least 4
  `{:background_sweep_failed, worker, exception_module}` notifications in the
  window, so a green cannot come from a worker that simply never swept.

  T2 injects the incident's pool checkout timeout
  (`DBConnection.ConnectionError`) through each worker's per-instance `:sweep`
  seam. T3 pins "no hammering": no sweep inside the default boot delay, and a
  growing backoff. T4 pins that a success resets the backoff.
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
      4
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
      4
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
      4
    )
  end

  # Not RED-provable on the tree before the fix (task 01a2522c stage 1): there
  # `start_link/1` dropped its options, registered the fixed name the running
  # Social application already holds, and refreshed only under the GLOBAL
  # `config :social, :trends, enabled: true`. Now `:enabled` and `:sweep` are
  # per instance; `refresh/1` still refuses without the config, so the
  # real-Repo fault comes in through the seam.
  @tag :refresher_after_seam
  test "Trends.Refresher survives a DB that refuses every call" do
    name = unique(:trends_refresher)

    opts =
      [
        name: name,
        enabled: true,
        notify: self(),
        sweep: fn -> Platform.Repo.all(Platform.Social.Profile) end
      ] ++ @fast

    assert_supervisor_survives(
      {Refresher, opts},
      name,
      Refresher,
      DBConnection.OwnershipError,
      4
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

  # T3: no hammering. With the DEFAULT boot delay nothing sweeps in the first
  # second (kills a restored synchronous boot sweep or a zero boot delay).
  for {label, mod, extra} <- [
        {"EpisodeDiscovery", EpisodeDiscovery, [profile_ids: [], interval_ms: 3_600_000]},
        {"AnalyticsSync", AnalyticsSync, [start: true]},
        {"WeeklyNoteSweep", WeeklyNoteSweep, [start: true]},
        {"Trends.Refresher", Refresher, [enabled: true]}
      ] do
    @mod mod
    @extra extra
    test "#{label} does not sweep inside its default boot delay" do
      name = unique(:default_boot)
      parent = self()

      sweep = fn ->
        send(parent, :swept)
        raise DBConnection.ConnectionError, @checkout_timeout
      end

      opts = [name: name, boot_sweep: true, notify: self(), sweep: sweep] ++ @extra
      start_supervised!(Supervisor.child_spec({@mod, opts}, id: name))

      refute_receive {:background_sweep_failed, _, _}, 1_000
      refute_received :swept
    end
  end

  # T3: the backoff grows. Base 100 ms from `interval_ms: 100`: an exponential
  # backoff allows ~10 + 50..100 + 100..200 + 200..400 + 400..800 ms, so at most
  # 6 failures in 2 s; a flat or zero backoff gives 20 or more.
  for {label, mod, extra} <- [
        {"EpisodeDiscovery", EpisodeDiscovery, [profile_ids: []]},
        {"AnalyticsSync", AnalyticsSync, [start: true]}
      ] do
    @mod mod
    @extra extra
    test "#{label} backs off exponentially while the DB keeps failing" do
      name = unique(:backoff)

      opts =
        [
          name: name,
          boot_sweep: true,
          boot_delay_ms: 10,
          interval_ms: 100,
          notify: self(),
          sweep: connection_error()
        ] ++ @extra

      start_supervised!(Supervisor.child_spec({@mod, opts}, id: name))
      count = count_failures(@mod, System.monotonic_time(:millisecond) + 2_000, 0)

      assert count >= 3, "the fault was not exercised: #{count} failures in 2 s"
      assert count <= 6, "#{count} failures in 2 s: the backoff is not growing"
    end
  end

  # T4: a success resets. Three failures, then a success: the next sweep waits
  # the full `interval_ms` (not a backoff step), and the failure after it
  # retries at the FIRST backoff step (25..50 ms), not the fifth (400..800 ms).
  for {label, mod, extra} <- [
        {"EpisodeDiscovery", EpisodeDiscovery, [profile_ids: []]},
        {"AnalyticsSync", AnalyticsSync, [start: true]}
      ] do
    @mod mod
    @extra extra
    test "#{label} resets its backoff after a successful sweep" do
      name = unique(:reset)
      parent = self()
      calls = :counters.new(1, [])

      sweep = fn ->
        :counters.add(calls, 1, 1)
        n = :counters.get(calls, 1)
        send(parent, {:sweep_call, n, System.monotonic_time(:millisecond)})
        if n in [1, 2, 3, 5], do: raise(DBConnection.ConnectionError, @checkout_timeout)
        :ok
      end

      opts =
        [
          name: name,
          boot_sweep: true,
          boot_delay_ms: 10,
          retry_base_ms: 50,
          interval_ms: 1_500,
          notify: self(),
          sweep: sweep
        ] ++ @extra

      start_supervised!(Supervisor.child_spec({@mod, opts}, id: name))

      assert_receive {:sweep_call, 4, _}, 3_000
      refute_receive {:sweep_call, 5, _}, 1_000
      assert_receive {:sweep_call, 5, t5}, 2_000
      assert_receive {:sweep_call, 6, t6}, 1_000
      assert t6 - t5 < 300, "retry after a reset took #{t6 - t5} ms: the backoff was not reset"
    end
  end

  defp count_failures(worker, deadline, n) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:background_sweep_failed, ^worker, _} -> count_failures(worker, deadline, n + 1)
    after
      remaining -> n
    end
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
