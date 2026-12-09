defmodule Platform.Rollup.Supervision do
  @moduledoc """
  Starts the rollup's role processes when the role appears at runtime
  (ADR 0062, task 01a23287 stage 3).

  `Platform.Rollup.Pusher` (a location), `Platform.Rollup.Sweeper` and
  `Platform.Rollup.Curation` (headquarters) sit in the application's supervision tree and their
  `start_link/1` returns `:ignore` unless this install holds that role, so
  a never-linked install runs neither. When `Platform.Hosting.CloudLink`
  applies a child or parent answer to an install that booted unlinked,
  `ensure_started/1` asks the application supervisor to start the matching
  child, so linking does not wait for a restart.

  Off in the test env (`config :platform, :rollup_supervise_on_link,
  false`): tests start the processes they exercise themselves.
  """

  @supervisor Platform.Supervisor

  @doc "Start the processes for `role` under the application supervisor if they are not running."
  @spec ensure_started(:child | :parent | atom()) :: :ok
  def ensure_started(role) do
    if Application.get_env(:platform, :rollup_supervise_on_link, true) do
      Enum.each(modules_for(role), &start/1)
    end

    :ok
  end

  defp start(module) do
    with pid when is_pid(pid) <- Process.whereis(@supervisor),
         nil <- Process.whereis(module) do
      _ = Supervisor.restart_child(@supervisor, module)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp modules_for(:child), do: [Platform.Rollup.Pusher]
  # Stage 4: headquarters also runs its curator calls.
  defp modules_for(:parent), do: [Platform.Rollup.Sweeper, Platform.Rollup.Curation]
  defp modules_for(_), do: []
end
