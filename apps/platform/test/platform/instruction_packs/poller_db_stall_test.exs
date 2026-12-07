defmodule Platform.InstructionPacks.PollerDbStallTest do
  @moduledoc """
  A database that is unreachable for a few seconds must not crash-loop the
  instruction pack poller (task 01a2522c stage 1).

  The fault is the REAL Repo: this case never checks out a sandbox
  connection, so `Installer.consent_snapshot/0` -> `Sharing.get/0` raises
  `DBConnection.OwnershipError` (the sandbox is in `:manual` mode). Nothing
  global is stubbed.

  The poller runs under a test-local `:one_for_one` supervisor with DEFAULT
  restart limits (3 restarts in 5 s), the same budget `Platform.Supervisor`
  gives it in production. A poller that polls at once on every (re)start,
  unrescued, spends that budget in milliseconds and the supervisor exits
  `shutdown`.

  `async: false` because the poller registered the fixed name
  `Platform.InstructionPacks.Poller` before the fix; it is passed explicitly
  as `:name`. The case also asserts at least 4
  `{:background_sweep_failed, Poller, DBConnection.OwnershipError}`
  notifications in the window, so a green cannot come from a poller that
  never polled.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Platform.InstructionPacks.Poller

  @window_ms 5_000

  test "Poller survives a DB that refuses every call" do
    Process.flag(:trap_exit, true)
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one)
    on_exit(fn -> stop_quietly(sup) end)

    opts = [name: Poller, interval: 50, boot_delay_ms: 10, notify: self()]
    {:ok, first} = Supervisor.start_child(sup, {Poller, opts})
    worker_ref = Process.monitor(first)

    deadline = System.monotonic_time(:millisecond) + @window_ms
    failures = watch(sup, deadline, [])

    assert Process.alive?(sup), "supervisor is dead after #{@window_ms} ms"

    refute_received {:DOWN, ^worker_ref, :process, ^first, _},
                    "poller (#{inspect(first)}) died and was restarted"

    assert Process.whereis(Poller) == first

    assert length(failures) >= 4,
           "expected >= 4 failed polls in #{@window_ms} ms (the fault was not exercised), " <>
             "got #{length(failures)}"

    assert Enum.all?(failures, &(&1 == DBConnection.OwnershipError))
  end

  # Collects failure notifications until the deadline; flunks if the
  # supervisor exits first.
  defp watch(sup, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:EXIT, ^sup, reason} ->
        flunk(
          "supervisor died within #{@window_ms} ms of a DB fault: ** (EXIT) #{inspect(reason)}"
        )

      {:background_sweep_failed, Poller, exception} ->
        watch(sup, deadline, [exception | acc])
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
