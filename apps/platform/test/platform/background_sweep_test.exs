defmodule Platform.BackgroundSweepTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Platform.BackgroundSweep

  @draws 1_000

  describe "boot_delay/1" do
    test "stays within [base, 2 * base] over #{@draws} draws and actually varies" do
      draws = for _ <- 1..@draws, do: BackgroundSweep.boot_delay(1_000)

      assert Enum.min(draws) >= 1_000
      assert Enum.max(draws) <= 2_000
      assert length(Enum.uniq(draws)) > 1
    end

    test "is never zero unless the base is zero" do
      assert BackgroundSweep.boot_delay(0) == 0
      assert Enum.all?(1..@draws, fn _ -> BackgroundSweep.boot_delay(1) >= 1 end)
    end
  end

  describe "first_delay/2" do
    # Mutant: the interval itself -> red.
    test "is the second half of the interval, from the lowest draw to the highest" do
      assert BackgroundSweep.first_delay(300_000, fn _n -> 1 end) == 150_000
      assert BackgroundSweep.first_delay(300_000, fn n -> n end) == 300_000
      assert BackgroundSweep.first_delay(301, fn _n -> 1 end) == 151
      assert BackgroundSweep.first_delay(301, fn n -> n end) == 301
      assert BackgroundSweep.first_delay(1, fn n -> n end) == 1
    end
  end

  describe "turn/2" do
    test "returns the result, or :database_away with one line that names only the error" do
      assert BackgroundSweep.turn(:worker, fn -> :worked end) == {:ok, :worked}

      log =
        capture_log(fn ->
          assert :database_away =
                   BackgroundSweep.turn(__MODULE__, fn ->
                     raise DBConnection.ConnectionError, "secret"
                   end)
        end)

      assert log =~
               "[#{inspect(__MODULE__)}] database away, turn skipped " <>
                 "exception=DBConnection.ConnectionError"

      refute log =~ "secret"
    end

    test "raises everything else on with its own stack" do
      try do
        BackgroundSweep.turn(:worker, fn -> String.to_integer("x") end)
        flunk("nothing raised")
      rescue
        ArgumentError -> assert [{:erlang, :binary_to_integer, _, _} | _] = __STACKTRACE__
      end
    end

    test "hands a missing database out of a rescue, and nothing else" do
      away = %DBConnection.ConnectionError{message: "x"}
      assert catch_error(BackgroundSweep.pass_on_away(away, [])) == away
      assert BackgroundSweep.pass_on_away(%RuntimeError{}, []) == :ok
      assert BackgroundSweep.pass_on_away(:exit, :shutdown, []) == :ok
    end
  end

  describe "retry_delay/3" do
    test "stays within [d / 2, d] for d = base * 2^(failures - 1) over #{@draws} draws" do
      for failures <- 1..6 do
        d = 100 * Integer.pow(2, failures - 1)
        draws = for _ <- 1..@draws, do: BackgroundSweep.retry_delay(100, failures)

        assert Enum.min(draws) >= div(d, 2), "failures=#{failures} below #{div(d, 2)}"
        assert Enum.max(draws) <= d, "failures=#{failures} above #{d}"
      end
    end

    test "the upper bound grows monotonically with consecutive failures" do
      maxima =
        for failures <- 1..8 do
          Enum.max(for _ <- 1..@draws, do: BackgroundSweep.retry_delay(100, failures))
        end

      assert maxima == Enum.sort(maxima)
      assert List.last(maxima) > hd(maxima) * 32
    end

    test "is capped at max_ms, also after a very long outage" do
      for failures <- [10, 20, 1_000] do
        draws = for _ <- 1..@draws, do: BackgroundSweep.retry_delay(1_000, failures, 5_000)
        assert Enum.max(draws) <= 5_000
        assert Enum.min(draws) >= 2_500
      end

      assert Enum.all?(1..@draws, fn _ -> BackgroundSweep.retry_delay(60_000, 50) <= 300_000 end)
    end

    test "is never zero for a positive base" do
      assert Enum.all?(1..@draws, fn _ -> BackgroundSweep.retry_delay(50, 1) >= 25 end)
    end
  end

  describe "run/3" do
    test "returns the result of a sweep that succeeds" do
      assert {:ok, :swept} = BackgroundSweep.run(__MODULE__, fn -> :swept end, self())
      refute_received {:background_sweep_failed, _, _}
    end

    test "rescues a connection error, notifies, and logs the struct name but not the message" do
      message = "connection not available and request was dropped from queue after 15000ms"

      log =
        capture_log(fn ->
          assert {:error, DBConnection.ConnectionError} =
                   BackgroundSweep.run(
                     __MODULE__,
                     fn -> raise DBConnection.ConnectionError, message end,
                     self()
                   )
        end)

      assert_received {:background_sweep_failed, __MODULE__, DBConnection.ConnectionError}
      assert log =~ "sweep failed exception=DBConnection.ConnectionError"
      assert log =~ inspect(__MODULE__)
      refute log =~ message
      refute log =~ "connection not available"
    end

    test "rescues without a notify pid" do
      capture_log(fn ->
        assert {:error, RuntimeError} = BackgroundSweep.run(:worker, fn -> raise "boom" end)
      end)

      refute_received {:background_sweep_failed, _, _}
    end

    test "lets an exit propagate, so a supervisor shutdown still stops the worker" do
      assert catch_exit(BackgroundSweep.run(:worker, fn -> exit(:shutdown) end, self())) ==
               :shutdown

      refute_received {:background_sweep_failed, _, _}
    end

    test "answers the exit of a caller that waited for a connection as an error" do
      gone = {:killed, {DBConnection.Holder, :checkout, [self(), []]}}

      log =
        capture_log(fn ->
          assert BackgroundSweep.run(:worker, fn -> exit(gone) end, self()) ==
                   {:error, DBConnection.ConnectionError}
        end)

      assert log =~ "sweep failed exception=DBConnection.ConnectionError"
      assert_received {:background_sweep_failed, :worker, DBConnection.ConnectionError}
    end
  end
end
