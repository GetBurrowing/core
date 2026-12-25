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
  def start_link(opts \\ []) do
    # The children of one that was killed outlive it with their names, for as long as a
    # running job takes to stop (at most 5 s), and every start until then would fail.
    for name <- [Platform.Plugins.Jobs.TaskSupervisor, Platform.Plugins.Jobs.Ticker],
        old = Process.whereis(name) do
      ref = Process.monitor(old)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        10_000 -> Process.demonitor(ref, [:flush])
      end
    end

    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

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
