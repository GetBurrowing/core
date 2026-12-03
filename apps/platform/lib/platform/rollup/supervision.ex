defmodule Platform.Rollup.Supervision do
  @moduledoc """
  Starts the rollup's role processes when the role appears at runtime
  (ADR 0062, task 01a23287 stage 3).

  `Platform.Rollup.Pusher` (a location) and `Platform.Rollup.Sweeper`
  (headquarters) sit in the application's supervision tree and their
  `start_link/1` returns `:ignore` unless this install holds that role, so
  a never-linked install runs neither. When `Platform.Hosting.CloudLink`
  applies a child or parent answer to an install that booted unlinked,
  `ensure_started/1` asks the application supervisor to start the matching
  child, so linking does not wait for a restart.

  Off in the test env (`config :platform, :rollup_supervise_on_link,
  false`): tests start the processes they exercise themselves.
  """

  @supervisor Platform.Supervisor

  @doc "Start the process for `role` under the application supervisor if it is not running."
  @spec ensure_started(:child | :parent | atom()) :: :ok
  def ensure_started(role) do
    with true <- Application.get_env(:platform, :rollup_supervise_on_link, true),
         module when not is_nil(module) <- module_for(role),
         pid when is_pid(pid) <- Process.whereis(@supervisor),
         nil <- Process.whereis(module) do
      _ = Supervisor.restart_child(@supervisor, module)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp module_for(:child), do: Platform.Rollup.Pusher
  defp module_for(:parent), do: Platform.Rollup.Sweeper
  defp module_for(_), do: nil
end
