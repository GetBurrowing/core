defmodule Platform.SignInAdmin.IdentityDeletion.Sweeper do
  @moduledoc """
  Repeats open requests of `Platform.SignInAdmin.IdentityDeletion` every ten
  minutes. A request is never given up: it ends when pocket-id confirms.
  """

  use GenServer

  alias Platform.BackgroundSweep
  alias Platform.SignInAdmin.IdentityDeletion

  @tick_interval_ms :timer.minutes(10)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Process.send_after(self(), :tick, BackgroundSweep.first_delay(@tick_interval_ms))
    {:ok, %{}}
  end

  @impl true
  def handle_info(:tick, state) do
    BackgroundSweep.run(__MODULE__, &IdentityDeletion.retry_pending/0)
    Process.send_after(self(), :tick, @tick_interval_ms)
    {:noreply, state}
  end
end
