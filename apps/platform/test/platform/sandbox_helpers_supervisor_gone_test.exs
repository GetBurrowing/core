# Pins how `Platform.SandboxHelpers` asks a supervisor about its children
# (task 01a2aaf3).
#
# The three asks (`stop_task_routers_or_warn/1` through `supervised_routers/1`,
# `active_children/1`, `own_children/2`) used to check that the supervisor was
# registered and then call it. A supervisor that is there at the check and
# gone at the call makes the call EXIT, and inside a case template's teardown
# that exit skipped the step that gives the shared sandbox connection back.
# Why a supervisor would be gone at that moment is not known; these tests pin
# what the helpers do when it is.
#
# A pid that has already exited is how a test gets "there at the check, gone
# at the call" with no sleep and no timing: `GenServer.whereis/1` hands a pid
# straight back, dead or not, and the call then finds nobody.
#
# No database: none of this touches the Repo.
defmodule Platform.SandboxHelpersSupervisorGoneTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Platform.SandboxHelpers

  @gone_prefix "[SandboxHelpers] supervisor gone between check and call:"

  defmodule EndsWhenAsked do
    @moduledoc false
    # A stand-in supervisor that ENDS when it is asked about its children,
    # without replying, with the reason it was started with. Started unlinked,
    # so a crash reason does not take the test down with it.
    use GenServer

    def start(reason), do: GenServer.start(__MODULE__, reason)

    @impl true
    def init(reason), do: {:ok, reason}

    @impl true
    def handle_call(request, _from, reason)
        when request in [:which_children, :count_children] do
      {:stop, reason, reason}
    end
  end

  defp exited_pid do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    pid
  end

  defp ends_when_asked(reason) do
    {:ok, pid} = EndsWhenAsked.start(reason)
    pid
  end

  defp stop_task_routers(supervisor) do
    SandboxHelpers.stop_task_routers_or_warn(
      supervisor: supervisor,
      registry: :no_such_registry
    )
  end

  defp gone_lines(log, supervisor) do
    log
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, "#{@gone_prefix} #{inspect(supervisor)} "))
  end

  test "stop_task_routers_or_warn: a supervisor gone between the check and the call has no routers" do
    pid = exited_pid()
    refute Process.alive?(pid)

    log = capture_log(fn -> assert :ok = stop_task_routers(pid) end)

    # The async file shares the captured log with whatever else runs at the
    # same time, so the line is found by its prefix AND this test's own pid.
    assert [line] = gone_lines(log, pid)
    assert line =~ "(:noproc)"
  end

  test "supervised routers: a name that is not registered logs nothing" do
    name = :"no_such_router_sup_#{System.unique_integer([:positive])}"

    log = capture_log(fn -> assert :ok = stop_task_routers(name) end)

    assert gone_lines(log, name) == []
    refute log =~ inspect(name)
  end

  test "active_children: a supervisor gone at the call counts 0" do
    pid = exited_pid()
    refute Process.alive?(pid)

    assert SandboxHelpers.active_children(pid) == 0
  end

  test "own_children: a supervisor gone at the call has no children" do
    pid = exited_pid()
    refute Process.alive?(pid)

    assert SandboxHelpers.own_children(self(), pid) == []
  end

  test "a supervisor that ends while it is asked counts as gone" do
    for reason <- [:normal, :shutdown, {:shutdown, :any}] do
      routers = ends_when_asked(reason)
      log = capture_log(fn -> assert :ok = stop_task_routers(routers) end)
      refute Process.alive?(routers)

      # It was there at the check, so the one warning names it and the reason.
      assert [line] = gone_lines(log, routers)
      assert line =~ "(#{inspect(reason)})"

      counted = ends_when_asked(reason)
      assert SandboxHelpers.active_children(counted) == 0
      refute Process.alive?(counted)

      listed = ends_when_asked(reason)
      assert SandboxHelpers.own_children(self(), listed) == []
      refute Process.alive?(listed)
    end
  end

  test "any other exit from the supervisor still exits" do
    # A stand-in that stops with reason `:timeout` gives the caller the same
    # `{:timeout, {GenServer, :call, _}}` shape as a real call timeout.
    {asked, crash_log} =
      with_log(fn ->
        for reason <- [:boom, :killed, :timeout] do
          routers = ends_when_asked(reason)

          assert {^reason, {GenServer, :call, [^routers, :which_children, _timeout]}} =
                   catch_exit(stop_task_routers(routers))

          counted = ends_when_asked(reason)

          assert {^reason, {GenServer, :call, [^counted, :count_children, _timeout]}} =
                   catch_exit(SandboxHelpers.active_children(counted))

          listed = ends_when_asked(reason)

          assert {^reason, {GenServer, :call, [^listed, :which_children, _timeout]}} =
                   catch_exit(SandboxHelpers.own_children(self(), listed))

          routers
        end
      end)

    # An exit that still exits is not "gone": no warning line for it.
    for routers <- asked, do: assert(gone_lines(crash_log, routers) == [])
  end
end
