defmodule Platform.SpaceGoals.Scheduler do
  @moduledoc """
  The timer of goal check-ins (task 01a2cdeb-95e6): every 60 seconds it claims
  what is due (`Platform.SpaceGoals.CheckIns`, which holds every rule) and sends
  each check-in from its own task, so a slow hand-off delays neither the next
  tick nor another goal.

  Supervised next to `Platform.Responsibilities.Router`, and only where that
  runs. Boot flag: `:start_space_goal_scheduler`, off in tests, which start
  their own with `interval: :manual` and a `:clock`.

  The first tick comes one interval after boot, when the runtimes that lost
  their socket to the restart are back.
  """

  use GenServer

  require Logger

  alias Platform.SpaceGoals.CheckIns

  @interval_ms 60_000

  @doc """
  Options: `:name` (default this module), `:interval` in ms or `:manual`, and
  `:clock`, a function that returns the time.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Tick now; returns the check-ins being sent, in order. For tests."
  @spec tick(GenServer.server()) :: [CheckIns.t()]
  def tick(server \\ __MODULE__), do: GenServer.call(server, :tick)

  @impl true
  def init(opts) do
    state = %{
      interval: Keyword.get(opts, :interval, @interval_ms),
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0)
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:tick, _from, state), do: {:reply, run(state), state}

  @impl true
  def handle_info(:tick, state) do
    schedule(state)
    run(state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule(%{interval: :manual}), do: :ok
  defp schedule(%{interval: ms}), do: Process.send_after(self(), :tick, ms)

  defp run(state) do
    claims = CheckIns.claim_due(state.clock.())

    for claim <- claims do
      Task.Supervisor.start_child(Platform.TaskSupervisor, fn -> deliver(claim) end)
    end

    claims
  rescue
    error ->
      log_error("tick", error)
      []
  catch
    :exit, _reason ->
      Logger.error("[SpaceGoals] tick failed: exit")
      []
  end

  defp deliver(claim) do
    CheckIns.deliver(claim)
  rescue
    error -> log_error("check-in space=#{claim.space_id}", error)
  end

  # The name of the error only: a database error can quote a row, and with it
  # the text of a goal.
  defp log_error(what, error),
    do: Logger.error("[SpaceGoals] #{what} failed: #{inspect(error.__struct__)}")
end
