defmodule Platform.ModuleAppWatchTest do
  @moduledoc """
  `Platform.ModuleAppWatch` (task 01a2522c): an error line when a module
  application stops on its own, and silence for a deliberate stop, a node
  shutdown, or an application that is not there.

  Each case loads its own throwaway OTP application, started `:temporary`
  like the release starts a module, so nothing here touches a real module.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Platform.ModuleAppWatch

  defmodule ProbeApp do
    @moduledoc false
    use Application

    @impl true
    def start(_type, _args),
      do: Supervisor.start_link([{Agent, fn -> :idle end}], strategy: :one_for_one)
  end

  setup do
    app = :"module_app_watch_probe_#{System.unique_integer([:positive])}"

    spec =
      {:application, app,
       [
         description: ~c"probe",
         vsn: ~c"1",
         modules: [ProbeApp],
         registered: [],
         applications: [:kernel, :stdlib],
         mod: {ProbeApp, []}
       ]}

    :ok = :application.load(spec)

    on_exit(fn ->
      _ = Application.stop(app)
      _ = :application.unload(app)
    end)

    %{app: app}
  end

  defp start_app!(app), do: {:ok, _} = Application.ensure_all_started(app, :temporary)

  defp start_watch!(app, opts \\ []) do
    name = :"#{app}_watch"

    start_supervised!(
      Supervisor.child_spec(
        {ModuleAppWatch,
         [name: name, apps: fn -> [app] end, scan_ms: 20, notify: self()] ++ opts},
        id: name
      )
    )

    name
  end

  defp await_watching(name, app) do
    Enum.find_value(1..100, fn _ ->
      if app in ModuleAppWatch.watching(name), do: true, else: Process.sleep(10) && nil
    end) || flunk("#{inspect(app)} was never watched")
  end

  # Kills the probe's only child until its supervisor reaches the default
  # restart intensity (3 in 5 s) and gives up, the incident's failure.
  defp give_up!(app) do
    {:ok, sup} = :application.get_supervisor(app)
    give_up_sup!(sup)
  end

  # Returns on the top supervisor's :DOWN only. The application controller
  # drops the application later, a few process hops away (the master's
  # loop_it process exits, the master exits, the controller handles the
  # master's EXIT), so a read of Application.started_applications/0 right
  # after this can still list the application. Use await_stopped!/2 for that.
  defp give_up_sup!(sup) do
    ref = Process.monitor(sup)

    Enum.each(1..10, fn _ -> kill_child(sup) end)

    assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 2_000
  end

  # Waits until the application controller no longer lists `app` as started.
  defp await_stopped!(app, timeout_ms \\ 2_000) do
    Enum.find_value(1..max(div(timeout_ms, 10), 1), fn _ ->
      if List.keymember?(Application.started_applications(), app, 0),
        do: Process.sleep(10) && nil,
        else: true
    end) ||
      flunk(
        "#{inspect(app)} was still in Application.started_applications/0 #{timeout_ms} ms " <>
          "after its top supervisor went DOWN: the application controller never handled " <>
          "the application master's exit"
      )
  end

  # Waits until the application controller's stop request sits in the
  # (suspended) master's mailbox.
  defp await_stop_request!(master) do
    Enum.find_value(1..200, fn _ ->
      {:messages, msgs} = Process.info(master, :messages)

      if Enum.any?(msgs, &match?({:stop, _, _}, &1)),
        do: true,
        else: Process.sleep(10) && nil
    end) || flunk("the application controller never sent the master its stop request")
  end

  # Resumes a process this test suspended; a no-op if it already resumed it
  # or the process is gone.
  defp release_hold(pid) do
    :erlang.resume_process(pid)
  rescue
    ArgumentError -> false
  end

  defp kill_child(sup) do
    case Supervisor.which_children(sup) do
      [{_, child, _, _}] when is_pid(child) -> Process.exit(child, :kill)
      _ -> :ok
    end

    Process.sleep(20)
  catch
    :exit, _ -> :ok
  end

  test "a module application whose supervisor gives up logs an error and alerts", %{app: app} do
    start_app!(app)
    name = start_watch!(app)
    await_watching(name, app)

    log =
      capture_log([level: :error], fn ->
        give_up!(app)
        assert_receive {:module_app_stopped, ^app, :shutdown}, 2_000
      end)

    assert log =~ "[error]"
    assert log =~ "module application stopped app=#{app} reason=:shutdown"
    # The watcher's message comes from its monitor on the master; the
    # controller gets a separate link EXIT from the same master, unordered
    # against it, so wait on the controller rather than read it once.
    await_stopped!(app)
  end

  test "a killed top supervisor alerts with its reason", %{app: app} do
    start_app!(app)
    name = start_watch!(app)
    await_watching(name, app)

    {:ok, sup} = :application.get_supervisor(app)
    capture_log(fn -> Process.exit(sup, :kill) end)

    assert_receive {:module_app_stopped, ^app, :killed}, 2_000
  end

  test "a deliberate Application.stop/1 is quiet", %{app: app} do
    start_app!(app)
    name = start_watch!(app)
    await_watching(name, app)

    :ok = Application.stop(app)

    refute_receive {:module_app_stopped, _, _}, 300
    assert ModuleAppWatch.watching(name) == []
  end

  # The race behind the case above: Application.stop/1 returns, and the
  # master exits, BEFORE the application controller drops the master from the
  # table get_master/1 reads. A rescan in that window used to monitor the dead
  # master and alert on its :noproc DOWN. This holds the controller inside the
  # window (master already gone, table not yet updated) for several scans.
  test "a stopped master still in the controller's table is not watched again (control)",
       %{app: app} do
    start_app!(app)
    name = start_watch!(app)
    await_watching(name, app)

    master = :application_controller.get_master(app)
    controller = Process.whereis(:application_controller)
    master_ref = Process.monitor(master)

    # Hold the master so the controller blocks on its stop request; then hold
    # the controller, so it cannot act on the master's reply and exit. The BIF
    # releases both holds if this process dies.
    true = :erlang.suspend_process(master)
    stopper = Task.async(fn -> Application.stop(app) end)

    try do
      await_stop_request!(master)
      true = :erlang.suspend_process(controller)
      true = :erlang.resume_process(master)

      assert_receive {:DOWN, ^master_ref, :process, ^master, :normal}, 2_000
      assert :application_controller.get_master(app) == master

      # Several 20 ms rescans run against the stale table entry; the call
      # after the window is ordered behind whatever they did.
      Process.sleep(100)
      assert ModuleAppWatch.watching(name) == []
    after
      release_hold(controller)
      release_hold(master)
    end

    assert Task.await(stopper) == :ok
    refute_receive {:module_app_stopped, _, _}, 100
  end

  test "a give-up while the node is stopping is quiet", %{app: app} do
    start_app!(app)
    name = start_watch!(app, node_stopping?: fn -> true end)
    await_watching(name, app)

    capture_log(fn -> give_up!(app) end)

    refute_receive {:module_app_stopped, _, _}, 300
  end

  test "an application that is not started is never watched, and is watched once it starts",
       %{app: app} do
    name = start_watch!(app)

    Process.sleep(100)
    assert ModuleAppWatch.watching(name) == []
    refute_received {:module_app_stopped, _, _}

    # A module started later (or again after a stop) is picked up by the rescan.
    start_app!(app)
    await_watching(name, app)
    capture_log(fn -> give_up!(app) end)
    assert_receive {:module_app_stopped, ^app, :shutdown}, 2_000
  end

  test "module apps are derived from the configured extensions, never core itself" do
    # A module core's own application owns maps to :platform and is skipped;
    # a module no application owns maps to nothing; ExUnit's own module maps
    # to :ex_unit, standing in for a module application.
    assert ModuleAppWatch.module_apps([Platform.Extensions, NoSuchModule.Extension]) == []
    assert ModuleAppWatch.module_apps([ExUnit.Case, ExUnit.Assertions]) == [:ex_unit]
  end

  describe "states/1 (task 01a252b4)" do
    # Its own owning module: the other cases load concurrent probe apps that
    # all list ProbeApp, so :application.get_application(ProbeApp) is shared.
    defmodule StatesProbe do
      @moduledoc false
    end

    # Loads a throwaway application owning StatesProbe. Both cases below own
    # StatesProbe, which is safe because tests in one module run serially.
    defp load_states_probe! do
      app = :"module_app_states_probe_#{System.unique_integer([:positive])}"

      :ok =
        :application.load(
          {:application, app,
           [
             description: ~c"probe",
             vsn: ~c"1",
             modules: [StatesProbe],
             registered: [],
             applications: [:kernel, :stdlib],
             mod: {ProbeApp, []}
           ]}
        )

      on_exit(fn ->
        _ = Application.stop(app)
        _ = :application.unload(app)
      end)

      app
    end

    test "a configured module's application reads running, then stopped after a give-up" do
      app = load_states_probe!()
      key = Atom.to_string(app)

      # Loaded but not started: in the build, not running.
      assert ModuleAppWatch.states([StatesProbe]) == %{key => "stopped"}

      start_app!(app)
      assert ModuleAppWatch.states([StatesProbe]) == %{key => "running"}

      capture_log(fn -> give_up!(app) end)
      await_stopped!(app)
      assert ModuleAppWatch.states([StatesProbe]) == %{key => "stopped"}
    end

    # states/1 reads the application controller's started list, as /health
    # does, so it can read "running" for an instant after the top supervisor
    # dies, until the controller handles the master's exit. That lag is
    # transient and the next read is right; do not "fix" states/1 by reading
    # the supervisor instead. This holds the master to read the window
    # deterministically.
    test "states/1 reads running until the application master exits (control, task 01a2544a)" do
      app = load_states_probe!()
      key = Atom.to_string(app)
      start_app!(app)

      # Both pids before the hold: get_supervisor is a call to the master.
      master = :application_controller.get_master(app)
      {:ok, sup} = :application.get_supervisor(app)

      # The BIF, not :sys.suspend: the master's main loop is a bare receive.
      # Suspending the controller instead would block states/1 itself. If this
      # process dies mid-hold, its suspends are released automatically, so the
      # on_exit Application.stop cannot wedge on a held master.
      true = :erlang.suspend_process(master)

      try do
        capture_log(fn -> give_up_sup!(sup) end)
        assert ModuleAppWatch.states([StatesProbe]) == %{key => "running"}
        assert_raise ExUnit.AssertionError, fn -> await_stopped!(app, 100) end
      after
        true = :erlang.resume_process(master)
      end

      await_stopped!(app)
      assert ModuleAppWatch.states([StatesProbe]) == %{key => "stopped"}
    end

    test "a module no application owns is absent, and no modules is an empty map" do
      assert ModuleAppWatch.states([NoSuchModule.Extension]) == %{}
      assert ModuleAppWatch.states([Platform.Extensions]) == %{}
      assert ModuleAppWatch.states([]) == %{}
      assert ModuleAppWatch.states([ExUnit.Case]) == %{"ex_unit" => "running"}
    end
  end
end
