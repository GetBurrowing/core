defmodule Platform.InstructionPacks.Poller do
  @moduledoc """
  Sequential BEAM pull worker on the existing broker. Tries the next immutable
  version, so a manifest never supplies a destination or controls scheduling.
  Missing releases/network errors leave the last good contents active.
  """
  use GenServer
  alias Platform.BackgroundSweep
  alias Platform.InstructionPacks.{Check, Download, Installer, State}
  alias Platform.Repo

  @default_interval 900_000
  @default_boot_delay_ms 30_000
  @max_retry_base_ms 60_000

  @doc """
  Options: `:interval` (ms between successful polls, default 15 min),
  `:boot_delay_ms` (base of the jittered delay before the first poll,
  default 30 s), `:name` (default `#{inspect(__MODULE__)}`) and `:notify`
  (a pid sent `{:background_sweep_failed, #{inspect(__MODULE__)}, exception_module}`
  on every failed poll).

  The first poll is delayed and every timed poll is rescued
  (`Platform.BackgroundSweep`), so a database stall backs the poller off
  instead of ending it again and again until its keeper
  (`Platform.BackgroundWorkers`) lets it rest.
  """
  def start_link(options),
    do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  @impl true
  def init(options) do
    state = %{
      interval: Keyword.get(options, :interval, @default_interval),
      notify: Keyword.get(options, :notify),
      failures: 0
    }

    boot_delay_ms = Keyword.get(options, :boot_delay_ms, @default_boot_delay_ms)
    Process.send_after(self(), :poll, BackgroundSweep.boot_delay(boot_delay_ms))
    {:ok, state}
  end

  @impl true
  def handle_info(:poll, state) do
    case BackgroundSweep.run(__MODULE__, fn -> poll() end, state.notify) do
      {:ok, _} ->
        Process.send_after(self(), :poll, state.interval)
        {:noreply, %{state | failures: 0}}

      {:error, _exception} ->
        failures = state.failures + 1
        base = min(state.interval, @max_retry_base_ms)
        Process.send_after(self(), :poll, BackgroundSweep.retry_delay(base, failures))
        {:noreply, %{state | failures: failures}}
    end
  end

  def poll(options \\ []) do
    config = Application.get_env(:platform, :instruction_packs, [])
    roots = Keyword.get(config, :trust_roots, %{})

    result =
      with {:ok, snapshot} <- Installer.consent_snapshot() do
        Check.begin_check()

        with {:ok, packs} <- discover(Keyword.get(config, :packs, []), options) do
          results =
            for pack_id <- packs do
              state = Repo.get(State, pack_id)

              opts = Keyword.put(options, :consent_snapshot, snapshot)

              if state && state.pinned_version do
                [Installer.pull_available(pack_id, roots, opts)]
              else
                next = if state && state.version, do: state.version + 1, else: 1

                [
                  Installer.pull(pack_id, next, roots, opts),
                  Installer.pull_available(pack_id, roots, opts)
                ]
              end
            end

          Enum.find(List.flatten(results), fn
            {:error, reason} -> reason not in [:release_unavailable, :pinned]
            _ -> false
          end) || :ok
        end
      end

    Check.finish(result)

    :ok
  end

  defp discover([], options), do: Download.catalog(options)
  defp discover(packs, _options), do: {:ok, packs}
end
