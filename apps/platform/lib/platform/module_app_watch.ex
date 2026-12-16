defmodule Platform.ModuleAppWatch do
  @moduledoc """
  Says so, at `:error`, when a build-time module's OTP application stops on
  its own (task 01a2522c). The decision it serves:
  0055-extension-contract-and-build-time-modules.md § A module cannot halt the node.

  The release starts every module application `:temporary`, so a module whose
  top supervisor gives up stops and stays down while core keeps serving. OTP
  reports that exit only as a `notice`, below what an operator watches and
  below the test environment's logger level. This process turns it into one
  error line with a stable prefix:

      [Platform.ModuleAppWatch] module application stopped app=<app> reason=<reason> ...

  plus a `[:platform, :module_app, :stopped]` telemetry event.

  ## How

  It monitors each module application's application MASTER
  (`:application_controller.get_master/1`), found by rescanning every
  `scan_ms`, because the modules start after core (their applications depend
  on `:platform`) and a module started again later must be watched again.
  The master's exit reason tells the cases apart, measured on OTP 28:

    * `Application.stop/1` (a deliberate stop, dev or test): `:normal`. Quiet.
    * a node shutdown (`init:stop/0`, SIGTERM in a release): `:shutdown`,
      while `:init.get_status/0` is `{:stopping, _}`. Quiet.
    * the top supervisor gave up (restart intensity reached): `:shutdown`
      with the node running. ALERT.
    * the top supervisor was killed or crashed: that reason. ALERT.

  A master that has gone DOWN is never monitored again. The application
  controller drops the master from the table `get_master/1` reads only after
  the master has exited (after `Application.stop/1`'s master replies and
  exits, or after the controller handles a give-up's EXIT), so a rescan in
  that window would find the dead master and monitor it, and its immediate
  `:noproc` DOWN would raise a second, false alert. The last exited master per
  application is remembered until the controller reports a different master
  (a restart) or none.

  Why a monitor and not a `:logger` handler on OTP's exit report: that report
  is a `notice`, so the primary logger level drops it before any handler sees
  it whenever the level is `:warning` or higher (the test environment's level,
  and a level an operator may set), and the alert would vanish exactly when
  the log is quietest. A monitor does not depend on the logger level.

  The applications are DERIVED, never named: each module listed in
  `config :platform, :extensions` (`Platform.Extensions.builtins/0`) maps to
  the application that owns it. Core never names a module:
  0055-extension-contract-and-build-time-modules.md § 1. A module is its own Mix project; core takes no dependency on it
  With no modules configured this process only rescans an empty list.

  Options (tests): `:name`, `:apps` (a 0-arity function returning the
  application names), `:scan_ms` (default 1 s), `:node_stopping?` (a 0-arity
  function, default reads `:init.get_status/0`) and `:notify` (a pid sent
  `{:module_app_stopped, app, reason}` for every alert).
  """
  use GenServer
  require Logger

  @scan_ms 1_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The applications currently watched (tests)."
  def watching(server \\ __MODULE__), do: GenServer.call(server, :watching)

  @doc "The applications owning `modules` (default: `config :platform, :extensions`, read per call)."
  def module_apps(modules \\ Platform.Extensions.builtins()) do
    modules
    |> Enum.flat_map(fn module ->
      case :application.get_application(module) do
        {:ok, app} when app != :platform -> [app]
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  @doc """
  Each module application's state, `%{app_name => "running" | "stopped"}`
  (task 01a252b4), read by `GET /health`.

  The applications are `module_apps(modules)`, so a module that is not in the
  build (not configured, or no loaded application owns it) is ABSENT, never
  "stopped". "running" iff the application is in
  `Application.started_applications/0`; a configured, loaded application that
  is not started (its top supervisor gave up) reads "stopped". Pure: no call
  to the watcher process, which is not started everywhere and holds no state
  for a stopped application.
  """
  @spec states([module()]) :: %{String.t() => String.t()}
  def states(modules \\ Platform.Extensions.builtins()) do
    started = Application.started_applications()

    modules
    |> module_apps()
    |> Map.new(fn app ->
      {Atom.to_string(app), if(List.keymember?(started, app, 0), do: "running", else: "stopped")}
    end)
  end

  @impl true
  def init(opts) do
    state = %{
      apps: Keyword.get(opts, :apps, fn -> module_apps() end),
      scan_ms: Keyword.get(opts, :scan_ms, @scan_ms),
      node_stopping?: Keyword.get(opts, :node_stopping?, &node_stopping?/0),
      notify: Keyword.get(opts, :notify),
      # monitor ref => {app, master}
      monitors: %{},
      # app => the master pid whose DOWN was already handled
      exited: %{}
    }

    send(self(), :scan)
    {:ok, state}
  end

  @impl true
  def handle_call(:watching, _from, state),
    do: {:reply, state.monitors |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.sort(), state}

  @impl true
  def handle_info(:scan, state) do
    watched = MapSet.new(Map.values(state.monitors), &elem(&1, 0))

    state =
      state.apps.()
      |> Enum.reject(&MapSet.member?(watched, &1))
      |> Enum.reduce(state, &scan_app/2)

    Process.send_after(self(), :scan, state.scan_ms)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, master, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {{app, ^master}, monitors} ->
        unless reason == :normal or state.node_stopping?.(), do: alert(app, reason, state)
        {:noreply, %{state | monitors: monitors, exited: Map.put(state.exited, app, master)}}
    end
  end

  # An unwatched app: monitor its master unless it is the one already seen
  # exit, which the controller has not dropped from its table yet.
  defp scan_app(app, state) do
    case {:application_controller.get_master(app), Map.get(state.exited, app)} do
      {master, master} ->
        state

      {master, _} when is_pid(master) ->
        %{
          state
          | monitors: Map.put(state.monitors, Process.monitor(master), {app, master}),
            exited: Map.delete(state.exited, app)
        }

      {_none, _} ->
        %{state | exited: Map.delete(state.exited, app)}
    end
  end

  defp alert(app, reason, state) do
    Logger.error(
      "[#{inspect(__MODULE__)}] module application stopped app=#{app} reason=#{inspect(reason)}: " <>
        "it stays down until the next restart; core keeps serving without it " <>
        "(ADR 0055, A module cannot halt the node)"
    )

    :telemetry.execute([:platform, :module_app, :stopped], %{count: 1}, %{
      app: app,
      reason: reason
    })

    if is_pid(state.notify), do: send(state.notify, {:module_app_stopped, app, reason})
  end

  defp node_stopping?, do: match?({:stopping, _}, :init.get_status())
end
