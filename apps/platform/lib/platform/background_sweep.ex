defmodule Platform.BackgroundSweep do
  @moduledoc """
  Shared policy for background workers that sweep the database on a timer
  (task 01a2522c).

  A worker that sweeps synchronously at every (re)start and lets a database
  error escape crash-loops during a short database stall: each restart
  sweeps at once, raises again, and a default supervisor (3 restarts in
  5 s) gives up within milliseconds, taking its whole application with it.
  Every such worker therefore:

    * delays its first sweep by `boot_delay/1`, jittered so restarted
      siblings do not stampede a recovering database;
    * runs each timed sweep through `run/3`, which turns an exception into
      `{:error, exception_module}` instead of a crash;
    * reschedules a failed sweep after `retry_delay/3`, an exponential,
      jittered, capped backoff, and resets to its normal interval on success.

  Pure and process-free, so it can be used by any worker in core or in a
  module, and tested without a process. It names no worker.
  """
  require Logger

  @default_max_ms 300_000

  @doc """
  The delay before a worker's first sweep: a uniform integer in
  `[base_ms, 2 * base_ms]`. Zero only when `base_ms` is zero.
  """
  @spec boot_delay(non_neg_integer()) :: non_neg_integer()
  def boot_delay(base_ms) when is_integer(base_ms) and base_ms >= 0,
    do: base_ms + jitter(base_ms)

  @doc """
  The delay before retrying after `failures` consecutive failures (1-based):
  `d = min(base_ms * 2^(failures - 1), max_ms)`, jittered uniformly into
  `[div(d, 2), d]`.
  """
  @spec retry_delay(non_neg_integer(), pos_integer(), non_neg_integer()) :: non_neg_integer()
  def retry_delay(base_ms, failures, max_ms \\ @default_max_ms)
      when is_integer(base_ms) and base_ms >= 0 and is_integer(failures) and
             is_integer(max_ms) and max_ms >= 0 do
    exponent = max(failures, 1) - 1
    # Cap the exponent so a long outage cannot build a huge integer; the
    # result is clamped to max_ms anyway.
    d = min(base_ms * Integer.pow(2, min(exponent, 32)), max_ms)
    half = div(d, 2)
    half + jitter(d - half)
  end

  @doc """
  Runs `fun` and returns `{:ok, result}`, or `{:error, exception_module}`
  when it raises.

  ANY exception is rescued (`DBConnection.ConnectionError`, `Postgrex.Error`,
  `DBConnection.OwnershipError`, Ecto errors, ...) and logged at `:warning`
  with the exception's struct NAME only, never its message: a
  `Postgrex.Error` message can carry row values. Exits are NOT caught, so a
  supervisor shutdown still stops the worker. When `notify` is a pid it is
  sent `{:background_sweep_failed, worker, exception_module}`.
  """
  @spec run(term(), (-> term()), pid() | nil) :: {:ok, term()} | {:error, module()}
  def run(worker, fun, notify \\ nil) when is_function(fun, 0) do
    {:ok, fun.()}
  rescue
    exception ->
      module = exception.__struct__
      Logger.warning("[#{inspect(worker)}] sweep failed exception=#{inspect(module)}")
      if is_pid(notify), do: send(notify, {:background_sweep_failed, worker, module})
      {:error, module}
  end

  defp jitter(0), do: 0
  defp jitter(span), do: :rand.uniform(span + 1) - 1
end
