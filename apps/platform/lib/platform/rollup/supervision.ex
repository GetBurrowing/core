defmodule Platform.Rollup.Supervision do
  @moduledoc """
  Starts the rollup's role processes when the role appears at runtime
  (ADR 0062, task 01a23287 stage 3).

  `Platform.Rollup.Pusher` (a location), `Platform.Rollup.Sweeper` and
  `Platform.Rollup.Curation` (headquarters) sit in the application's supervision tree and their
  `start_link/1` returns `:ignore` unless this install holds that role, so
  a never-linked install runs neither. When `Platform.Hosting.CloudLink`
  applies a child or parent answer to an install that booted unlinked,
  `ensure_started/1` asks the matching child's keeper
  (`Platform.BackgroundWorkers.restart_child/2`) to start it, so linking does not wait for a restart.

  ## Started without knowing the role

  "Couldn't read" is not "no role": with the database away at the start the
  process starts all the same (`start_link/3`), with `role: :unread` in its options.
  Its turns then only ask for the role (`confirm/4`). An install that turns out
  not to hold it ends the process with `:normal`. The processes are `:transient`, so
  the supervisor neither starts them again nor counts them. A crash still counts, and `ensure_started/1` can start
  them later.

  Off in the test env (`config :platform, :rollup_supervise_on_link,
  false`): tests start the processes they exercise themselves.
  """

  alias Platform.{BackgroundSweep, BackgroundWorkers}
  alias Platform.Rollup.Link

  @supervisor Platform.Supervisor

  @doc "Starts `module` if this install holds `role`, or if that couldn't be read."
  @spec start_link(module(), :child | :parent, keyword()) :: GenServer.on_start()
  def start_link(module, role, opts) do
    name = Keyword.get(opts, :name, module)

    case held?(module, role) do
      {:ok, true} -> GenServer.start_link(module, opts, name: name)
      {:ok, false} -> :ignore
      :database_away -> GenServer.start_link(module, [role: :unread] ++ opts, name: name)
    end
  end

  @doc """
  A turn of a process that started without knowing the role: sends `message`
  again, at once when the role is there and later when it still couldn't be read,
  or ends the process.
  """
  @spec confirm(module(), :child | :parent, term(), map()) ::
          {:noreply, map()} | {:stop, :normal, map()}
  def confirm(module, role, message, state) do
    case held?(module, role) do
      {:ok, true} ->
        send(self(), message)
        {:noreply, %{state | role: role}}

      {:ok, false} ->
        {:stop, :normal, state}

      :database_away ->
        Process.send_after(self(), message, BackgroundSweep.again_ms())
        {:noreply, state}
    end
  end

  defp held?(module, role),
    do: BackgroundSweep.turn(module, "role not read", fn -> Link.role!() == role end)

  @doc "Start the processes for `role` under the application supervisor if they are not running."
  @spec ensure_started(:child | :parent | atom(), Supervisor.supervisor()) :: :ok
  def ensure_started(role, supervisor \\ @supervisor) do
    if Application.get_env(:platform, :rollup_supervise_on_link, true) do
      Enum.each(modules_for(role), &start(&1, supervisor))
    end

    :ok
  end

  defp start(module, supervisor) do
    with pid when is_pid(pid) <- GenServer.whereis(supervisor),
         nil <- Process.whereis(module) do
      _ = BackgroundWorkers.restart_child(module, supervisor)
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
