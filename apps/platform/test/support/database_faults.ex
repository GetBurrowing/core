defmodule Platform.DatabaseFaults do
  @moduledoc """
  Takes the database away from ONE process, for real (task 01a2aa81).

  `turn!/3` points a worker at a second `Platform.Repo` instance that has the
  fault, lets it handle one message, and gives it the working Repo back:

    * `:refused`: nothing listens there, so the wait for a connection ends with
      `DBConnection.ConnectionError`.
    * `:shut_down`: a small proxy in front of the real server ends the server's
      side of the connection (`pg_terminate_backend/1`) the moment a query
      arrives, and the server answers the query with SQLSTATE 57P01. The proxy
      adds the "ready" that a pooler sends after an error: without it Postgrex
      reads the closed socket next and raises `DBConnection.ConnectionError`.
    * `:pool_gone`: the only connection is taken, and the pool stops while the
      worker waits for it. The waiting process gets an exit, not an exception.

  `start_away!/3` does the same with a process's start.

  `unreadable!/3` instead makes ONE table of the test's own transaction fail with
  a SQLSTATE of choice, for a turn that reads something else first.

  Used by the module apps' tests too.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias Platform.Repo

  @faults [:refused, :shut_down, :pool_gone]

  def faults, do: @faults

  @doc """
  Lets `pid` handle `message` with `fault`. `message` may be a function of the
  pid that makes it work without waiting for the answer.

  Returns `%{down: reason | nil, before:, state:, lines:, timers:}`: the worker's
  state before and after, the lines IT logged (`{level, text}`), and the timers
  it set for itself (`{message, ms}`).
  """
  def turn!(pid, message, fault) do
    {repo, meanwhile} = fault!(fault)
    watched(pid, message, repo, meanwhile)
  end

  @doc "As `turn!/3`, with the working Repo. Also returns how many `queries` ran."
  def turn!(pid, message), do: watched(pid, message, Repo, fn _pid -> :ok end)

  @doc """
  Lets all `pids` handle `message` at the same moment, with one Repo nobody can
  reach. The working Repo is back after it.
  """
  def turn_together!(pids, message) do
    {repo, _meanwhile} = fault!(:refused)
    Enum.each(pids, &use_repo!(&1, repo))
    Enum.each(pids, &send(&1, message))

    for pid <- pids do
      try do
        use_repo!(pid, Repo)
      catch
        :exit, _ -> :ended
      end
    end
  end

  defp watched(pid, message, repo, meanwhile) do
    before = use_repo!(pid, repo)
    ref = Process.monitor(pid)
    seen = watch!(pid)

    if is_function(message), do: message.(pid), else: send(pid, message)
    meanwhile.(pid)

    state =
      try do
        :sys.get_state(pid, 20_000)
      catch
        :exit, _ -> nil
      end

    down =
      receive do
        {:DOWN, ^ref, _, _, reason} -> reason
      after
        0 -> nil
      end

    Process.demonitor(ref, [:flush])
    unwatch!(pid, seen)
    if down == nil, do: use_repo!(pid, Repo)

    Map.merge(collected(pid, seen), %{down: down, before: before, state: state})
  end

  @doc """
  Starts `module` with `arg`, not linked and not named, with `fault` while its
  `init/1` runs and the working Repo after it. Returns `%{pid:, state:, lines:,
  timers:}`.
  """
  def start_away!(module, arg, fault) do
    {repo, meanwhile} = fault!(fault)
    test = self()

    pid =
      :proc_lib.spawn(fn ->
        receive do
          :go -> :ok
        end

        Repo.put_dynamic_repo(repo)
        started = module.init(arg)
        Repo.put_dynamic_repo(Repo)
        send(test, {:started, self(), started})
        with {:ok, state} <- started, do: :gen_server.enter_loop(module, [], state)
      end)

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    ref = Process.monitor(pid)
    seen = watch!(pid)
    send(pid, :go)
    meanwhile.(pid)

    state =
      receive do
        {:started, ^pid, {:ok, state}} -> state
        {:started, ^pid, other} -> flunk("#{inspect(module)} started with #{inspect(other)}")
        {:DOWN, ^ref, _, _, reason} -> flunk("the start ended with #{inspect(reason, limit: 5)}")
      after
        20_000 -> flunk("#{inspect(module)} didn't start")
      end

    Process.demonitor(ref, [:flush])
    unwatch!(pid, seen)
    Map.merge(collected(pid, seen), %{pid: pid, state: state})
  end

  @doc "A `Platform.Repo` instance nobody can reach, for `use_repo!/2`."
  def away_repo! do
    {repo, _meanwhile} = fault!(:refused)
    repo
  end

  @doc "`pid`, a GenServer or a supervisor, uses `repo` from now on. Answers its state."
  def use_repo!(pid, repo) do
    :sys.replace_state(pid, fn state ->
      Repo.put_dynamic_repo(repo)
      state
    end)
  end

  # ── What the worker does ──────────────────────────────────────────────

  defp watch!(pid) do
    id = :"database_faults_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, __MODULE__, %{config: %{to: self(), pid: pid, id: id}})
    :ok = :telemetry.attach(id, [:platform, :repo, :query], &__MODULE__.query/4, {self(), id})

    :erlang.trace_pattern({:erlang, :send_after, :_}, true, [])
    :erlang.trace(pid, true, [:call])
    id
  end

  defp unwatch!(pid, id) do
    :logger.remove_handler(id)
    :telemetry.detach(id)

    try do
      :erlang.trace(pid, false, [:call])
    rescue
      ArgumentError -> :ok
    end

    ref = :erlang.trace_delivered(:all)

    receive do
      {:trace_delivered, :all, ^ref} -> :ok
    end
  end

  @doc false
  def log(%{level: level, msg: msg, meta: %{pid: pid}}, %{config: %{pid: pid} = config}),
    do: send(config.to, {config.id, :line, {level, text(msg)}})

  def log(_event, _config), do: :ok

  defp text({:string, text}), do: IO.chardata_to_string(text)
  defp text(other), do: inspect(other)

  @doc false
  def query(_event, _measurements, _metadata, {to, id}), do: send(to, {id, :query, self()})

  defp collected(pid, id) do
    timers = collect(fn -> receive_timer(pid) end)
    lines = collect(fn -> receive_one(id, :line) end)
    queries = collect(fn -> receive_one(id, :query) end)
    %{timers: timers, lines: lines, queries: Enum.count(queries, &(&1 == pid))}
  end

  defp collect(next) do
    case next.() do
      nil -> []
      {:ok, one} -> [one | collect(next)]
    end
  end

  defp receive_one(id, kind) do
    receive do
      {^id, ^kind, value} -> {:ok, value}
    after
      0 -> nil
    end
  end

  # A bare reference is the deadline of a wait for a connection.
  defp receive_timer(pid) do
    receive do
      {:trace, ^pid, :call, {:erlang, :send_after, [ms, ^pid, message | _]}}
      when not is_reference(message) ->
        {:ok, {message, ms}}
    after
      0 -> nil
    end
  end

  @doc """
  The timers `module.init/1` sets, `[{message, ms}]`. The random draws are the
  same in every run.
  """
  def init_timers(module, arg) do
    test = self()

    pid =
      spawn(fn ->
        receive do
          :go -> :ok
        end

        :rand.seed(:exsss, 1)
        send(test, {:init, module.init(arg)})
        Process.sleep(:infinity)
      end)

    :erlang.trace_pattern({:erlang, :send_after, :_}, true, [])
    :erlang.trace(pid, true, [:call])
    send(pid, :go)
    assert_receive {:init, _}, 5_000
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, 5_000
    timers = collect(fn -> receive_timer(pid) end)
    Process.exit(pid, :kill)
    timers
  end

  # ── The faults ────────────────────────────────────────────────────────

  @doc "Runs `fun` in this process with `fault`, and the working Repo again after it."
  def with_fault!(fault, fun) do
    {repo, meanwhile} = fault!(fault)
    test = self()
    helper = spawn_link(fn -> meanwhile.(test) end)
    Repo.put_dynamic_repo(repo)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(Repo)
      Process.unlink(helper)
    end
  end

  defp fault!(:refused) do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    repo = repo!(hostname: "127.0.0.1", port: port, queue_target: 20, queue_interval: 40)
    {repo, fn _pid -> :ok end}
  end

  defp fault!(:shut_down) do
    control = repo!([])
    name = "database_faults_#{System.unique_integer([:positive])}"
    proxy = proxy!(control, name)

    repo =
      repo!(
        hostname: "127.0.0.1",
        port: proxy.port,
        parameters: [application_name: name],
        queue_target: 5_000
      )

    # Connected, and its types are known, before the first query is refused.
    in_repo(repo, fn -> Repo.query!("SELECT 1") end)
    :atomics.put(proxy.armed, 1, 1)
    {repo, fn _pid -> :ok end}
  end

  defp fault!(:pool_gone) do
    repo = repo!(queue_target: 60_000)
    test = self()

    holder =
      spawn(fn ->
        Repo.put_dynamic_repo(repo)

        Repo.checkout(fn ->
          send(test, :connection_taken)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :connection_taken, 10_000

    {repo,
     fn pid ->
       wait_for_checkout!(pid)
       stop_pool(repo)
       Process.exit(holder, :kill)
     end}
  end

  # The pool ends first, so that nobody gets the connection that came back.
  defp stop_pool(repo) do
    %{pid: pool} = Ecto.Adapter.lookup_meta(repo)
    Process.exit(pool, :kill)
  end

  defp wait_for_checkout!(pid, tries \\ 1_000) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, trace} ->
        cond do
          Enum.any?(trace, &match?({DBConnection.Holder, _, _, _}, &1)) -> :ok
          tries == 0 -> flunk("#{inspect(pid)} never waited for a connection")
          true -> Process.sleep(5) && wait_for_checkout!(pid, tries - 1)
        end

      nil ->
        :ok
    end
  end

  defp repo!(opts) do
    opts =
      Keyword.merge(
        [name: nil, pool: DBConnection.ConnectionPool, pool_size: 1, log: false],
        opts
      )

    start_supervised!(Supervisor.child_spec({Repo, opts}, id: make_ref()))
  end

  defp in_repo(repo, fun) do
    previous = Repo.put_dynamic_repo(repo)

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous)
    end
  end

  # ── The proxy ─────────────────────────────────────────────────────────

  defp proxy!(control, name) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listener)
    armed = :atomics.new(1, [])
    end_backends = fn -> in_repo(control, fn -> end_backends(name) end) end
    pid = spawn_link(fn -> accept(listener, armed, end_backends) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listener)
    end)

    %{port: port, armed: armed}
  end

  defp end_backends(name) do
    Repo.query!(
      "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = $1",
      [name]
    )
  end

  defp accept(listener, armed, end_backends) do
    {:ok, client} = :gen_tcp.accept(listener)

    pid =
      spawn(fn ->
        receive do
          :go -> :ok
        end

        config = Repo.config()
        host = String.to_charlist(config[:hostname])
        {:ok, server} = :gen_tcp.connect(host, config[:port] || 5432, [:binary, active: true])
        :inet.setopts(client, active: true)
        forward(client, server, armed, end_backends)
      end)

    :ok = :gen_tcp.controlling_process(client, pid)
    send(pid, :go)
    accept(listener, armed, end_backends)
  end

  defp forward(client, server, armed, end_backends) do
    receive do
      # Parse, Bind, Close or a simple query; what a connection says while it is being
      # set up begins with other bytes.
      {:tcp, ^client, <<type, _::binary>> = data} when type in ~c"PBCQ" ->
        if :atomics.get(armed, 1) == 1, do: end_backends.(), else: :gen_tcp.send(server, data)
        forward(client, server, armed, end_backends)

      {:tcp, ^client, data} ->
        :gen_tcp.send(server, data)
        forward(client, server, armed, end_backends)

      # The server's last word, an error.
      {:tcp, ^server, <<"E", _::binary>> = data} ->
        ready = if :atomics.get(armed, 1) == 1, do: <<"Z", 5::32, "I">>, else: ""
        :gen_tcp.send(client, [data, ready])
        forward(client, server, armed, end_backends)

      {:tcp, ^server, data} ->
        :gen_tcp.send(client, data)
        forward(client, server, armed, end_backends)

      _closed ->
        :gen_tcp.close(client)
        :gen_tcp.close(server)
    end
  end

  # ── One table ─────────────────────────────────────────────────────────

  @doc """
  Reading `table` fails with SQLSTATE `code` until `readable!/1`; with `column:`
  only reading that column of it does. Needs the test's sandbox transaction.
  """
  def unreadable!(table, code \\ "57P01", opts \\ []) do
    Repo.query!("""
    CREATE FUNCTION unreadable_#{table}() RETURNS boolean LANGUAGE plpgsql STABLE AS
    $$ BEGIN RAISE EXCEPTION 'secret row value' USING ERRCODE = '#{code}'; END $$
    """)

    Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_real")

    %{rows: columns} =
      Repo.query!(
        "SELECT column_name FROM information_schema.columns " <>
          "WHERE table_schema = 'public' AND table_name = $1 ORDER BY ordinal_position",
        ["#{table}_real"]
      )

    column = opts[:column]

    select =
      Enum.map_join(columns, ", ", fn
        [^column] ->
          ~s|CASE WHEN unreadable_#{table}() THEN NULL ELSE "#{column}" END AS "#{column}"|

        [name] ->
          ~s("#{name}")
      end)

    where = if column, do: "", else: " WHERE unreadable_#{table}()"
    Repo.query!("CREATE VIEW #{table} AS SELECT #{select} FROM #{table}_real#{where}")
    :ok
  end

  def readable!(table) do
    Repo.query!("DROP VIEW #{table}")
    Repo.query!("ALTER TABLE #{table}_real RENAME TO #{table}")
    Repo.query!("DROP FUNCTION unreadable_#{table}()")
    :ok
  end
end
