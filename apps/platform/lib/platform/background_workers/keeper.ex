defmodule Platform.BackgroundWorkers.Keeper do
  @moduledoc """
  Keeps one worker for `Platform.BackgroundWorkers`: a small process between
  `Platform.Supervisor` and an ordinary supervisor with that worker as its only child
  (10 restarts within 60 s).

  When that supervisor gives up, or the worker can't start, the keeper does NOT end.
  It logs one error, waits `:pause_ms` (30 s) and starts it again. A supervisor alone
  wouldn't do: when starting it again fails too, the main supervisor counts that.

  It starts the worker in its own start, and stops it before it ends itself, however
  long the worker's own `:shutdown` allows, so the next child starts and stops when it
  always did.
  """

  use GenServer

  require Logger

  @pause_ms 30_000
  @limits [max_restarts: 10, max_seconds: 60]

  @doc "A keeper for the child spec `worker`, with the worker's id."
  @spec child_spec({Supervisor.child_spec(), keyword()}) :: Supervisor.child_spec()
  def child_spec({worker, opts}) do
    %{
      id: worker.id,
      start: {__MODULE__, :start_link, [worker, opts]},
      type: :supervisor,
      shutdown: :infinity
    }
  end

  def start_link(worker, opts \\ []), do: GenServer.start_link(__MODULE__, {worker, opts})

  @doc "`Supervisor.restart_child/2` for the worker. `{:error, :restarting}` while it rests."
  @spec restart_child(pid()) :: {:ok, pid() | :undefined} | {:error, term()}
  def restart_child(keeper), do: GenServer.call(keeper, :restart_child, :infinity)

  @doc "The worker's own process, or nil."
  @spec worker(pid()) :: pid() | nil
  def worker(keeper), do: GenServer.call(keeper, :worker, :infinity)

  @impl true
  def init({worker, opts}) do
    Process.flag(:trap_exit, true)

    {:ok,
     start(%{
       worker: worker,
       pause_ms: Keyword.get(opts, :pause_ms, @pause_ms),
       supervisor: nil
     })}
  end

  defp start(state) do
    case Supervisor.start_link([state.worker], [strategy: :one_for_one] ++ @limits) do
      {:ok, pid} -> %{state | supervisor: pid}
      {:error, reason} -> rest(state, "could not start: #{Exception.format_exit(reason)}")
    end
  end

  defp rest(state, why) do
    Logger.error(
      "[Platform.BackgroundWorkers] #{inspect(state.worker.id)} #{why}. " <>
        "Only this one rests; it starts again in #{state.pause_ms} ms"
    )

    Platform.BackgroundWorkers.note_rest(state.worker.id)
    Process.send_after(self(), :start, state.pause_ms)
    %{state | supervisor: nil}
  end

  @impl true
  def handle_info(:start, state), do: {:noreply, start(state)}

  def handle_info({:EXIT, pid, _reason}, %{supervisor: pid} = state),
    do: {:noreply, rest(state, "ended more than #{@limits[:max_restarts]} times within 60 s")}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:restart_child, _from, %{supervisor: nil} = state),
    do: {:reply, {:error, :restarting}, state}

  def handle_call(:restart_child, _from, state) do
    {:reply, Supervisor.restart_child(state.supervisor, state.worker.id), state}
  catch
    :exit, _ -> {:reply, {:error, :restarting}, state}
  end

  def handle_call(:worker, _from, state) do
    pid =
      try do
        with pid when is_pid(pid) <- state.supervisor,
             [{_, pid, _, _}] when is_pid(pid) <- Supervisor.which_children(pid),
             do: pid,
             else: (_ -> nil)
      catch
        :exit, _ -> nil
      end

    {:reply, pid, state}
  end

  @impl true
  def terminate(_reason, %{supervisor: nil}), do: :ok

  def terminate(_reason, state) do
    Supervisor.stop(state.supervisor, :shutdown, :infinity)
  catch
    :exit, _ -> :ok
  end
end
