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

  ## A timer turn while the database is away (task 01a2aa81)

  A process that works by a timer never ends because the database is away. It
  runs the body of its timer callback in `turn/2`, arms the timer again whatever
  came back, and takes new state only from `{:ok, state}`. Any other fault still
  ends it, or shows as it did. Code inside a turn that handles its own errors
  hands a missing database on with `pass_on_away/3`: only the turn knows that
  nothing was read, and "couldn't read" is never "nothing stored".

  The same for a process that works by events: the event is lost, or kept where
  the process has a place for it, and the process stays. What a process reads when
  it starts, it reads again later (`again_ms/0`) if the database was away.

  Workers with an interval of 5 minutes or more start with `first_delay/2`, so
  they don't all ask the database in the same second after a boot.

  Pure and process-free, so it can be used by any worker in core or in a
  module, and tested without a process. It names no worker.
  """
  require Logger

  alias Platform.DatabaseAway

  @default_max_ms 300_000

  @doc "How long something that needed the database waits for the next try."
  @spec again_ms() :: pos_integer()
  def again_ms, do: 30_000

  @doc """
  The delay before a worker's first sweep: a uniform integer in
  `[base_ms, 2 * base_ms]`. Zero only when `base_ms` is zero.
  """
  @spec boot_delay(non_neg_integer()) :: non_neg_integer()
  def boot_delay(base_ms) when is_integer(base_ms) and base_ms >= 0,
    do: base_ms + jitter(base_ms)

  @doc """
  The delay before the first turn of a worker that then turns every `interval`:
  anywhere in the second half of it, so never later than without a draw. `draw`
  is `:rand.uniform/1`, a number in `1..n`.
  """
  @spec first_delay(pos_integer(), (pos_integer() -> pos_integer())) :: pos_integer()
  def first_delay(interval, draw \\ &:rand.uniform/1)
      when is_integer(interval) and interval > 0 do
    half = div(interval, 2)
    interval - half + draw.(half + 1) - 1
  end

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
  Runs one turn of `worker`: `{:ok, result}`, or `:database_away` when the
  database went missing on the way (`Platform.DatabaseAway`). That logs one line
  with the name of the error only, because a message can carry row values, and
  with `lost`: what didn't happen, for an event with its name and its id.
  Everything else is raised on with its own stack.
  """
  @spec turn(term(), String.t(), (-> result)) :: {:ok, result} | :database_away
        when result: term()
  def turn(worker, lost \\ "turn skipped", fun) when is_function(fun, 0) do
    with {:away, name} <- attempt(fun) do
      Logger.warning("[#{inspect(worker)}] database away, #{lost} exception=#{inspect(name)}")
      :database_away
    end
  end

  @doc """
  Runs `fun` for a task that has one thing to do, `worker`, and answers its result.
  While the database is away it waits `again_ms/0` between two tries, however long
  that takes, with one line for the first of them only. Everything else is raised on.

  Blocks, so for a process of its own. The message `:again` ends a wait early.
  """
  @spec until_done(term(), (-> result)) :: result when result: term()
  def until_done(worker, fun) when is_function(fun, 0) do
    case turn(worker, "waits until it is back", fun) do
      {:ok, result} -> result
      :database_away -> wait_and_try(fun)
    end
  end

  defp wait_and_try(fun) do
    receive do
      :again -> :ok
    after
      again_ms() -> :ok
    end

    case attempt(fun) do
      {:ok, result} -> result
      {:away, _name} -> wait_and_try(fun)
    end
  end

  defp attempt(fun) do
    {:ok, fun.()}
  catch
    kind, reason ->
      if DatabaseAway.away?(kind, reason) do
        note_away()
        {:away, away_name(kind, reason)}
      else
        :erlang.raise(kind, reason, __STACKTRACE__)
      end
  end

  @doc """
  When a worker last found the database away, or nil. Some of them ask it every
  few seconds, so this tells of an outage to those that had nothing to ask.
  """
  @spec away_at() :: DateTime.t() | nil
  def away_at, do: Application.get_env(:platform, :database_away_at)

  # Off in the tests, where a database is taken away on purpose.
  defp note_away do
    if Application.get_env(:platform, :note_database_away, true),
      do: Application.put_env(:platform, :database_away_at, DateTime.utc_now())
  end

  @doc """
  For a `rescue` or `catch` inside a turn: raises a missing database on to
  `turn/2`, and answers `:ok` for everything else.
  """
  @spec pass_on_away(:error | :exit | :throw, term(), Exception.stacktrace()) :: :ok
  def pass_on_away(kind \\ :error, reason, stacktrace) do
    if DatabaseAway.away?(kind, reason), do: :erlang.raise(kind, reason, stacktrace), else: :ok
  end

  defp away_name(:error, %name{}), do: name
  # The connection went while the caller waited for one.
  defp away_name(:exit, _reason), do: DBConnection.ConnectionError

  @doc """
  Runs `fun` and returns `{:ok, result}`, or `{:error, exception_module}`
  when it raises.

  ANY exception is rescued (`DBConnection.ConnectionError`, `Postgrex.Error`,
  `DBConnection.OwnershipError`, Ecto errors, ...) and logged at `:warning`
  with the exception's struct NAME only, never its message: a
  `Postgrex.Error` message can carry row values. The exit of a caller that
  waited for a connection counts as `DBConnection.ConnectionError`. Other exits
  are NOT caught, so a supervisor shutdown still stops the worker. When `notify` is a pid it is
  sent `{:background_sweep_failed, worker, exception_module}`.
  """
  @spec run(term(), (-> term()), pid() | nil) :: {:ok, term()} | {:error, module()}
  def run(worker, fun, notify \\ nil) when is_function(fun, 0) do
    {:ok, fun.()}
  rescue
    exception -> failed(worker, exception.__struct__, notify)
  catch
    :exit, reason ->
      if DatabaseAway.away?(:exit, reason),
        do: failed(worker, away_name(:exit, reason), notify),
        else: :erlang.raise(:exit, reason, __STACKTRACE__)
  end

  defp failed(worker, module, notify) do
    Logger.warning("[#{inspect(worker)}] sweep failed exception=#{inspect(module)}")
    if is_pid(notify), do: send(notify, {:background_sweep_failed, worker, module})
    {:error, module}
  end

  defp jitter(0), do: 0
  defp jitter(span), do: :rand.uniform(span + 1) - 1
end
