defmodule Platform.SupportAccess.Sweeper do
  @moduledoc """
  The support access tick (task 01a1b362 stage 1, ADR 0059): every
  `Config.sweep_interval_ms/0` (60 s) it runs `Platform.SupportAccess.sweep/1`,
  which ends expired sessions, rewrites the host state file, ingests shell
  events and prunes nonces and codes. `Process.send_after/3` ticks, the
  `Platform.Federation.Peers.NonceCache` style; core has no Oban.

  A failing tick is logged and the next one runs on schedule, so a database
  blip cannot leave a session running past its `not_after` for longer than
  one interval after the database is back. Disabled in `config/test.exs`
  (`:start_support_access_sweeper`); tests call `tick/1` or
  `SupportAccess.sweep/1`.

  Dormant without a vendor key: when `Config.configured?/0` is false a tick
  does nothing at all (no state file write, no settings row update, no shell
  event ingest, no audit row), so an install that never set
  `SUPPORT_VENDOR_KEYS` gets no host file and no per-minute bookkeeping. The
  check runs on every tick, not once at boot, so it follows the config. A
  state file left by an earlier configured boot is not rewritten; the host
  script still checks each session's `not_after` and fails closed.
  """
  use GenServer

  require Logger

  alias Platform.SupportAccess
  alias Platform.SupportAccess.Config

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    schedule()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:tick, state) do
    tick()
    schedule()
    {:noreply, state}
  end

  @doc """
  One tick. Runs `SupportAccess.sweep/1` and returns `:ok` (also when the
  sweep fails, which is logged) when a vendor key is configured; otherwise
  touches nothing and returns `:not_configured`.
  """
  @spec tick(DateTime.t()) :: :ok | :not_configured
  def tick(now \\ DateTime.utc_now()) do
    if Config.configured?() do
      try do
        SupportAccess.sweep(now)
      rescue
        e -> Logger.warning("[support_access] sweep failed: #{Exception.message(e)}")
      catch
        kind, reason ->
          Logger.warning("[support_access] sweep failed: #{inspect({kind, reason})}")
      end

      :ok
    else
      :not_configured
    end
  end

  defp schedule, do: Process.send_after(self(), :tick, Config.sweep_interval_ms())
end
