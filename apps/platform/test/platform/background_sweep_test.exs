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
  end
end
