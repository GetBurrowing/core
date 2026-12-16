defmodule Platform.Plugins.Jobs.Supervisor do
  @moduledoc """
  The task supervisor scheduled job runs happen under, and the ticker that
  starts them (`Platform.Plugins.Jobs.Ticker`). Started beside the plugin
  loader only while runtime plugins are on. Every run task is
  `:brutal_kill` on shutdown, so a job never holds up a shutdown or an
  update.
  """

  use Supervisor

  @doc false
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Supervisor.init(
      [
        {Task.Supervisor, name: Platform.Plugins.Jobs.TaskSupervisor},
        Platform.Plugins.Jobs.Ticker
      ],
      strategy: :rest_for_one
    )
  end
end
