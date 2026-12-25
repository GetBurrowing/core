defmodule Platform.Rollup.Sweeper do
  @moduledoc """
  Headquarters' purge of raw feed items past the retention window (ADR
  0062, task 01a23287 stage 3): `Platform.Rollup.Intake.purge/1` once an
  hour (`config :platform, :rollup_sweep_ms`). Headquarters installs ONLY:
  `start_link/1` returns `:ignore` unless `Platform.Rollup.Link.role/0` is
  `:parent`, so a never-linked install never runs it.
  """

  use GenServer

  require Logger

  alias Platform.BackgroundSweep
  alias Platform.Rollup.{Intake, Link}

  @default_sweep_ms 60 * 60 * 1000

  @doc "Starts the sweeper, or `:ignore` unless this install is rollup headquarters."
  def start_link(opts \\ []) do
    if safe_role() == :parent do
      GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      :ignore
    end
  end

  @impl GenServer
  def init(opts) do
    interval =
      Keyword.get(opts, :sweep_ms) ||
        Application.get_env(:platform, :rollup_sweep_ms, @default_sweep_ms)

    Process.send_after(self(), :sweep, Keyword.get(opts, :first_sweep_ms, 60_000))
    {:ok, %{interval: interval}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    _ = sweep()
    Process.send_after(self(), :sweep, state.interval)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp sweep do
    BackgroundSweep.turn(__MODULE__, &Intake.purge/0)
  rescue
    error ->
      Logger.warning("[rollup] sweep_failed #{inspect(error.__struct__)}")
  end

  defp safe_role do
    Link.role()
  rescue
    _ -> :none
  end
end
