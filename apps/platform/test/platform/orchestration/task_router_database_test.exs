defmodule Platform.Orchestration.TaskRouterDatabaseTest do
  @moduledoc """
  A database that is away ends no task's router (task 01a2aa81). Every router works
  by one-shot timers and by events that come once: a turn that loses the database
  keeps the state as it was and handles the same message again, in its order.
  Nothing is dispatched twice for it, and no alarm goes off for a time in which
  nobody could acknowledge anything.

  The faults are real: see `Platform.DatabaseFaults`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query
  import Platform.DatabaseFaults

  alias Platform.Orchestration.{
    LeaseManager,
    TaskRouter,
    TaskRouterSupervisor,
    TaskRouterWatcher
  }

  alias Platform.Tasks

  @moduletag :capture_log
  @again 30_000

  setup do
    {:ok, project} = Tasks.create_project(%{name: "Away #{System.unique_integer([:positive])}"})
    {:ok, task} = Tasks.create_task(%{project_id: project.id, title: "Away"})
    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})
    {:ok, stage} = Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "coding"})
    {:ok, _} = Tasks.create_validation(%{stage_id: stage.id, kind: "test_pass"})
    on_exit(fn -> LeaseManager.clear(task.id) end)
    assignee = %{type: :federated, id: "away-#{System.unique_integer([:positive])}"}
    %{task: task, plan: plan, stage: stage, assignee: assignee}
  end

  # Not linked and not named, and done with its first dispatch. It hears nothing but
  # what a test sends it.
  defp router!(%{task: task, assignee: assignee}) do
    {:ok, pid} = GenServer.start(TaskRouter, %{task_id: task.id, assignee: assignee})
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    :sys.replace_state(pid, fn state ->
      Phoenix.PubSub.unsubscribe(Platform.PubSub, "tasks:board")
      state
    end)

    settle!(pid)
    pid
  end

  defp settle!(pid, tries \\ 200) do
    state = :sys.get_state(pid)
    {:message_queue_len, waiting} = Process.info(pid, :message_queue_len)

    cond do
      state.dispatch_timer == nil and waiting == 0 -> state
      tries == 0 -> flunk("the router never came to rest")
      true -> Process.sleep(20) && settle!(pid, tries - 1)
    end
  end

  defp running!(stage), do: update!(stage, status: "running", started_at: DateTime.utc_now())
  defp update!(row, changes), do: row |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp lease!(%{task: task, stage: stage, assignee: assignee}, ago_s) do
    began = DateTime.add(DateTime.utc_now(), -ago_s)
    LeaseManager.clear(task.id)
    LeaseManager.record_dispatch(task.id, stage.id, "coding", began, assignee.id)
  end

  defp one_line!(turn, module) do
    assert [{:warning, line}] = turn.lines
    assert line =~ "[#{inspect(module)}] database away, "
    refute line =~ "\n"
    line
  end

  defp message!(:task_updated, c), do: {:task_updated, %{c.task | status: "in_progress"}}
  defp message!(:stage_transitioned, c), do: {:stage_transitioned, c.stage}
  defp message!(:dependency_completed, _c), do: {:dependency_completed, Ecto.UUID.generate()}

  defp message!(:plan_updated, c),
    do: {:plan_updated, %{id: c.plan.id, task_id: c.task.id, status: "approved"}}

  defp message!(:awaiting_human_reminder, _c), do: {:awaiting_human_reminder, "lease"}

  defp message!(name, c) when name in [:check_no_ack, :check_safety_net] do
    lease!(c, 24 * 3_600)
    name
  end

  defp message!(name, _c), do: name

  # Mutant: the message is dropped -> red.
  for name <-
        [:dispatch_now, :check_no_ack, :check_safety_net, :reassess_dependency_waits] ++
          [:task_updated, :stage_transitioned, :plan_updated, :dependency_completed] ++
          [:awaiting_human_reminder],
      fault <- faults() do
    test "#{name} outlives #{fault} and is handled later, once", context do
      name = unquote(name)
      pid = router!(context)
      message = message!(name, context)
      # What a reminder needs to be about something.
      :sys.replace_state(pid, &%{&1 | awaiting_human_key: {context.stage.id, "lease"}})

      turn = turn!(pid, message, unquote(fault))
      assert turn.down == nil, "ended with #{inspect(turn.down, limit: 5)}"
      assert turn.state == %{turn.before | held: [message]}
      # The only timer: a message that sets its own next one does so when it's done.
      assert turn.timers == [{:handle_held, @again}]
      line = one_line!(turn, TaskRouter)
      assert line =~ context.task.id and line =~ to_string(name)

      # Still away: it waits on, and is still one.
      turn = turn!(pid, :handle_held, unquote(fault))
      assert turn.state.held == [message]
      assert turn.timers == [{:handle_held, @again}]

      back = turn!(pid, :handle_held)
      assert back.down == nil
      assert back.state.held == []
      refute Enum.any?(back.timers, &match?({:handle_held, _}, &1))

      next_timer!(name, back.timers)
    end
  end

  # A new window from now on, watched by one timer.
  defp next_timer!(name, timers) when name in [:check_no_ack, :check_safety_net] do
    assert [{^name, ms}] = timers
    assert ms > 280_000
  end

  defp next_timer!(:reassess_dependency_waits, timers),
    do: assert([{:reassess_dependency_waits, _ms}] = timers)

  defp next_timer!(_name, _timers), do: :ok

  # Measured: 3 to 9 routers whose timers came together ended their supervisor, and
  # then no router ran until the watcher's next tick.
  test "many routers at the same moment keep their pids, and so does their supervisor",
       %{task: task, assignee: assignee} do
    supervisor = Process.whereis(TaskRouterSupervisor)

    pids =
      for n <- 1..9 do
        {:ok, other} = Tasks.create_task(%{project_id: task.project_id, title: "Away #{n}"})
        {:ok, pid} = TaskRouterSupervisor.start_assignment(other.id, assignee)

        on_exit(fn ->
          TaskRouterSupervisor.stop_assignment(other.id)
          LeaseManager.clear(other.id)
        end)

        settle!(pid)
        pid
      end

    # The board tells every router about every task; those wait too.
    timers = [:reassess_dependency_waits, :dispatch_now]

    for message <- timers ++ [:handle_held] do
      turn_together!(pids, message)
      assert Enum.all?(pids, &Process.alive?/1)
    end

    children = for {_, pid, _, _} <- DynamicSupervisor.which_children(supervisor), do: pid
    assert pids -- children == []
    assert Process.whereis(TaskRouterSupervisor) == supervisor

    for pid <- pids do
      assert Enum.filter(:sys.get_state(pid).held, &is_atom/1) == timers
      send(pid, :handle_held)
      assert :sys.get_state(pid).held == []
    end
  end

  # The older event last would take the lease of the stage that began since.
  test "events that come while a router waits are handled in their order", context do
    pid = router!(context)
    {:ok, second} = Tasks.create_stage(%{plan_id: context.plan.id, position: 2, name: "b"})
    first = running!(context.stage)
    turn!(pid, {:stage_transitioned, first}, :refused)
    passed = update!(first, status: "passed")
    second = running!(second)
    events = for stage <- [first, passed, second], do: {:stage_transitioned, stage}

    for event <- tl(events) do
      turn = turn!(pid, event)
      assert turn.queries == 0
      assert turn.timers == []
    end

    assert turn!(pid, :handle_held, :refused).state.held == events

    # Away again at the first of them: the others wait on behind it.
    unreadable!("plans")
    turn = turn!(pid, :handle_held)
    readable!("plans")
    assert turn.state.held == events
    assert turn.timers == [{:handle_held, @again}]

    back = turn!(pid, :handle_held)
    assert back.state.held == []
    assert back.state.current_stage_id == second.id
  end

  # Mutant: any error is waited for -> red.
  test "a real fault still ends a router", context do
    for {message, table} <- [dispatch_now: "tasks", reassess_dependency_waits: "execution_leases"] do
      pid = router!(context)
      unreadable!(table, "42P01")
      turn = turn!(pid, message)
      readable!(table)
      assert {%Postgrex.Error{postgres: %{pg_code: "42P01"}}, _stack} = turn.down
      refute Enum.any?(turn.timers, &match?({:handle_held, _}, &1))
      LeaseManager.clear(context.task.id)
    end
  end

  describe "a stage somebody was sent" do
    setup context do
      stage = running!(context.stage)
      task = update!(context.task, status: "in_progress")
      Phoenix.PubSub.subscribe(Platform.PubSub, "runtime:#{context.assignee.id}")
      context = %{context | stage: stage, task: task}
      pid = router!(context)
      assert dispatches() == 1
      Map.put(context, :pid, pid)
    end

    defp dispatches(n \\ 0) do
      receive do
        %Phoenix.Socket.Broadcast{event: "attention"} -> dispatches(n + 1)
      after
        0 -> n
      end
    end

    defp alarms(task) do
      Repo.all(
        from(m in Platform.Chat.Message,
          where: like(m.content, "Blocker reported:%"),
          join: s in Platform.Chat.Space,
          on: s.id == m.space_id,
          where: fragment("?->>'task_id'", s.metadata) == ^task.id,
          select: m.content
        )
      )
    end

    defp outage!(pid, messages) do
      for message <- messages do
        turn = turn!(pid, message, :refused)
        assert turn.down == nil
        refute Enum.any?(turn.timers, &match?({:check_no_ack, _}, &1))
      end

      turn!(pid, :handle_held)
      settle!(pid)
    end

    # Every message of a router that comes due in an outage of ten minutes.
    @due [:reassess_dependency_waits, :check_no_ack, :dispatch, :check_safety_net]

    test "and that is acknowledged isn't sent out again, and no alarm goes off", context do
      acked!(context)
      lease!(context, 600)
      :ok = LeaseManager.record_ack(context.task.id, context.assignee.id)
      state = outage!(context.pid, @due)

      assert state.status == :running
      assert dispatches() == 0
      assert alarms(context.task) == []
      assert LeaseManager.get(context.task.id).ack_at
      assert Repo.reload!(context.task).status == "in_progress"
    end

    # Mutant: the alarm's time runs on in the outage -> red.
    test "and that isn't acknowledged yet gets a new time for it, and then the alarm", context do
      lease!(context, 600)
      state = outage!(context.pid, [:reassess_dependency_waits, :check_no_ack, :check_safety_net])

      assert state.status == :running
      assert dispatches() == 0
      assert alarms(context.task) == []
      lease = LeaseManager.get(context.task.id)
      refute lease.no_ack_fired? or lease.safety_net_fired?
      assert DateTime.diff(lease.no_ack_at, DateTime.utc_now()) in 290..300

      # Still nobody at the end of it: that is a missing acknowledgement.
      :ets.insert(
        :orchestration_lease_manager,
        {context.task.id, %{lease | no_ack_at: DateTime.add(DateTime.utc_now(), -1)}}
      )

      assert turn!(context.pid, :check_no_ack).state.status == :stalled
      assert [alarm] = alarms(context.task)
      assert alarm =~ "never acked"
      assert turn!(context.pid, :check_no_ack).timers == []
      assert length(alarms(context.task)) == 1

      # It went off, so another outage doesn't begin it again.
      # Mutant: every alarm is renewed -> red.
      outage!(context.pid, [:reassess_dependency_waits, :check_no_ack])
      assert LeaseManager.get(context.task.id).no_ack_fired?
      assert length(alarms(context.task)) == 1
    end

    # Mutant: the time runs from the first sending -> red.
    test "and that isn't acknowledged goes out again after a restart, with a new time", context do
      sent_earlier!(context)
      GenServer.stop(context.pid)
      assert LeaseManager.get(context.task.id) == nil
      new_time!(context)
    end

    # It never got to clear its lease.
    # Mutants: only a missing lease gets a new time, an alarm that went off doesn't -> red.
    for fired <- [false, true] do
      test "and that isn't acknowledged gets a new time after its router was killed (alarm: #{fired})",
           context do
        sent_earlier!(context)
        kill!(context, %{no_ack_fired?: unquote(fired)})
        new_time!(context)
      end
    end

    test "and that was acknowledged isn't sent again after its router was killed", context do
      sent_earlier!(context)
      acked!(context)
      acked = %{ack_at: DateTime.utc_now(), ack_runtime_id: context.assignee.id, no_ack_at: nil}
      lease = kill!(context, acked)
      router!(context)
      assert dispatches() == 0

      kept = [:ack_at, :ack_runtime_id, :no_ack_at, :dispatched_at, :no_ack_fired?]
      assert Map.take(LeaseManager.get(context.task.id), kept) == Map.take(lease, kept)
    end

    # Mutant: every sending begins the time again -> red.
    test "and that the same router sends again keeps its time", context do
      sent_earlier!(context)
      lease!(context, 240)
      lease = LeaseManager.get(context.task.id)
      send(context.pid, :dispatch)
      settle!(context.pid)
      assert dispatches() == 1
      assert LeaseManager.get(context.task.id).no_ack_at == lease.no_ack_at
    end

    defp acked!(context) do
      {:ok, _} =
        Platform.Orchestration.record_runtime_event(%{
          "task_id" => context.task.id,
          "phase" => "execution",
          "runtime_id" => context.assignee.id,
          "event_type" => "execution.acked",
          "payload" => %{"stage_id" => context.stage.id}
        })
    end

    # As measured: seven minutes after the first sending.
    defp sent_earlier!(context) do
      ago = DateTime.add(DateTime.utc_now(), -419)
      update!(context.stage, started_at: DateTime.add(ago, -1))

      sent =
        from(e in Platform.Orchestration.RuntimeEvent,
          where: e.task_id == ^context.task.id and e.event_type == "execution.dispatch_attempt"
        )

      assert {1, _} = Repo.update_all(sent, set: [occurred_at: ago])
    end

    defp kill!(context, changes) do
      # A minute before the alarm.
      lease!(context, 240)
      lease = Map.merge(LeaseManager.get(context.task.id), changes)
      :ets.insert(:orchestration_lease_manager, {context.task.id, lease})
      ref = Process.monitor(context.pid)
      Process.exit(context.pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
      lease
    end

    defp new_time!(context) do
      pid = router!(context)

      assert dispatches() == 1
      lease = LeaseManager.get(context.task.id)
      assert lease.ack_at == nil
      refute lease.no_ack_fired?
      assert DateTime.diff(lease.no_ack_at, DateTime.utc_now()) in 290..300
      assert :sys.get_state(pid).status == :running
      assert alarms(context.task) == []
    end

    test "and that was acknowledged isn't sent again after a restart", context do
      acked!(context)
      GenServer.stop(context.pid)
      router!(context)
      assert dispatches() == 0
      assert alarms(context.task) == []
    end

    test "and whose alarm is silenced stays silent through it", context do
      lease!(context, 600)
      until = DateTime.add(DateTime.utc_now(), 3_600)
      :ok = LeaseManager.silence(context.task.id, until, "a test of the outage")
      state = outage!(context.pid, [:reassess_dependency_waits, :check_no_ack])

      assert state.status == :running
      assert dispatches() == 0
      assert alarms(context.task) == []
      assert LeaseManager.get(context.task.id).silenced_until == until
    end
  end

  # A router that replaces one that ended doesn't send a stage again that went out a
  # moment ago: 30 s, and twice as long with each sending nobody answered. As measured:
  # then nothing had an alarm for it any more, for good.
  describe "a stage that went out a moment ago" do
    setup context do
      update!(context.plan, inserted_at: DateTime.add(DateTime.utc_now(), -3_600))
      stage = update!(running!(context.stage), started_at: DateTime.add(DateTime.utc_now(), -900))
      task = update!(context.task, status: "in_progress")
      Phoenix.PubSub.subscribe(Platform.PubSub, "runtime:#{context.assignee.id}")
      window!(30_000)
      context = %{context | stage: stage, task: task}
      pid = router!(context)
      assert dispatches() == 1
      Map.put(context, :pid, pid)
    end

    defp window!(ms) do
      previous = Application.get_env(:platform, :redispatch_backoff_base_ms)
      Application.put_env(:platform, :redispatch_backoff_base_ms, ms)
      on_exit(fn -> Application.put_env(:platform, :redispatch_backoff_base_ms, previous) end)
    end

    # `count` sendings, the last of them `ago_s` ago. What the stored attempt says
    # is another time.
    defp sent!(context, count, ago_s) do
      sent_earlier!(context)

      sent =
        from(m in Platform.Chat.Message,
          where: fragment("?->>'reason' = 'task_assigned'", m.metadata),
          where: fragment("?->>'stage_id' = ?", m.metadata, ^context.stage.id)
        )

      Repo.update_all(sent, set: [inserted_at: DateTime.add(DateTime.utc_now(), -ago_s)])
      [first | _] = rows = Repo.all(sent)

      for n <- (length(rows) + 1)..count//1 do
        first
        |> Map.from_struct()
        |> Map.take(Platform.Chat.Message.__schema__(:fields))
        |> Map.merge(%{
          id: Ecto.UUID.generate(),
          inserted_at: DateTime.add(first.inserted_at, -n)
        })
        |> then(
          &Repo.insert_all(Platform.Chat.Message, [Map.reject(&1, fn {_, v} -> is_nil(v) end)])
        )
      end
    end

    defp safety_net_s,
      do: div(LeaseManager.stage_kind_timeouts()["coding"].safety_net_ms, 1_000)

    defp left(context, field),
      do: DateTime.diff(LeaseManager.get(context.task.id)[field], DateTime.utc_now())

    # Mutants: nothing is armed, the time is now, the time is the stored attempt's,
    # the old lease is written anew -> red.
    for {count, ago, lease_left} <- [{1, 10, 250}, {4, 200, 60}], lease <- [:there, :gone] do
      test "#{count} times has its alarm after a restart, from that sending (lease: #{lease})",
           context do
        sent!(context, unquote(count), unquote(ago))

        if unquote(lease) == :there,
          do: end_router!(context, :kill, 300 - unquote(lease_left)),
          else: end_router!(context, :stop, 0)

        old = LeaseManager.get(context.task.id)
        pid = router!(context)
        assert dispatches() == 0

        assert_in_delta left(context, :no_ack_at),
                        if(unquote(lease) == :there,
                          do: unquote(lease_left),
                          else: 300 - unquote(ago)
                        ),
                        3

        if old,
          do: assert(LeaseManager.get(context.task.id) == old),
          else: assert_in_delta(left(context, :safety_net_at), safety_net_s() - unquote(ago), 3)

        state = :sys.get_state(pid)
        assert {state.status, state.current_stage_id} == {:running, context.stage.id}

        # Once: not by each `:dispatch` that is throttled.
        safety_net = LeaseManager.get(context.task.id).safety_net_at
        turn = turn!(pid, :dispatch_now)
        assert turn.timers == []
        assert LeaseManager.get(context.task.id).safety_net_at == safety_net
        assert dispatches() == 0
      end
    end

    # The windows are longer here, so that its own timer comes due in the test.
    for {count, window} <- [{1, 310_000}, {4, 40_000}], lease <- [:there, :gone] do
      test "#{count} times raises one alarm at the first deadline (lease: #{lease}, killed twice)",
           context do
        window!(unquote(window))
        sent!(context, unquote(count), 297)

        context =
          for _ <- 1..2, reduce: context do
            context ->
              if unquote(lease) == :there,
                do: end_router!(context, :kill, 297),
                else: end_router!(context, :stop, 0)

              %{context | pid: router!(context)}
          end

        assert alarms(context.task) == []
        assert_eventually(fn -> length(alarms(context.task)) == 1 end, 8_000)
        assert :sys.get_state(context.pid).status == :stalled
        Process.sleep(500)
        assert length(alarms(context.task)) == 1
        assert dispatches() == 0
      end
    end

    test "and that somebody acknowledged has no alarm after a restart, as before", context do
      acked!(context)
      sent!(context, 1, 10)
      end_router!(context, :stop, 0)
      router!(context)
      assert dispatches() == 0
      assert LeaseManager.get(context.task.id).no_ack_at == nil
      assert alarms(context.task) == []
    end

    # Mutant: the new router's first real sending begins the time again -> red.
    test "and goes out later all the same keeps its first deadline", context do
      sent!(context, 1, 10)
      end_router!(context, :stop, 0)
      pid = router!(context)
      deadline = LeaseManager.get(context.task.id).no_ack_at
      window!(0)
      turn!(pid, :dispatch_now)
      assert dispatches() == 1
      assert LeaseManager.get(context.task.id).no_ack_at == deadline
    end

    # Mutant: the router still believes in an alarm it took back itself -> red.
    test "has its alarm again when a person's review took it away", context do
      sent!(context, 1, 10)

      {:ok, validation} =
        Tasks.create_validation(%{stage_id: context.stage.id, kind: "manual_approval"})

      {:ok, review} =
        Platform.Tasks.ReviewRequests.create_review_request(%{
          "validation_id" => validation.id,
          "task_id" => context.task.id,
          "submitted_by" => "a test",
          "items" => [%{"label" => "a page", "content" => "text"}]
        })

      turn!(context.pid, :dispatch_now)
      assert LeaseManager.get(context.task.id) == nil
      Repo.delete!(review)
      turn!(context.pid, :dispatch_now)
      assert dispatches() == 0
      assert_in_delta left(context, :no_ack_at), 290, 3
    end

    # Killed, it never got to clear its lease, whose sending was `ago_s` ago.
    defp end_router!(context, :kill, ago_s) do
      lease!(context, ago_s)
      ref = Process.monitor(context.pid)
      Process.exit(context.pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}
    end

    defp end_router!(context, :stop, _ago_s) do
      GenServer.stop(context.pid)
      assert LeaseManager.get(context.task.id) == nil
    end
  end

  # Task 01a2abf5.
  describe "when it ends" do
    setup context do
      update!(context.task, status: "in_progress")
      on_exit(&Platform.AppStop.reset/0)
      Map.put(context, :pid, router!(context))
    end

    defp said(task) do
      said = "Task router stopped for task #{task.id}"
      Repo.aggregate(from(m in Platform.Chat.Message, where: m.content == ^said), :count)
    end

    # Mutant: silent whatever stops -> red. Waiting for running requests is no stop yet.
    test "alone, it says so in its task's space", context do
      Platform.AppStop.drain(0)
      GenServer.stop(context.pid, :shutdown)
      assert said(context.task) == 1
    end

    # Mutant: a line for each running task at every release -> red.
    test "with the whole app, it doesn't, and doesn't ask the database", context do
      ExUnit.CaptureLog.capture_log(fn ->
        Platform.AppStop.stopping(database?: fn -> true end)
      end)

      test = self()
      pid = context.pid
      handler = "queries-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:platform, :repo, :query],
        fn _, _, _, _ -> if self() == pid, do: send(test, :asked) end,
        nil
      )

      GenServer.stop(pid, :shutdown)
      :telemetry.detach(handler)
      assert said(context.task) == 0
      refute_received :asked
      assert LeaseManager.get(context.task.id) == nil
    end
  end

  describe "a stage somebody works on" do
    setup context do
      stage = running!(context.stage)
      task = update!(context.task, status: "in_progress")
      Phoenix.PubSub.subscribe(Platform.PubSub, "runtime:#{context.assignee.id}")
      context = %{context | stage: stage, task: task}
      Map.put(context, :pid, router!(context))
    end

    defp event!(context, type, payload) do
      {:ok, _} =
        Platform.Orchestration.record_runtime_event(%{
          "task_id" => context.task.id,
          "phase" => "execution",
          "runtime_id" => context.assignee.id,
          "event_type" => type,
          "payload" => Map.put_new(payload, "stage_id", context.stage.id)
        })
    end

    # Every other query works, so sending goes on after this one. The reads of the
    # stored acknowledgement in a dispatch: how often nobody answered, and whether
    # somebody works on it.
    # Mutant: a lost read of the acknowledgement is none -> red.
    for {query, n} <- [{"count of unanswered sendings", 1}, {"acknowledgement", 2}] do
      test "isn't sent again when only its #{query} couldn't be read", context do
        event!(context, "execution.acked", %{})
        assert dispatches() == 1
        lose_read!(unquote(n))
        turn = turn!(context.pid, :dispatch_now)
        assert reads!() == unquote(n)

        assert turn.down == nil
        assert turn.state.held == [:dispatch_now]
        assert dispatches() == 0
        turn!(context.pid, :handle_held)
        assert dispatches() == 0
      end
    end

    # The `n`th query that comes across the acknowledgement fails.
    defp lose_read!(n) do
      Repo.query!("CREATE SEQUENCE ack_reads")

      Repo.query!("""
      CREATE FUNCTION ack_read(type text) RETURNS boolean LANGUAGE plpgsql AS $$ BEGIN
        IF type = 'execution.acked' AND nextval('ack_reads') = #{n} THEN
          RAISE EXCEPTION 'away' USING ERRCODE = '57P01';
        END IF;
        RETURN true;
      END $$
      """)

      Repo.query!("ALTER TABLE runtime_events RENAME TO runtime_events_real")

      Repo.query!(
        "CREATE VIEW runtime_events AS SELECT * FROM runtime_events_real WHERE ack_read(event_type)"
      )
    end

    defp reads! do
      %{rows: [[reads]]} = Repo.query!("SELECT last_value FROM ack_reads")
      Repo.query!("DROP VIEW runtime_events")
      Repo.query!("ALTER TABLE runtime_events_real RENAME TO runtime_events")
      reads
    end

    # Mutant: the silence isn't read back -> red.
    test "keeps its alarm silenced over a restart, that stage's and no longer", context do
      now = DateTime.utc_now()
      silence = &event!(context, "execution.alarm_silenced", &1)
      in_an_hour = DateTime.add(now, 3_600)

      silence.(%{"silenced_until" => DateTime.to_iso8601(in_an_hour)})

      silence.(%{
        "silenced_until" => DateTime.to_iso8601(DateTime.add(now, 7_200)),
        "stage_id" => Ecto.UUID.generate()
      })

      GenServer.stop(context.pid)
      pid = router!(context)
      assert LeaseManager.get(context.task.id).silenced_until == in_an_hour

      # The newest one counts, and it is over.
      silence.(%{"silenced_until" => DateTime.to_iso8601(DateTime.add(now, -60))})
      GenServer.stop(pid)
      router!(context)
      assert LeaseManager.get(context.task.id).silenced_until == nil
    end

    # Mutant: only a router that lost a turn renews its alarms -> red.
    test "has a new time for its alarm after an outage its router didn't notice", context do
      Application.put_env(:platform, :note_database_away, true)

      on_exit(fn ->
        Application.put_env(:platform, :note_database_away, false)
        Application.delete_env(:platform, :database_away_at)
      end)

      away = fn -> raise DBConnection.ConnectionError, "away" end

      for {check, at, window_s} <- [
            {:check_no_ack, :no_ack_at, 300},
            {:check_safety_net, :safety_net_at, 90 * 60}
          ] do
        Application.delete_env(:platform, :database_away_at)
        lease!(context, window_s + 1)
        assert Platform.BackgroundSweep.turn(:another_worker, away) == :database_away

        turn = turn!(context.pid, check)
        assert [{^check, ms}] = turn.timers
        assert ms in ((window_s - 10) * 1_000)..(window_s * 1_000)

        # Once: a database that stumbles again doesn't hold it back.
        lease = LeaseManager.get(context.task.id)
        overdue = Map.put(lease, at, DateTime.add(DateTime.utc_now(), -1))
        :ets.insert(:orchestration_lease_manager, {context.task.id, overdue})
        assert Platform.BackgroundSweep.turn(:another_worker, away) == :database_away
        assert turn!(context.pid, check).timers == []

        # An outage before the stage was sent is none of its business.
        earlier = DateTime.add(DateTime.utc_now(), -window_s - 60)
        Application.put_env(:platform, :database_away_at, earlier)
        lease!(context, window_s + 1)
        assert turn!(context.pid, check).timers == []
      end
    end
  end

  # It is marked first and goes off once, so nobody would ever be told.
  # Mutant: it stays marked -> red.
  test "an alarm that lost the database before it was written down goes off later", context do
    pid = router!(context)

    for {check, fired} <- [check_no_ack: :no_ack_fired?, check_safety_net: :safety_net_fired?] do
      lease!(context, 24 * 3_600)

      Repo.query!("""
      CREATE FUNCTION away_message() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN RAISE EXCEPTION 'away' USING ERRCODE = '57P03'; END $$
      """)

      Repo.query!("""
      CREATE TRIGGER away_message BEFORE INSERT ON chat_messages
      FOR EACH ROW EXECUTE FUNCTION away_message()
      """)

      turn = turn!(pid, check)
      Repo.query!("DROP FUNCTION away_message() CASCADE")
      assert turn.down == nil
      assert turn.state.held == [check]
      refute LeaseManager.get(context.task.id)[fired]

      back = turn!(pid, :handle_held)
      assert back.state.held == []
      assert [{^check, ms}] = back.timers
      assert ms > 60_000
    end
  end

  describe "the watcher" do
    defp watcher! do
      {:ok, pid} = GenServer.start(TaskRouterWatcher, [])
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
      _ = :sys.get_state(pid)
      pid
    end

    for name <- [:task_created, :task_updated], fault <- faults() do
      test "outlives #{fault} at #{name}", %{task: task} do
        pid = watcher!()
        turn = turn!(pid, {unquote(name), task}, unquote(fault))
        assert turn.down == nil
        assert turn.state == turn.before
        assert turn.timers == []

        # The guard for the test database takes an exit for its own case.
        if unquote(fault) != :pool_gone,
          do: assert(one_line!(turn, TaskRouterWatcher) =~ task.id)

        assert turn!(pid, {unquote(name), task}).queries > 0
      end
    end

    # Mutants: it isn't sent again, it begins a second row of ticks -> red.
    test "reconciles after the outage when the routers' supervisor started again in it" do
      pid = watcher!()
      # Off in the test config, and then a second row couldn't be seen here.
      Application.put_env(:platform, :task_router_watcher_reconcile, true)
      on_exit(fn -> Application.put_env(:platform, :task_router_watcher_reconcile, false) end)

      for fault <- faults() do
        turn = turn!(pid, :routers_gone, fault)
        assert turn.down == nil
        assert turn.timers == [{:routers_gone, @again}]
        assert one_line!(turn, TaskRouterWatcher)
      end

      turn = turn!(pid, :routers_gone)
      assert turn.timers == []
      assert turn.queries > 0
    end

    # Mutant: it isn't sent again -> red.
    test "dispatches to a runtime that reconnected after the outage" do
      pid = watcher!()
      message = {:runtime_reconnected, "away-runtime"}

      for fault <- [:refused, :shut_down] do
        turn = turn!(pid, message, fault)
        assert turn.down == nil
        assert turn.timers == [{message, @again}]
        assert one_line!(turn, TaskRouterWatcher) =~ "away-runtime"
      end

      turn = turn!(pid, message)
      assert turn.timers == []
      assert turn.queries > 0
    end
  end
end
