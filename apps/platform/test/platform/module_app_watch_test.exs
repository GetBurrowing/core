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
    ref = Process.monitor(sup)

    Enum.each(1..10, fn _ -> kill_child(sup) end)

    assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 2_000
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
    refute List.keymember?(Application.started_applications(), app, 0)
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

    test "a configured module's application reads running, then stopped after a give-up" do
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

      key = Atom.to_string(app)

      # Loaded but not started: in the build, not running.
      assert ModuleAppWatch.states([StatesProbe]) == %{key => "stopped"}

      start_app!(app)
      assert ModuleAppWatch.states([StatesProbe]) == %{key => "running"}

      capture_log(fn -> give_up!(app) end)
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
