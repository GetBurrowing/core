defmodule Platform.Plugins.Supervisor do
  @moduledoc """
  The parent of every runtime plugin's processes (ADR 0065). Each plugin
  that implements `children/0` gets ONE `:temporary` supervisor here, so a
  plugin whose processes crash past their restart limit stops on its own and
  never takes this supervisor, or the application, with it.
  """

  use DynamicSupervisor

  @doc false
  def start_link(opts \\ []),
    do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @doc """
  Starts plugin `name`'s `children/0` under one supervisor of its own.
  Only the module name is kept in this supervisor's child spec, never the
  plugin's child specs: those may hold funs from the plugin's code, and a
  process holding a fun of purged code is killed by the purge. Returns
  `{:ok, pid}` or `{:error, reason}`; never raises.
  """
  @spec start_plugin(String.t(), module()) :: {:ok, pid()} | {:error, term()}
  def start_plugin(name, module) do
    spec = %{
      id: {:plugin, name},
      start: {Platform.Plugins.PluginSupervisor, :start_link, [module]},
      restart: :temporary,
      type: :supervisor
    }

    case DynamicSupervisor.start_child(__MODULE__, spec) do
      {:ok, pid} -> {:ok, pid}
      {:ok, pid, _info} -> {:ok, pid}
      :ignore -> {:error, :ignore}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc "Stops a plugin's supervisor (and its processes). `:ok` if it is already gone."
  @spec stop_plugin(pid() | nil) :: :ok
  def stop_plugin(nil), do: :ok

  def stop_plugin(pid) when is_pid(pid) do
    _ = DynamicSupervisor.terminate_child(__MODULE__, pid)
    :ok
  catch
    :exit, _ -> :ok
  end
end
