defmodule Platform.AppStop do
  @moduledoc """
  How core stops when its container is told to (task 01a2abf5).

  `docker stop` sends SIGTERM and kills after a grace period, 10 seconds unless
  somebody set another one, and nothing brings another one to an install that already
  runs. So everything here fits into that:

    1. For up to 7 seconds core goes on answering everything, as long as requests that
       were running when the signal came still run: an agent's model call, an upload.
       With nothing running it stops at once. `draining?/0` is true meanwhile. If the
       database is away, only requests that go on without it are worth that wait
       (`needs_no_database/0`): every other one can only fail.
    2. The requests that still run are cut, all at the same moment. The web server
       would stop them one after the other, each with its own wait.
    3. The app stops. `stopping?/0` is true from then on: what a process writes when it
       is ended for good would be wrong for every one of them now. When the last one
       ended, the VM ends at once: the libraries below the app have nothing to finish,
       and taking them down one by one took a second in which nobody was answered.

  A process that is busy for longer, with a mailbox somewhere else for example, would
  hold up step 3 by up to 5 seconds, with nobody answering. So the VM ends what still
  hangs 3 seconds after that step began, and 9 seconds after the signal at the latest.
  If even that doesn't happen, the container is killed, as it always was before.

  A stop that doesn't come by signal (`System.stop/1`) has no step 1 and 2.
  """

  require Logger

  @table :app_stop
  @drain_ms 7_000
  @end_ms 9_000
  @stop_ms 3_000
  @look_ms 50
  # Younger ones are done in a moment. The web server gives them a second.
  @young_ms 1_000
  @database_ms 1_000

  @doc """
  The table and the count of running requests. Called by the application's start
  process, which owns the table for as long as the app runs.
  """
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, write_concurrency: true])

    _ =
      :telemetry.attach_many(
        __MODULE__,
        for(event <- [:start, :stop, :exception], do: [:bandit, :request, event]),
        &__MODULE__.handle_request/4,
        nil
      )

    :ok
  end

  @doc "Wait for running requests when the container is stopped. For a release only."
  @spec trap() :: :ok
  def trap do
    # Runs before the VM's own handler of the signal, which then stops the app.
    {:ok, _} = System.trap_signal(:sigterm, __MODULE__, fn -> on_sigterm() end)
    :ok
  end

  @doc "Core was told to stop, and still answers."
  @spec draining?() :: boolean()
  def draining?, do: read(:phase) == :draining

  @doc "The whole app stops: not one process of it, all of them."
  @spec stopping?() :: boolean()
  def stopping?, do: read(:phase) == :stopping

  @doc "The whole app stops and the database can't be reached, so nothing can be saved."
  @spec stopping_without_database?() :: boolean()
  def stopping_without_database?, do: stopping?() and read(:database) == :away

  @doc """
  Called by a request that from now on only passes on what somebody else sends, like a
  model's answer: a stop waits for it even while the database is away.
  """
  @spec needs_no_database() :: :ok
  def needs_no_database do
    _ = :ets.update_element(@table, {:request, self()}, {3, true})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  # A request that is upgraded to a socket ends here with the upgrade. A long poll is
  # an open page that waits, not work.
  def handle_request([:bandit, :request, :start], _measurements, metadata, _config) do
    unless match?(%{conn: %{request_path: "/live/longpoll"}}, metadata),
      do: write({{:request, self()}, now(), false})
  end

  def handle_request([:bandit, :request, _ended], _measurements, _metadata, _config),
    do: forget({:request, self()})

  @doc false
  def on_sigterm(opts \\ []) do
    halt = Keyword.get(opts, :halt, &halt/0)
    write({:halt, halt})
    end_after(Keyword.get(opts, :end_ms, @end_ms), "the signal", halt)
    drain(Keyword.get(opts, :drain_ms, @drain_ms), Keyword.get(opts, :database?, &database?/0))
  end

  @doc false
  def drain(drain_ms, ask \\ fn -> true end) do
    until = now() + drain_ms
    running = requests()
    write({:phase, :draining})
    database = note_database(ask)

    worth =
      if database == :away,
        do: Enum.filter(running, fn {_pid, _since, without?} -> without? end),
        else: running

    if worth != [] do
      Logger.info("[AppStop] told to stop, waiting for #{length(worth)} running requests")
      wait(worth, until)
    end

    # It may have come or gone meanwhile. Without it, a request that needs it is not
    # done in a moment either.
    database = if worth == [], do: database, else: note_database(ask)
    young_ms = if database == :away, do: 0, else: @young_ms
    cut = for {pid, since, _} <- requests(), now() - since >= young_ms, do: pid
    if cut != [], do: Logger.warning("[AppStop] cutting #{length(cut)} running requests")
    Enum.each(cut, &Process.exit(&1, :kill))
    :ok
  end

  @doc """
  From the application's `prep_stop/1`, so in every orderly stop. Asks whether the
  database is there, unless `drain/2` just did: without it, no process should try for
  itself.
  """
  @spec stopping(keyword()) :: :ok
  def stopping(opts \\ []) do
    if halt = read(:halt),
      do: end_after(Keyword.get(opts, :stop_ms, @stop_ms), "the stop began", halt)

    if read(:database) == nil, do: note_database(Keyword.get(opts, :database?, &database?/0))
    write({:phase, :stopping})

    Logger.info(
      "[AppStop] stopping, with #{routers()} task routers" <>
        if(read(:database) == :away, do: ", without the database", else: "")
    )
  end

  @doc "From the application's `stop/1`: every process of the app has ended."
  @spec stopped((-> any())) :: any()
  def stopped(halt \\ fn -> System.halt(0) end), do: if(read(:halt), do: halt.())

  @doc false
  # For tests: as if nobody had told the app to stop.
  def reset, do: Enum.each([:phase, :database, :halt], &forget/1)

  defp wait(running, until) do
    # The same connection may be at its next request already: that is a new one.
    known = Map.new(running, fn {pid, since, _} -> {pid, since} end)
    left = for {pid, since, _} = row <- requests(), known[pid] == since, do: row

    if left != [] and now() < until do
      Process.sleep(@look_ms)
      wait(left, until)
    end
  end

  # A connection that died without a word left its row.
  defp requests do
    for {{:request, pid}, since, without?} <- :ets.tab2list(@table),
        Process.alive?(pid),
        do: {pid, since, without?}
  end

  # Not linked, and no child of the app: it has to outlive both.
  defp end_after(ms, what, halt) do
    spawn(fn ->
      Process.sleep(ms)
      Logger.error("[AppStop] not stopped #{ms} ms after #{what}, ending now")
      # Long enough for the line to get out.
      Process.sleep(100)
      halt.()
    end)
  end

  defp halt, do: :erlang.halt(1, flush: false)

  defp note_database(ask) do
    answer = if ask.(), do: :there, else: :away
    write({:database, answer})
    answer
  end

  defp database? do
    Platform.DatabaseAway.Check.answers?(Platform.DatabaseAway.Check, @database_ms)
  end

  defp routers do
    DynamicSupervisor.count_children(Platform.Orchestration.TaskRouterSupervisor).active
  catch
    :exit, _ -> 0
  end

  defp read(key) do
    case :ets.lookup(@table, key) do
      [{_, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp write(row) do
    :ets.insert(@table, row)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp forget(key) do
    :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
end
