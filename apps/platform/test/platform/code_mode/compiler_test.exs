defmodule Platform.CodeMode.CompilerTest do
  @moduledoc "Code mode's wasm is compiled after the first answer, or for whoever needs it first."

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Platform.CodeMode.Compiler

  # A compiler whose work takes until the test says so.
  defp start!(result \\ {:ok, :compiled}) do
    test = self()

    compile = fn ->
      send(test, {:compiling, self()})

      receive do
        :done -> if is_function(result), do: result.(), else: result
      end
    end

    start_supervised!({Compiler, name: __MODULE__.Compiler, compile: compile})
  end

  defp answer!, do: :telemetry.execute([:bandit, :request, :stop], %{}, %{})

  # Mutants: compiles in its start, never compiles by itself, stays attached -> red.
  test "nothing is compiled before the first answer, and once after it" do
    pid = start!()
    refute_receive {:compiling, _}, 200
    answer!()
    answer!()
    assert_receive {:compiling, ^pid}
    send(pid, :done)
    assert Compiler.compiled(pid) == {:ok, :compiled}
    refute_receive {:compiling, _}, 100
    refute Enum.any?(:telemetry.list_handlers([]), &(&1.id == {Compiler, pid}))
  end

  # Mutants: an error instead of the wait, or one compilation for each -> red.
  test "runs that need it earlier wait for one compilation" do
    pid = start!()
    waiting = for _ <- 1..5, do: Task.async(fn -> Compiler.compiled(pid) end)
    assert_receive {:compiling, ^pid}
    Process.sleep(100)
    assert Enum.all?(waiting, &(Task.yield(&1, 0) == nil))
    send(pid, :done)
    assert Enum.all?(Task.await_many(waiting), &(&1 == {:ok, :compiled}))
    refute_receive {:compiling, _}, 100
  end

  # Mutant: the process ends with it, and after some tries the whole node -> red.
  test "a compilation that fails is one run's error, and the next run tries again" do
    pid = start!(fn -> raise "no room" end)

    log =
      capture_log(fn ->
        for _ <- 1..2 do
          run = Task.async(fn -> catch_error(Compiler.compiled(pid)) end)
          assert_receive {:compiling, ^pid}
          send(pid, :done)
          assert %RuntimeError{message: "no room"} = Task.await(run)
        end
      end)

    assert Process.alive?(pid)
    assert log =~ "compiling the wasm failed: no room"
  end

  test "without the process the caller compiles, as in an eval" do
    assert {:ok, {_engine, _module}} = Compiler.compiled(__MODULE__.Nobody)
  end

  test "the node has one" do
    assert is_pid(Process.whereis(Compiler))
  end
end
