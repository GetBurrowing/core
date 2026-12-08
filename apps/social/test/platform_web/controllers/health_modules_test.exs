defmodule PlatformWeb.HealthModulesTest do
  @moduledoc """
  `GET /health` reports the REAL Social module's state (task 01a252b4):
  "running", then "stopped" once Social's own supervisor gives up, while the
  overall status stays "ok", the response stays 200 and core keeps running.
  The decision is in
  0055-extension-contract-and-build-time-modules.md § A module cannot halt the node

  `async: false`: it takes the REAL `:social` application down and starts it
  again (as `Platform.Social.ModuleAppStopAlertTest` does), so it must not
  overlap any case that uses Social's processes.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  @supervisor Platform.Social.Application.Supervisor

  setup do
    on_exit(fn -> {:ok, _} = Application.ensure_all_started(:social) end)
    :ok
  end

  defp health_body(conn) do
    conn = get(conn, "/health")
    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  defp kill(name) do
    case Process.whereis(name) do
      pid when is_pid(pid) -> Process.exit(pid, :kill)
      nil -> :ok
    end

    Process.sleep(20)
  end

  test "Social reads running, then stopped after its supervisor gives up; status stays ok",
       %{conn: conn} do
    assert Platform.Social.Extension in Platform.Extensions.builtins()

    before = health_body(conn)
    assert before["status"] == "ok"
    assert before["modules"]["social"] == "running"

    sup = Process.whereis(@supervisor)
    ref = Process.monitor(sup)

    capture_log(fn ->
      # An ETS owner with no DB: four kills inside 5 s exceed the default
      # restart intensity (3 in 5 s) and the supervisor exits `shutdown`.
      Enum.each(1..6, fn _ -> kill(Platform.Social.RateLimit) end)
      assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 2_000
    end)

    refute List.keymember?(Application.started_applications(), :social, 0)

    after_give_up = health_body(build_conn())
    assert after_give_up["status"] == "ok"
    assert after_give_up["modules"]["social"] == "stopped"
    assert after_give_up["commit"] == before["commit"]
    assert List.keymember?(Application.started_applications(), :platform, 0)
  end
end
