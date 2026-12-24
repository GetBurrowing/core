defmodule Platform.CodeMode.AwaitFreePermitsTest do
  @moduledoc """
  Task 01a299ec stage 2: `Platform.CodeModeFixtures.await_free_permits!/2`,
  which keeps a guest that was not stopped from taking later tests down.
  Each case uses a gate of its own.
  """

  use ExUnit.Case, async: true

  alias Platform.CodeMode.Permits
  alias Platform.CodeModeFixtures

  setup do
    gate =
      start_supervised!({Permits, name: :"#{__MODULE__}.#{System.unique_integer()}", size: 1})

    %{gate: gate}
  end

  test "a stalled guest is waited for before the next test starts", %{gate: gate} do
    holder = hold_permit(gate, 300)
    assert %{held: 1} = Permits.status(gate)

    assert :ok = CodeModeFixtures.await_free_permits!(gate, 10_000)
    returned = System.monotonic_time(:millisecond)

    assert %{held: 0} = Permits.status(gate)
    assert returned >= Task.await(holder)
  end

  test "the wait gives up loudly at its bound", %{gate: gate} do
    hold_permit(gate, :infinity)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        CodeModeFixtures.await_free_permits!(gate, 100)
      end

    assert error.message =~ "still held permits after 100 ms"
    assert error.message =~ "held: 1"
  end

  # Holds the only permit for `ms`, then releases it and returns when.
  defp hold_permit(gate, ms) do
    me = self()

    task =
      Task.async(fn ->
        {:ok, permit} = Permits.acquire(gate, nil, System.monotonic_time(:millisecond) + 5_000)
        send(me, :held)
        Process.sleep(ms)
        released = System.monotonic_time(:millisecond)
        Permits.release(gate, permit)
        released
      end)

    assert_receive :held, 5_000
    task
  end
end
