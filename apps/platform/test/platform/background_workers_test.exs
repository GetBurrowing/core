defmodule Platform.BackgroundWorkersTest do
  @moduledoc """
  Each background worker under a keeper of its own (task 01a2aa81 stage 3): one that
  ends again and again leaves the pages and all other workers alone.

  The parents here are supervisors with the default limits, as `Platform.Supervisor`
  has them.

  NOT async: it reads the application's own tree and takes a table away.
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
  import Platform.DatabaseFaults

  alias Platform.BackgroundWorkers
  alias Platform.BackgroundWorkers.Keeper
  alias Platform.Meetings.{CohostProfiles, SenderSeed}
  alias Platform.Orchestration.TaskRouterWatcher
  alias Platform.Role
  alias Platform.Rollup.{Curation, Link, Pusher, Supervision, Sweeper}

  @pause 300

  # Says when it starts and stops, and does what `:mode` in the table says.
  defmodule Worker do
    use GenServer

    def child_spec(%{id: id} = arg),
      do: %{id: id, start: {__MODULE__, :start_link, [arg]}, restart: arg[:restart] || :permanent}

    def start_link(%{id: id, table: table} = arg) do
      case :ets.lookup(table, id) do
        [{_, :ignore}] -> :ignore
        [{_, :fails}] -> {:error, :cannot_start}
        _ -> GenServer.start_link(__MODULE__, arg)
      end
    end

    @impl true
    def init(arg) do
      Process.flag(:trap_exit, true)
      send(arg.test, {:started, arg.id})
      {:ok, arg, {:continue, :work}}
    end

    @impl true
    def handle_continue(:work, arg) do
      if :ets.lookup(arg.table, arg.id) == [{arg.id, :crashes}], do: raise("a real fault")
      {:noreply, arg}
    end

    @impl true
    def handle_info(:finish, arg), do: {:stop, :normal, arg}

    @impl true
    def terminate(:shutdown, arg) do
      Process.sleep(arg[:stops_in] || 0)
      send(arg.test, {:stopped, arg.id})
    end

    def terminate(_reason, _arg), do: :ok
  end

  setup do
    %{table: :ets.new(:modes, [:public])}
  end

  defp worker(id, table, more \\ %{}),
    do: {Worker, Map.merge(%{id: id, table: table, test: self()}, more)}

  defp parent!(children, ids, pause \\ @pause) do
    children = BackgroundWorkers.keep(children, ids: ids, pause_ms: pause)

    start_supervised!(%{
      id: :parent,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    })
  end

  defp pids(parent, ids), do: Map.new(ids, &{&1, BackgroundWorkers.whereis(&1, parent)})

  defp comes_back!(parent, id, gone \\ nil) do
    assert_eventually(fn ->
      pid = BackgroundWorkers.whereis(id, parent)
      is_pid(pid) and pid != gone
    end)
  end

  defp gives_up!(parent, id, table) do
    :ets.insert(table, {id, :crashes})
    Process.exit(BackgroundWorkers.whereis(id, parent), :kill)

    rests!(parent, id)
  end

  defp rests!(parent, id) do
    {_, keeper, _, _} = List.keyfind(Supervisor.which_children(parent), id, 0)
    assert_eventually(fn -> :sys.get_state(keeper).supervisor == nil end)
    assert BackgroundWorkers.restart_child(id, parent) == {:error, :restarting}
    assert BackgroundWorkers.whereis(id, parent) == nil
  end

  defp all_on, do: fn _app, _key, _default -> true end

  describe "the lists" do
    test "every child of either role has a keeper, or a reason why not" do
      jobs = Platform.Plugins.Jobs.Supervisor
      stays = Map.keys(BackgroundWorkers.stays())
      listed = BackgroundWorkers.ids() ++ stays
      roles = Role.background_ids() ++ Role.web_ids()

      assert roles -- listed == []
      assert listed -- roles == [jobs]
      assert listed == Enum.uniq(listed)

      for role <- [:full, :web], child <- Platform.Application.children(role, all_on()) do
        assert Role.child_id(child) in listed
      end

      refute jobs in Role.web_ids()
      for {id, reason} <- BackgroundWorkers.stays(), do: assert(reason =~ " ", inspect(id))
    end

    test "a keeper takes its worker's place, and nothing else changes" do
      children = Platform.Application.children(:full, all_on())
      kept = BackgroundWorkers.keep(children)
      assert Enum.map(kept, &Role.child_id/1) == Enum.map(children, &Role.child_id/1)

      for {child, now} <- Enum.zip(children, kept) do
        if Role.child_id(child) in BackgroundWorkers.ids() do
          worker = Supervisor.child_spec(child, [])
          assert %{start: {Keeper, :start_link, [^worker, []]}, shutdown: :infinity} = now
          refute Map.has_key?(now, :restart)
        else
          assert now == child
        end
      end
    end

    # As found: two workers that do work of their own are on the role's WEB list, had no
    # keeper, and killed often enough they ended the application.
    test "what runs directly under the main supervisor is kept, or has its reason" do
      running =
        for {id, _, _, mods} <- Supervisor.which_children(Platform.Supervisor),
            do: {id, mods == [Keeper]}

      assert length(running) > 60

      for {id, kept?} <- running do
        assert kept? == id in BackgroundWorkers.ids(), inspect(id)
        assert kept? or is_binary(BackgroundWorkers.stays()[id]), inspect(id)
      end
    end

    test "a web node keeps the workers of its own list, and no other" do
      web = Platform.Application.children(:web, all_on())

      kept =
        for {child, now} <- Enum.zip(web, BackgroundWorkers.keep(web)),
            child != now,
            do: Role.child_id(child)

      assert kept == Enum.filter(Role.web_ids(), &(&1 in BackgroundWorkers.ids()))
      assert Platform.Meetings.TranscriberRedispatcher in kept
      assert Platform.Hosting.AgentGuard in kept
    end

    test "the application runs its workers under keepers, and says where each process hangs" do
      places = BackgroundWorkers.places([:telemetry])
      core = for {:platform, id, place} <- places, into: %{}, do: {id, place}
      assert core[Platform.Orchestration.TaskRouterSupervisor] == :keeper
      assert core[Platform.Orchestration.LeaseManager] =~ "memory"

      assert Process.whereis(Platform.Orchestration.TaskRouterSupervisor) ==
               BackgroundWorkers.whereis(Platform.Orchestration.TaskRouterSupervisor)

      for {id, _, _, _} <- Supervisor.which_children(Platform.Supervisor),
          id in Role.background_ids() do
        assert core[id] ==
                 if(id in BackgroundWorkers.ids(),
                   do: :keeper,
                   else: BackgroundWorkers.stays()[id]
                 )
      end

      # Any application's top supervisor, without its name in core.
      assert Enum.any?(places, &match?({:telemetry, _, "its module's own" <> _}, &1))
    end

    defmodule Plugin do
      def children, do: [%{id: :counts, start: {Agent, :start_link, [fn -> 0 end]}}]
    end

    test "a plugin's processes are named by what runs" do
      {:ok, pid} = Platform.Plugins.Supervisor.start_plugin("places", Plugin)
      on_exit(fn -> Platform.Plugins.Supervisor.stop_plugin(pid) end)

      assert {:plugin, :counts, "its plugin's own" <> _} =
               List.keyfind(BackgroundWorkers.places([]), :counts, 1)
    end
  end

  describe "a worker that ends again and again" do
    # Mutants: no keeper, two workers share a keeper, the keeper ends with its
    # supervisor -> red.
    test "rests alone, with one line that names it, and is started again", %{table: table} do
      ids = [:first, :crashing, :last]
      page = %{id: :page, start: {Agent, :start_link, [fn -> :ok end]}}
      [first, crashing, last] = Enum.map(ids, &worker(&1, table))
      parent = parent!([first, crashing, page, last], ids)
      others = [:first, :page, :last]
      before = pids(parent, others)
      keepers = Supervisor.which_children(parent)

      log =
        capture_log(fn ->
          gives_up!(parent, :crashing, table)
          assert BackgroundWorkers.whereis(:crashing, parent) == nil
          :ets.delete(table, :crashing)
          comes_back!(parent, :crashing)
        end)

      assert [_, line] = String.split(log, "[Platform.BackgroundWorkers] ")
      assert line =~ ":crashing ended more than 10 times within 60 s"
      # The fault itself shows each time.
      assert length(String.split(log, "a real fault")) > 10
      assert pids(parent, others) == before
      assert Supervisor.which_children(parent) == keepers
    end

    test "rests again while it still can't start, and the parent counts none of it",
         %{table: table} do
      parent = parent!([worker(:crashing, table)], [:crashing], 20)
      keepers = Supervisor.which_children(parent)
      :ets.insert(table, {:crashing, :fails})

      log =
        capture_log(fn ->
          Process.exit(BackgroundWorkers.whereis(:crashing, parent), :kill)
          Process.sleep(300)
        end)

      assert length(String.split(log, "could not start")) > 5
      assert Supervisor.which_children(parent) == keepers
      :ets.delete(table, :crashing)
      comes_back!(parent, :crashing)
    end

    test "is no matter for the others when many end at the same moment", %{table: table} do
      ids = Enum.to_list(1..8)
      parent = parent!(Enum.map(ids, &worker(&1, table)), ids)
      before = pids(parent, ids)
      Enum.each(before, fn {_, pid} -> Process.exit(pid, :kill) end)
      for {id, pid} <- before, do: comes_back!(parent, id, pid)
      assert Process.alive?(parent)
    end

    # Mutant: a start that fails fails the parent's start -> red.
    test "or can't start at boot doesn't keep the parent from starting", %{table: table} do
      :ets.insert(table, {:late, :fails})

      log =
        capture_log(fn ->
          parent = parent!([worker(:late, table), worker(:page, table)], [:late])
          assert BackgroundWorkers.whereis(:late, parent) == nil
          assert is_pid(BackgroundWorkers.whereis(:page, parent))
          :ets.delete(table, :late)
          comes_back!(parent, :late)
        end)

      assert log =~ ":late could not start"
      assert log =~ ":cannot_start"
    end

    # As measured: killed, it left its telemetry handler behind, and no later start of
    # it succeeded. Mutant: it doesn't clear that -> red.
    test "comes back after it was killed, also with a telemetry handler of its own" do
      emitter = Platform.Files.CatalogEmitter
      parent = parent!([emitter], [emitter])
      pid = BackgroundWorkers.whereis(emitter, parent)
      Process.exit(pid, :kill)
      comes_back!(parent, emitter, pid)
      assert emitter.await_idle() == :ok
    end

    # As measured: the watcher's start reads the table too, so starting it again
    # failed again at once, and the whole application ended.
    # As measured: 10 starts failed in 0.13 s on the names of its old children.
    test "and has children of its own is back at once when it was killed" do
      jobs = Platform.Plugins.Jobs.Supervisor
      parent = parent!([jobs], [jobs])
      pid = BackgroundWorkers.whereis(jobs, parent)
      old = Process.whereis(Platform.Plugins.Jobs.TaskSupervisor)
      test = self()

      # A job that takes a moment to stop, and with it the old children.
      {:ok, _} =
        Task.Supervisor.start_child(old, fn ->
          Process.flag(:trap_exit, true)
          send(test, :job_runs)

          receive do
            {:EXIT, _, _} -> Process.sleep(500)
          end
        end)

      assert_receive :job_runs

      log =
        capture_log(fn ->
          Process.exit(pid, :kill)
          comes_back!(parent, jobs, pid)
        end)

      refute Process.whereis(Platform.Plugins.Jobs.TaskSupervisor) in [nil, old]
      refute log =~ "BackgroundWorkers]"
    end

    test "because a table is missing doesn't end the application", %{table: table} do
      page = worker(:page, table)
      parent = parent!([page, TaskRouterWatcher], [TaskRouterWatcher])
      before = pids(parent, [:page])
      watcher = BackgroundWorkers.whereis(TaskRouterWatcher, parent)
      unreadable!("tasks", "42P01")

      log =
        capture_log(fn ->
          send(watcher, :reconcile)
          rests!(parent, TaskRouterWatcher)
        end)

      # A real fault, and it reads as one.
      assert log =~ "42P01"
      refute log =~ "database away"
      assert log =~ "[Platform.BackgroundWorkers] Platform.Orchestration.TaskRouterWatcher"
      assert pids(parent, [:page]) == before

      readable!("tasks")
      comes_back!(parent, TaskRouterWatcher, watcher)
      assert TaskRouterWatcher.sync() == :ok
      assert Process.alive?(parent)
    end
  end

  describe "resting/1" do
    setup do
      BackgroundWorkers.forget_rests()
      on_exit(&BackgroundWorkers.forget_rests/0)
    end

    defp in_s(seconds), do: DateTime.add(DateTime.utc_now(), seconds)

    test "is empty while every worker runs", %{table: table} do
      parent!([worker(:fine, table)], [:fine])
      assert BackgroundWorkers.resting() == []
    end

    @tag :capture_log
    test "names a worker that can't start, since its first rest", %{table: table} do
      :ets.insert(table, {:late, :fails})
      before = DateTime.utc_now()
      parent!([worker(:late, table), worker(:fine, table)], [:late, :fine], 20)
      assert [%{id: :late, since: since, last: first}] = BackgroundWorkers.resting()
      assert DateTime.compare(since, before) != :lt

      # It goes on failing: still since the first time.
      assert_eventually(fn ->
        [%{id: :late, since: ^since, last: last}] = BackgroundWorkers.resting()
        DateTime.after?(last, first)
      end)
    end

    # Mutants: only the ones that rest right now, the keeper keeps it to itself, each
    # rest begins anew -> red.
    @tag :capture_log
    test "keeps one that runs again between two rests, for 5 minutes", %{table: table} do
      parent = parent!([worker(:crashing, table)], [:crashing])
      gives_up!(parent, :crashing, table)
      :ets.delete(table, :crashing)
      comes_back!(parent, :crashing)
      assert [%{id: :crashing, since: since}] = BackgroundWorkers.resting()

      gives_up!(parent, :crashing, table)
      assert [%{since: ^since}] = BackgroundWorkers.resting()

      # The keeper's own end forgets nothing.
      :ets.delete(table, :crashing)
      [{_, keeper, _, _}] = Supervisor.which_children(parent)
      Process.exit(keeper, :kill)

      assert_eventually(fn ->
        [{_, pid, _, _}] = Supervisor.which_children(parent)
        is_pid(pid) and pid != keeper
      end)

      comes_back!(parent, :crashing)
      assert [%{since: ^since}] = BackgroundWorkers.resting()

      # Recovered.
      assert [%{id: :crashing}] = BackgroundWorkers.resting(in_s(290))
      assert BackgroundWorkers.resting(in_s(301)) == []
      BackgroundWorkers.note_rest(:crashing, in_s(400))
      assert [%{since: again}] = BackgroundWorkers.resting(in_s(400))
      assert DateTime.after?(again, since)
    end
  end

  describe "the tasks that run once at the start" do
    @seeds [:meetings_sender_seed, :default_space_seed, :cohost_profile_import]

    setup do
      Repo.delete_all(from(s in Platform.Chat.Space, where: s.kind == "channel"))
      Repo.delete_all(CohostProfiles.Profile)
      Repo.delete_all(from(a in Platform.Agents.Agent, where: a.slug == ^SenderSeed.slug()))

      key = "COHOST_PROFILE_IMPORT_PATH"
      previous = System.get_env(key)
      path = Path.join(System.tmp_dir!(), "cohost-#{System.unique_integer([:positive])}.json")
      File.write!(path, Jason.encode!(%{name: "Studio", persona: "P.", episode_brief: "B."}))
      System.put_env(key, path)

      on_exit(fn ->
        if previous, do: System.put_env(key, previous), else: System.delete_env(key)
        File.rm!(path)
      end)
    end

    # As the application lists them.
    defp seeds do
      Enum.filter(Platform.Application.children(:full, all_on()), &(Role.child_id(&1) in @seeds))
    end

    defp done do
      spaces = from(s in Platform.Chat.Space, where: s.kind == "channel", select: s.slug)
      sender = from(a in Platform.Agents.Agent, where: a.slug == ^SenderSeed.slug())

      {Enum.sort(Repo.all(spaces)), Repo.aggregate(sender, :count),
       Repo.aggregate(CohostProfiles.Profile, :count)}
    end

    # As measured: without a database at the start the sender's seed crashed every 4 s,
    # up to three times within the main supervisor's 5 s.
    # Mutants: one of them doesn't wait, each try writes a line, it gives up -> red.
    test "wait for the database without one crash, and then do their work once", %{table: table} do
      tables = ["chat_spaces", "agents", "meeting_cohost_profiles"]
      Enum.each(tables, &unreadable!(&1, "57P03"))

      log =
        capture_log(fn ->
          parent = parent!([worker(:page, table) | seeds()], @seeds)
          before = pids(parent, @seeds)
          assert Enum.all?(before, fn {_, pid} -> is_pid(pid) end)
          refs = for {id, pid} <- before, do: {id, pid, Process.monitor(pid)}

          # Two minutes, a try every 30 s.
          for _ <- 1..4, {_, pid} <- before do
            assert_eventually(fn -> waits?(pid) end)
            send(pid, :again)
          end

          for {_, pid} <- before, do: assert_eventually(fn -> waits?(pid) end)
          assert pids(parent, @seeds) == before
          Enum.each(tables, &readable!/1)
          assert done() == {[], 0, 0}

          for {_, pid, ref} <- refs do
            send(pid, :again)
            assert_receive {:DOWN, ^ref, _, _, :normal}, 5_000
          end

          assert pids(parent, @seeds) == Map.new(@seeds, &{&1, nil})
          assert Process.alive?(parent)
        end)

      assert done() == {["general", "help-and-feedback"], 1, 1}
      lines = for [_, name] <- Regex.scan(~r/\[([\w.]+)\] database away/, log), do: name

      assert Enum.sort(lines) ==
               Enum.map([Platform.Chat.DefaultSpace, CohostProfiles, SenderSeed], &inspect/1)

      refute log =~ "terminating"
      refute log =~ "BackgroundWorkers]"
      refute log =~ "secret row value"
    end

    defp waits?(pid) do
      match?(
        {:current_function, {Platform.BackgroundSweep, _, _}},
        Process.info(pid, :current_function)
      ) and
        Process.info(pid, :message_queue_len) == {:message_queue_len, 0}
    end

    test "leave the application up when one meets a real fault", %{table: table} do
      unreadable!("agents", "42P01")

      log =
        capture_log(fn ->
          parent = parent!([worker(:page, table) | seeds()], @seeds)
          before = pids(parent, [:page])
          rests!(parent, :meetings_sender_seed)
          assert pids(parent, [:page]) == before
          readable!("agents")
          assert_eventually(fn -> done() == {["general", "help-and-feedback"], 1, 1} end)
        end)

      assert log =~ "42P01"
      assert log =~ "[Platform.BackgroundWorkers] :meetings_sender_seed ended more than 10 times"
    end
  end

  describe "start and stop" do
    # Mutants: the keeper doesn't wait for its worker's end, it leaves the worker to
    # the link -> red.
    test "keep the order of the list, one after the other", %{table: table} do
      ids = [1, 2, 3, 4]
      children = Enum.map(ids, &worker(&1, table, %{stops_in: 60}))
      parent!(children, [1, 3, 4])
      assert received() == Enum.map(ids, &{:started, &1})
      stop_supervised!(:parent)
      assert received() == Enum.map([4, 3, 2, 1], &{:stopped, &1})
    end

    test "end a worker that is resting, and start nothing after it", %{table: table} do
      :ets.insert(table, {:late, :fails})
      capture_log(fn -> parent!([worker(:late, table)], [:late], 20) end)
      :ets.delete(table, :late)
      stop_supervised!(:parent)
      Process.sleep(60)
      # At most the start before the stop, and then its end.
      assert received() in [[], [{:started, :late}, {:stopped, :late}]]
    end

    defp received do
      receive do
        {what, id} when what in [:started, :stopped] -> [{what, id} | received()]
      after
        0 -> []
      end
    end
  end

  describe "restart_child/2" do
    test "starts a worker that had nothing to do, or that ended by itself", %{table: table} do
      :ets.insert(table, {:idle, :ignore})

      parent =
        parent!([worker(:idle, table, %{restart: :transient}), worker(:bare, table)], [:idle])

      assert BackgroundWorkers.restart_child(:idle, parent) == {:ok, :undefined}

      :ets.delete(table, :idle)
      assert {:ok, pid} = BackgroundWorkers.restart_child(:idle, parent)
      assert BackgroundWorkers.whereis(:idle, parent) == pid
      assert BackgroundWorkers.restart_child(:idle, parent) == {:error, :running}

      ref = Process.monitor(pid)
      send(pid, :finish)
      assert_receive {:DOWN, ^ref, _, _, :normal}
      assert BackgroundWorkers.whereis(:idle, parent) == nil
      assert {:ok, _} = BackgroundWorkers.restart_child(:idle, parent)

      # As the supervisor itself for one without a keeper, or without anything.
      assert BackgroundWorkers.restart_child(:bare, parent) == {:error, :running}
      assert BackgroundWorkers.restart_child(:nobody, parent) == {:error, :not_found}
    end

    # Mutant: the rollup asks the main supervisor -> red.
    test "linking an install starts its rollup, whose processes had answered :ignore" do
      Link.reset_cache()
      previous = Application.get_env(:platform, :rollup_supervise_on_link)
      Application.put_env(:platform, :rollup_supervise_on_link, true)

      on_exit(fn ->
        Application.put_env(:platform, :rollup_supervise_on_link, previous)
        Link.reset_cache()
      end)

      rollup = [Pusher, Sweeper, Curation]
      parent = parent!(rollup, rollup)
      assert pids(parent, rollup) == Map.new(rollup, &{&1, nil})

      {:ok, _} = Link.apply_link(%{"rollup" => %{"role" => "parent", "status" => "unlinked"}})
      Link.reset_cache()
      Supervision.ensure_started(:parent, parent)
      assert %{Pusher => nil, Sweeper => sweeper, Curation => curation} = pids(parent, rollup)
      assert is_pid(sweeper) and is_pid(curation)
    end
  end
end
