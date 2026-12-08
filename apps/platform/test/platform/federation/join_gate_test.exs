defmodule Platform.Federation.JoinGateTest do
  use ExUnit.Case, async: true

  alias Platform.Federation.JoinGate

  defp runtime_id, do: "join-gate-#{System.unique_integer([:positive])}"

  # A live process that acquires `id` and holds it until told to stop.
  defp spawn_holder(id, now_ms \\ System.monotonic_time(:millisecond)) do
    test_pid = self()

    pid =
      spawn(fn ->
        send(test_pid, {:acquired, self(), JoinGate.acquire(id, now_ms)})

        receive do
          :release ->
            JoinGate.release(id)
            send(test_pid, {:released, self()})
        end
      end)

    assert_receive {:acquired, ^pid, :ok}
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  test "a second acquire for the same runtime is refused while the first is held" do
    id = runtime_id()
    _holder = spawn_holder(id)

    assert JoinGate.acquire(id) == {:error, :in_flight}
  end

  test "different runtimes do not share a slot" do
    id = runtime_id()
    _holder = spawn_holder(id)

    assert JoinGate.acquire(runtime_id()) == :ok
  end

  test "the holder's release frees the slot" do
    id = runtime_id()
    holder = spawn_holder(id)

    send(holder, :release)
    assert_receive {:released, ^holder}

    assert JoinGate.acquire(id) == :ok
  end

  test "release by a process that does not hold the slot is a no-op" do
    id = runtime_id()
    _holder = spawn_holder(id)

    assert JoinGate.release(id) == :ok
    assert JoinGate.acquire(id) == {:error, :in_flight}
  end

  test "a slot whose holder died is taken over" do
    id = runtime_id()
    holder = spawn_holder(id)
    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}

    assert JoinGate.acquire(id) == :ok
    assert [{^id, pid, _}] = :ets.lookup(JoinGate, id)
    assert pid == self()
  end

  test "a slot held by a live process ages out after 30 s" do
    id = runtime_id()
    now = System.monotonic_time(:millisecond)
    _holder = spawn_holder(id, now)

    assert JoinGate.acquire(id, now + 29_999) == {:error, :in_flight}
    assert JoinGate.acquire(id, now + 30_000) == :ok
    assert [{^id, pid, _}] = :ets.lookup(JoinGate, id)
    assert pid == self()
  end
end
