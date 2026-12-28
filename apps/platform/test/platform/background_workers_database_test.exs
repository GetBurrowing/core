defmodule Platform.BackgroundWorkersDatabaseTest do
  @moduledoc """
  A process that works by a timer never ends because the database is away (task
  01a2aa81). Every worker below gets its own timer message in each of the three
  real faults of `Platform.DatabaseFaults`: it stays the same process with the same
  state, logs one line and arms its timer again; with the database back its next
  turn asks it again.

  The second half: "couldn't read" is never taken for "nothing stored".
  """
  use Platform.DataCase, async: false

  import Platform.DatabaseFaults

  alias Platform.Calendar.RefreshWorker, as: CalendarRefresh
  alias Platform.Calendar.Subscription
  alias Platform.Chat.{Attachment, AttachmentReaper}
  alias Platform.Orchestration.{TaskRouterSupervisor, TaskRouterWatcher}
  alias Platform.Tasks.DeployMergeReconciler

  @moduletag :capture_log

  defmodule Runner do
    def available?, do: :ok
    def merged_pr(_), do: {:ok, nil}
  end

  @minute 60_000

  # {worker, init argument, its timer message, the delay it then sets}
  @workers [
    {AttachmentReaper, [], :tick, 5 * @minute},
    {DeployMergeReconciler, [], :tick, 5 * @minute},
    {TaskRouterWatcher, [], :reconcile, 5 * @minute},
    {CalendarRefresh, [], :tick, 10_000}
  ]

  # Workers with an interval of 5 minutes or more, whose first turn used to come one
  # interval after the start.
  @first_turn_spread [AttachmentReaper, DeployMergeReconciler, TaskRouterWatcher]

  setup do
    env!(:deploy_merge_reconciler, merge_runner: Runner)
    env!(:task_router_watcher_reconcile, true)
  end

  defp env!(key, value) do
    previous = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:platform, key, value)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  # Not linked and not named: a worker that ends is seen, and doesn't end the test.
  defp start!(worker, arg) do
    {:ok, pid} = GenServer.start(worker, arg)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    _ = :sys.get_state(pid)
    pid
  end

  defp one_line!(turn, worker) do
    assert [{:warning, line}] = turn.lines
    assert line =~ "[#{inspect(worker)}] database away, turn skipped exception="
    refute line =~ "\n"
    line
  end

  # Mutants: the exit clause removed; the timer not armed after :database_away -> red.
  for {{worker, arg, message, delay}, n} <- Enum.with_index(@workers), fault <- faults() do
    test "#{n} #{inspect(worker)} outlives #{fault}" do
      {worker, arg, message, delay} = unquote(Macro.escape({worker, arg, message, delay}))
      pid = start!(worker, arg)

      turn = turn!(pid, message, unquote(fault))
      assert turn.down == nil, "ended with #{inspect(turn.down, limit: 5)}"
      assert turn.state == turn.before
      assert turn.timers == [{message, delay}]
      one_line!(turn, worker)

      next = turn!(pid, message)
      assert next.down == nil
      assert next.queries > 0
      refute Enum.any?(next.lines, fn {_level, line} -> line =~ "database away" end)
    end
  end

  # As measured: they turn together, and more than 3 restarts within 5 s end a
  # supervisor with the default limits, which the application's has.
  test "all of them turning while the database is away leave their supervisor alone" do
    children =
      for {w, arg, _, _} <- @workers, do: %{id: w, start: {GenServer, :start_link, [w, arg]}}

    supervisor =
      start_supervised!(%{
        id: :parent,
        type: :supervisor,
        start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
      })

    before = Supervisor.which_children(supervisor)

    for {worker, _, message, _} <- @workers do
      {_, pid, _, _} = List.keyfind(before, worker, 0)
      assert turn!(pid, message, :refused).down == nil
    end

    assert Supervisor.which_children(supervisor) == before
  end

  # Mutant: `first_delay/2` returns the interval -> red in BackgroundSweepTest too.
  test "the workers with a long interval don't all begin in the same second" do
    for worker <- @first_turn_spread do
      {_, arg, message, interval} = List.keyfind(@workers, worker, 0)
      assert [{^message, ms}] = init_timers(worker, arg)
      assert ms >= div(interval, 2) and ms < interval, "#{inspect(worker)}: #{ms}"
    end
  end

  # ── A real fault still ends the worker ─────────────────────────────────

  test "a real fault ends the worker" do
    for {worker, table, code} <- [
          {AttachmentReaper, "chat_attachments", "42P01"},
          {AttachmentReaper, "chat_attachments", "23505"},
          {DeployMergeReconciler, "validations", "42501"},
          {CalendarRefresh, "calendar_subscriptions", "08006"},
          {TaskRouterWatcher, "tasks", "42P01"}
        ] do
      {_, arg, message, _} = List.keyfind(@workers, worker, 0)
      pid = start!(worker, arg)
      unreadable!(table, code)
      turn = turn!(pid, message)
      readable!(table)
      assert {%Postgrex.Error{postgres: %{pg_code: ^code}}, _stack} = turn.down
      refute Enum.any?(turn.lines, fn {_level, line} -> line =~ "database away" end)
    end
  end

  # A message can carry a row's values.
  test "the line names the error, never its message" do
    pid = start!(AttachmentReaper, [])
    unreadable!("chat_attachments")
    assert one_line!(turn!(pid, :tick), AttachmentReaper) =~ "exception=Postgrex.Error"
  end

  # ── The next turn does the work ────────────────────────────────────────

  test "an attachment that expired in the outage is swept in the next turn" do
    {:ok, space} =
      Platform.Chat.create_space(%{name: "Away", slug: "away-reaper", kind: "channel"})

    {:ok, row} =
      Platform.Chat.create_attachment(%{
        space_id: space.id,
        filename: "p.bin",
        content_type: "application/octet-stream",
        byte_size: 1,
        storage_key: "chat/away/#{Ecto.UUID.generate()}.bin",
        state: "pending",
        upload_expires_at: DateTime.add(DateTime.utc_now(), -60)
      })

    pid = start!(AttachmentReaper, [])
    assert turn!(pid, :tick, :refused).down == nil
    assert Repo.get(Attachment, row.id)
    assert turn!(pid, :tick).down == nil
    assert Repo.get(Attachment, row.id) == nil
  end

  test "a calendar that was due in the outage is tried in the next turn" do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(
        Platform.Accounts.User.changeset(%Platform.Accounts.User{}, %{
          email: "away-#{n}@example.com",
          name: "Away",
          oidc_sub: "oidc-away-#{n}"
        })
      )

    # An address that is refused before anything is sent.
    row =
      Repo.insert!(%Subscription{owner_id: user.id, name: "Away", url: "https://127.0.0.1/x.ics"})

    pid = start!(CalendarRefresh, [])
    assert turn!(pid, :tick, :refused).down == nil
    assert Repo.get(Subscription, row.id).attempted_at == nil
    assert turn!(pid, :tick).down == nil
    assert Repo.get(Subscription, row.id).attempted_at
  end

  # ── "Couldn't read" is never "nothing stored" ──────────────────────────

  # Mutant: the watcher goes on with an empty list -> red.
  test "a task's router isn't stopped because the list of tasks couldn't be read" do
    for fault <- [:unreadable | faults()] do
      pid = start!(TaskRouterWatcher, [])
      router = router!()

      if fault == :unreadable do
        unreadable!("tasks")
        one_line!(turn!(pid, :reconcile), TaskRouterWatcher)
        readable!("tasks")
      else
        one_line!(turn!(pid, :reconcile, fault), TaskRouterWatcher)
      end

      assert Process.alive?(router)

      # It would have been: no such task is stored.
      turn!(pid, :reconcile)
      refute Process.alive?(router)
    end
  end

  test "the watcher starts without the database, and its next tick reconciles" do
    unreadable!("tasks")
    pid = start!(TaskRouterWatcher, [])
    readable!("tasks")
    router = router!()
    assert turn!(pid, :reconcile).down == nil
    refute Process.alive?(router)
  end

  # Stands in for the router of a task that isn't stored.
  defp router! do
    name = {:via, Registry, {Platform.Orchestration.Registry, Ecto.UUID.generate()}}

    {:ok, router} =
      DynamicSupervisor.start_child(TaskRouterSupervisor, %{
        id: Agent,
        restart: :temporary,
        start: {Agent, :start_link, [fn -> :ok end, [name: name]]}
      })

    router
  end
end
