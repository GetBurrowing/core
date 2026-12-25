defmodule Platform.AppStopTest do
  @moduledoc """
  How core stops when its container is told to (task 01a2abf5). The requests are real
  ones to a real web server; the whole stop of a release is the image's boot check.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Platform.AsyncAssertions

  alias Platform.AppStop

  defmodule Slow do
    @moduledoc "Answers when the test says so."
    import Plug.Conn
    def init(test), do: test

    def call(conn, test) do
      if conn.request_path == "/model", do: Platform.AppStop.needs_no_database()
      send(test, {:request, conn.request_path, self()})

      receive do
        :answer -> send_resp(conn, 200, "whole")
        :raise -> raise "a request that fails"
      end
    end
  end

  setup do
    server =
      start_supervised!(
        {Bandit, plug: {Slow, self()}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: level)
      AppStop.reset()
    end)

    %{port: port}
  end

  defp request!(port, path \\ "/work") do
    task =
      Task.async(fn ->
        Req.get("http://127.0.0.1:#{port}#{path}", retry: false, receive_timeout: 20_000)
      end)

    assert_receive {:request, ^path, pid}, 2_000
    {task, pid}
  end

  # The rows of a request this test didn't make are none of its business.
  defp counted?(pid), do: :ets.lookup(:app_stop, {:request, pid}) != []

  defp timed(fun) do
    {us, log} = :timer.tc(fn -> capture_log(fun) end)
    {div(us, 1_000), log}
  end

  test "nothing running: it stops at once" do
    {ms, log} = timed(fn -> AppStop.drain(5_000) end)
    assert ms < 500
    refute log =~ "AppStop"
    assert AppStop.draining?()
    refute AppStop.stopping?()
  end

  # Mutants: doesn't wait, cuts all the same -> red.
  test "a running request is answered, and then it goes on at once", %{port: port} do
    {task, pid} = request!(port)
    Process.send_after(pid, :answer, 1_500)
    {ms, log} = timed(fn -> AppStop.drain(5_000) end)
    assert ms in 1_300..2_500
    assert {:ok, %{status: 200, body: "whole"}} = Task.await(task)
    assert log =~ "waiting for 1 running requests"
    refute log =~ "cutting"
  end

  # Mutants: waits for ever, cuts one after the other or only the first -> red.
  test "what still runs at the end is cut, all together", %{port: port} do
    calls = for _ <- 1..5, do: request!(port)
    Process.sleep(1_000)
    {ms, log} = timed(fn -> AppStop.drain(600) end)
    assert ms in 600..1_500
    for {task, _pid} <- calls, do: assert({:error, _} = Task.await(task, 1_000))
    assert log =~ "cutting 5 running requests"
  end

  # As measured: a few of them held up the stop by a second each, one after the other.
  # Mutant: they get their moment like any other -> red.
  test "without the database young requests are cut as well", %{port: port} do
    {task, _pid} = request!(port)
    {ms, log} = timed(fn -> AppStop.drain(0, fn -> false end) end)
    assert ms < 500
    assert {:error, _} = Task.await(task, 1_000)
    assert log =~ "cutting 1 running requests"

    # And nobody asks for it a second time.
    log = capture_log(fn -> AppStop.stopping(database?: fn -> flunk("asked again") end) end)
    assert log =~ "without the database"
  end

  # A request that waits for a database nobody can reach only holds up the stop; a
  # model's answer comes all the same. Mutants: asks for the database only after the
  # wait, waits for everything, waits for nothing -> red.
  test "without the database only what goes on without it is waited for", %{port: port} do
    {stuck, _pid} = request!(port)
    Process.sleep(1_000)
    {ms, log} = timed(fn -> AppStop.drain(5_000, fn -> false end) end)
    assert ms < 500
    assert {:error, _} = Task.await(stuck, 1_000)
    refute log =~ "waiting for"

    {stuck, _pid} = request!(port)
    {answer, answer_pid} = request!(port, "/model")
    Process.send_after(answer_pid, :answer, 1_200)
    {ms, log} = timed(fn -> AppStop.drain(5_000, fn -> false end) end)
    assert ms in 1_000..2_200
    assert {:ok, %{body: "whole"}} = Task.await(answer)
    assert {:error, _} = Task.await(stuck, 1_000)
    assert log =~ "waiting for 1 running requests"
  end

  # Mutant: believes the first answer to the end, and an open canvas is lost -> red.
  test "a database that is back after the wait counts", %{port: port} do
    {answer, pid} = request!(port, "/model")
    Process.send_after(pid, :answer, 300)
    {:ok, asked} = Agent.start_link(fn -> 0 end)
    ask = fn -> Agent.get_and_update(asked, &{&1 > 0, &1 + 1}) end

    capture_log(fn ->
      AppStop.drain(5_000, ask)
      AppStop.stopping()
    end)

    assert {:ok, %{status: 200}} = Task.await(answer)
    refute AppStop.stopping_without_database?()
  end

  # Mutant: waits for whatever runs, so a busy install waits to the end -> red.
  test "a request that came after the signal is neither waited for nor cut", %{port: port} do
    {old, old_pid} = request!(port)
    test = self()
    Process.send_after(test, :late, 200)

    drain = Task.async(fn -> timed(fn -> AppStop.drain(5_000) end) end)
    assert_receive :late, 1_000
    assert AppStop.draining?()
    {late, late_pid} = request!(port)
    send(old_pid, :answer)
    {ms, _log} = Task.await(drain)
    assert ms < 1_500
    send(late_pid, :answer)
    assert {:ok, %{status: 200}} = Task.await(old)
    assert {:ok, %{status: 200}} = Task.await(late)
  end

  test "counts a request to its end, however it ends, and no long poll", %{port: port} do
    {task, pid} = request!(port)
    assert counted?(pid)
    send(pid, :answer)
    Task.await(task)
    assert_eventually(fn -> not counted?(pid) end)

    capture_log(fn ->
      {task, pid} = request!(port)
      send(pid, :raise)
      Task.await(task)
      assert_eventually(fn -> not counted?(pid) end)
    end)

    {task, pid} = request!(port, "/live/longpoll")
    refute counted?(pid)
    send(pid, :answer)
    Task.await(task)
  end

  describe "the clock" do
    # Mutant: no clock of its own -> red.
    test "ends the VM, whatever else hangs" do
      test = self()

      log =
        capture_log(fn ->
          AppStop.on_sigterm(
            database?: fn -> true end,
            drain_ms: 10,
            end_ms: 200,
            halt: fn -> send(test, :ended) end
          )

          refute_received :ended
          assert_receive :ended, 1_000
        end)

      assert log =~ "not stopped 200 ms after the signal"
    end

    # Mutant: only the clock of the signal -> red.
    test "is shorter once nobody answers any more" do
      test = self()

      log =
        capture_log(fn ->
          AppStop.on_sigterm(
            database?: fn -> true end,
            drain_ms: 10,
            end_ms: 60_000,
            halt: fn -> send(test, :ended) end
          )

          AppStop.stopping(database?: fn -> true end, stop_ms: 200)
          assert_receive :ended, 1_000
        end)

      assert log =~ "not stopped 200 ms after the stop began"
    end

    # `System.stop/1`, the end of a test run for example.
    test "doesn't run without a signal" do
      capture_log(fn -> AppStop.stopping(database?: fn -> true end, stop_ms: 1) end)
      Process.sleep(100)
      assert AppStop.stopping?()
    end
  end

  # Mutants: goes on with the libraries, ends a test run or a console as well -> red.
  test "once the app has stopped the VM ends at once, if a signal began it" do
    halt = fn -> send(self(), :ended) end
    AppStop.stopped(halt)
    refute_received :ended

    capture_log(fn ->
      AppStop.on_sigterm(
        database?: fn -> true end,
        drain_ms: 0,
        end_ms: 60_000,
        halt: fn -> :ok end
      )
    end)

    AppStop.stopped(halt)
    assert_received :ended
  end

  test "one line says that the app stops, with its routers and whether it has its database" do
    refute AppStop.stopping?()
    log = capture_log(fn -> AppStop.stopping(database?: fn -> true end) end)
    assert log =~ ~r/\[AppStop\] stopping, with \d+ task routers\n/
    assert AppStop.stopping?()
    refute AppStop.draining?()
    refute AppStop.stopping_without_database?()

    AppStop.reset()
    log = capture_log(fn -> AppStop.stopping(database?: fn -> false end) end)
    assert log =~ "task routers, without the database"
    assert AppStop.stopping_without_database?()
  end

  test "the application's stop says so before its processes end" do
    capture_log(fn -> assert Platform.Application.prep_stop(:state) == :state end)
    assert AppStop.stopping?()
  end
end
