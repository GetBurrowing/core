defmodule Platform.CodeMode.RuntimeFullOccupancyTest do
  @moduledoc """
  Task 01a299ec stage 1: a looping guest is stopped at its wall limit even
  when guests loop on EVERY tokio worker wasmex has.

  Up to wasmex 0.15.1 the epoch ticker, the clock that interrupts guests, was
  a task on those same workers. With a guest on each of them it never ran, so
  no guest was interrupted and each looped on until its fuel ran out.
  `Platform.CodeMode.Permits` normally keeps one worker free, which made that
  rare (about 1 round in 80) instead of impossible. This test takes the free
  worker away, so on such a version it fails every time and not now and then.

  async: false by necessity: it replaces the node's real gate.
  """

  use ExUnit.Case, async: false

  alias Platform.CodeMode.Limits
  alias Platform.CodeMode.Permits
  alias Platform.CodeMode.Runtime

  @wall_ms 1_000
  # Runtime's @timeout_grace_ms.
  @grace_ms 500
  # As in RuntimeContentionTest: Store, instance and setup calls.
  @setup_slack_ms 300
  # 1e11 fuel per guest. The fastest host measured burns about 2.3e7 per ms,
  # so fuel cannot end a guest before about 4.3 s, long past wall + grace. It
  # is finite so that a red run gives the workers back within seconds.
  @fuel_per_ms 100_000_000
  # How long a guest that was not interrupted may take to burn that fuel.
  @drain_ms 60_000

  setup do
    {:ok, _} = Runtime.compiled()
    assert await_free_gate(@drain_ms), "guests from an earlier test hold #{inspect_gate()}"

    previous = Application.get_env(:platform, Permits)
    workers = Permits.native_workers()
    restart_gate(Keyword.put(previous || [], :size, workers))

    on_exit(fn ->
      free? = await_free_gate(@drain_ms)
      held = inspect_gate()
      restart_gate(previous)
      assert free?, "guests still held permits #{@drain_ms} ms after the test: #{held}"
    end)

    %{workers: workers}
  end

  test "guests on every native worker still stop at their wall limit", %{workers: workers} do
    assert %{size: ^workers} = Permits.status()
    limits = %{Limits.get() | fuel_per_ms: @fuel_per_ms}

    results =
      1..workers
      |> Enum.map(fn i -> Task.async(fn -> loop(i, limits) end) end)
      |> Task.await_many(@drain_ms)

    report = Enum.map_join(results, "\n", &inspect/1)

    for r <- results do
      # Without this the test would not have taken every worker.
      assert r.ran, "guest #{r.guest} never got a permit\n#{report}"
      assert {:error, "timeout", _} = r.outcome

      assert r.idle_after_ms <= @grace_ms,
             "guest #{r.guest} looped on for #{r.idle_after_ms} ms after its run returned " <>
               "(grace #{@grace_ms} ms)\n#{report}"

      assert r.took_ms <= @wall_ms + @grace_ms + @setup_slack_ms,
             "guest #{r.guest} returned after #{r.took_ms} ms (wall #{@wall_ms} + grace " <>
               "#{@grace_ms} + setup #{@setup_slack_ms})\n#{report}"
    end
  end

  defp loop(i, limits) do
    me = self()
    started = now()

    outcome =
      Runtime.run("while (true) {}", nil,
        limits: limits,
        wall_ms: @wall_ms,
        on_store: &send(me, {:store, &1})
      )

    returned = now()

    store =
      receive do
        {:store, store} -> store
      after
        0 -> nil
      end

    %{
      guest: i,
      outcome: outcome,
      ran: store != nil,
      took_ms: returned - started,
      idle_after_ms: idle_after(store, returned)
    }
  end

  defp idle_after(nil, _returned), do: 0

  defp idle_after(store, returned) do
    :ok = Runtime.notify_when_idle(store, self(), :idle)

    receive do
      :idle -> now() - returned
    end
  end

  defp restart_gate(env) do
    :ok = Supervisor.terminate_child(Platform.Supervisor, Permits)

    if env,
      do: Application.put_env(:platform, Permits, env),
      else: Application.delete_env(:platform, Permits)

    {:ok, _pid} = Supervisor.restart_child(Platform.Supervisor, Permits)
  end

  defp await_free_gate(ms) do
    cond do
      match?(%{held: 0, waiting: 0}, Permits.status()) -> true
      ms <= 0 -> false
      true -> Process.sleep(20) && await_free_gate(ms - 20)
    end
  end

  defp inspect_gate, do: inspect(Permits.status())
  defp now, do: System.monotonic_time(:millisecond)
end
