defmodule Platform.Social.ModuleAppStopAlertTest do
  @moduledoc """
  When Social's own supervisor gives up, core says so at `:error`
  (`Platform.ModuleAppWatch`, task 01a2522c), and a deliberate stop of
  `:social` says nothing. The decision:
  0055-extension-contract-and-build-time-modules.md § A module cannot halt the node.

  `async: false`: it takes the REAL `:social` application down and starts it
  again, so it must not overlap any case that uses Social's processes.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Platform.ModuleAppWatch

  @supervisor Platform.Social.Application.Supervisor

  setup do
    on_exit(fn -> {:ok, _} = Application.ensure_all_started(:social) end)

    watch = :social_module_app_watch_probe
    # Derived the way the node derives it: from Social's extension module.
    apps = fn -> ModuleAppWatch.module_apps([Platform.Social.Extension]) end
    opts = [name: watch, apps: apps, scan_ms: 20, notify: self()]
    start_supervised!(Supervisor.child_spec({ModuleAppWatch, opts}, id: watch))

    await_watching(watch)
    %{watch: watch}
  end

  defp await_watching(watch) do
    Enum.find_value(1..200, fn _ ->
      if :social in ModuleAppWatch.watching(watch), do: true, else: Process.sleep(10) && nil
    end) || flunk(":social was never watched")
  end

  defp kill(name) do
    case Process.whereis(name) do
      pid when is_pid(pid) -> Process.exit(pid, :kill)
      nil -> :ok
    end

    Process.sleep(20)
  end

  test "Social's supervisor giving up raises an error-level alert and leaves the node up" do
    sup = Process.whereis(@supervisor)
    ref = Process.monitor(sup)

    log =
      capture_log([level: :error], fn ->
        # An ETS owner with no DB: four kills inside 5 s exceed the default
        # restart intensity (3 in 5 s) and the supervisor exits `shutdown`.
        Enum.each(1..6, fn _ -> kill(Platform.Social.RateLimit) end)
        assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 2_000
        assert_receive {:module_app_stopped, :social, :shutdown}, 2_000
      end)

    assert log =~ "module application stopped app=social reason=:shutdown"
    refute List.keymember?(Application.started_applications(), :social, 0)
    assert List.keymember?(Application.started_applications(), :platform, 0)
  end

  test "a deliberate stop of :social is quiet", %{watch: watch} do
    :ok = Application.stop(:social)

    refute_receive {:module_app_stopped, _, _}, 300
    assert ModuleAppWatch.watching(watch) == []

    # Started again, it is watched again.
    {:ok, _} = Application.ensure_all_started(:social)
    await_watching(watch)
  end
end
