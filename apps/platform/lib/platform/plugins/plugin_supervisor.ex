defmodule Platform.Plugins.PluginSupervisor do
  @moduledoc """
  One runtime plugin's own supervisor, started `:temporary` under
  `Platform.Plugins.Supervisor` (ADR 0065). Reads the plugin's `children/0`
  in its own `init/1`, so the plugin's child specs live only in this
  process.
  """

  use Supervisor

  @doc false
  def start_link(module), do: Supervisor.start_link(__MODULE__, module)

  @impl true
  def init(module), do: Supervisor.init(module.children(), strategy: :one_for_one)
end
