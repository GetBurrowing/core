defmodule Platform.BackgroundWorkersDatabaseTest do
  @moduledoc """
  A process that works by a timer never ends because the database is away (task
  01a2aa81). Every worker of core gets its own timer message in each of the three
  real faults of `Platform.DatabaseFaults`: it stays the same process with the same
  state, logs one line and arms its timer again; with the database back its next
  turn asks it again.

  The second half: "couldn't read" is never taken for "nothing stored".
  """
  use Platform.DataCase, async: false

  import Platform.DatabaseFaults

  alias Platform.Agents.SystemEventScheduler
  alias Platform.Calendar.RefreshWorker, as: CalendarRefresh
  alias Platform.Calendar.Subscription
  alias Platform.Chat.{Attachment, AttachmentReaper}
  alias Platform.Meetings.{SummarizerSweeper, TranscriberRedispatcher}
  alias Platform.Orchestration.{TaskRouterSupervisor, TaskRouterWatcher}
  alias Platform.Responsibilities.{Responsibility, Router}
  alias Platform.Rollup.Link
  alias Platform.Security.Sweeper, as: SecuritySweeper
  alias Platform.Sharing
  alias Platform.Sharing.{UsageBatcher, UsageEvents}
  alias Platform.Tasks.DeployMergeReconciler
  alias Platform.Vault

  @moduletag :capture_log

  defmodule Runner do
    def available?, do: :ok
    def merged_pr(_), do: {:ok, nil}
  end

  @minute 60_000
  @hour 60 * @minute

  # {worker, init argument, its timer message, the delay it then sets}
  @workers [
    {Platform.Chat.AttachmentReaper, [], :tick, 5 * @minute},
    {DeployMergeReconciler, [], :tick, 5 * @minute},
    {Platform.Orchestration.TaskRouterWatcher, [], :reconcile, 5 * @minute},
    {Platform.Calendar.RefreshWorker, [], :tick, 10_000},
    {Platform.Vault.RefreshWorker, [], :check, 30 * @minute},
    {Platform.Security.Sweeper, [respect_cadence: false], :tick, @hour},
    {Platform.Chat.SpacePurger, [], :tick, 24 * @hour},
    {Platform.Files.Purger, [], :tick, 24 * @hour},
    {Platform.Prototypes.Purger, [], :tick, 24 * @hour},
    {Platform.Tenancy.ContainerPurger, [], :tick, 24 * @hour},
    {Platform.Agents.SystemEventScheduler, [], :check, @minute},
    {Platform.Meetings.CandidateSweeper, [], :tick, 1_000},
    {Platform.Meetings.MeetingSweeper, [], :tick, 30_000},
    {Platform.Feedback.IntakeSweeper, [], :tick, 5 * @minute},
    {Platform.Updates.HoldWatcher, [], :sweep, 5 * @minute},
    {Platform.Memory.Insights.Purger, [], :tick, @hour},
    {Platform.Memory.Insights.Disseminator, [], :tick, :next_morning},
    {Platform.Habits.Pruner, [], :tick, 24 * @hour},
    {Platform.Calendar.DraftPruner, [], :tick, 24 * @hour},
    {Platform.Sharing.UsageBatcher, [interval_ms: @hour], :flush, @hour},
    {Platform.Rollup.Pusher, [push_ms: 15 * @minute], :push, 15 * @minute},
    {Platform.Rollup.Sweeper, [sweep_ms: @hour], :sweep, @hour},
    {Platform.Rollup.Curation, [curate_ms: 5 * @minute], :curate, 5 * @minute},
    {Platform.Federation.Peers.Boot, [], :scan, @minute}
  ]

  # These had a catch of their own that leaves nothing open. Their lines are theirs.
  @survivors [
    {Platform.Mail.Outbox, [], :tick, 5_000},
    {Platform.Plugins.Directory.Publisher, [], :tick, 5_000},
    {Platform.SupportAccess.Sweeper, [], :tick, @minute},
    {Platform.Federation.DeadLetterReplay, [], :prune, :any},
    {Platform.Federation.DeadLetterReplay, [], :rollup, :any},
    {Platform.Plugins.Jobs.Ticker, [tick_ms: 30_000], :tick, 30_000}
  ]

  @measured [AttachmentReaper, DeployMergeReconciler, TaskRouterWatcher, CalendarRefresh]

  # Workers with an interval of 5 minutes or more, whose first turn used to come one
  # interval after the start. The others with such an interval start sooner.
  @first_turn_spread [
    AttachmentReaper,
    DeployMergeReconciler,
    TaskRouterWatcher,
    Platform.Vault.RefreshWorker,
    SecuritySweeper,
    Platform.Chat.SpacePurger,
    Platform.Files.Purger,
    Platform.Prototypes.Purger,
    Platform.Tenancy.ContainerPurger,
    Platform.Feedback.IntakeSweeper,
    Platform.Memory.Insights.Purger,
    Platform.Habits.Pruner,
    Platform.Calendar.DraftPruner
  ]

  setup do
    Link.reset_cache()
    on_exit(&Link.reset_cache/0)
    :ok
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

  # What a worker needs to reach the database at all.
  defp ready!(DeployMergeReconciler),
    do: env!(:deploy_merge_reconciler, merge_runner: Runner)

  defp ready!(TaskRouterWatcher), do: env!(:task_router_watcher_reconcile, true)
  defp ready!(Platform.Feedback.IntakeSweeper), do: env!(:feedback_policy, "quarantined")

  defp ready!(Platform.Updates.HoldWatcher) do
    %{status_path: path} = Platform.UpdaterFixtures.setup_updater_dirs()
    Platform.UpdaterFixtures.write_status!(path)
  end

  defp ready!(Platform.SupportAccess.Sweeper) do
    dir = Path.join(System.tmp_dir!(), "support-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    env!(:support_access,
      vendor_keys: %{"k" => String.duplicate("k", 32)},
      state_path: Path.join(dir, "state.json"),
      shell_events_path: Path.join(dir, "events.jsonl")
    )
  end

  defp ready!(_worker), do: :ok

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

  defp armed!(turn, message, :any), do: assert([{^message, _ms}] = turn.timers)

  defp armed!(turn, message, :next_morning) do
    assert [{^message, ms}] = turn.timers
    assert ms in 1_000..(25 * @hour)
  end

  defp armed!(turn, message, ms), do: assert(turn.timers == [{message, ms}])

  # Mutants: the exit clause removed; the timer not armed after :database_away -> red.
  for {{worker, arg, message, delay}, n} <- Enum.with_index(@workers),
      fault <- faults() do
    test "#{n} #{inspect(worker)} outlives #{fault}" do
      {worker, arg, message, delay} = unquote(Macro.escape({worker, arg, message, delay}))
      ready!(worker)
      pid = start!(worker, arg)

      turn = turn!(pid, message, unquote(fault))
      assert turn.down == nil, "ended with #{inspect(turn.down, limit: 5)}"
      assert turn.state == turn.before
      armed!(turn, message, delay)
      one_line!(turn, worker)

      Link.reset_cache()
      next = turn!(pid, message)
      assert next.down == nil
      assert next.queries > 0
      refute Enum.any?(next.lines, fn {_level, line} -> line =~ "database away" end)
    end
  end

  for {worker, arg, message, delay} <- @survivors, fault <- faults() do
    test "#{inspect(worker)} #{message} already outlived #{fault}" do
      {worker, arg, message, delay} = unquote(Macro.escape({worker, arg, message, delay}))
      ready!(worker)
      pid = start!(worker, arg)

      turn = turn!(pid, message, unquote(fault))
      assert turn.down == nil
      assert turn.state == turn.before
      armed!(turn, message, delay)
      assert turn.lines != []
      assert turn!(pid, message).queries > 0
    end
  end

  for fault <- faults() do
    # Its timer starts a callback that calls back into the sweeper.
    test "SummarizerSweeper's sweep outlives #{fault}" do
      pid = start!(SummarizerSweeper, [])
      ref = make_ref()

      turn = turn!(pid, {:"$gen_call", {self(), ref}, :sweep_now}, unquote(fault))
      assert turn.down == nil
      assert_receive {^ref, {:ok, []}}, 5_000
      assert turn.state == turn.before
      one_line!(turn, SummarizerSweeper)
    end

    # The account is read before the guarded poll.
    test "a mailbox poller outlives #{fault}, and only a missing account stops it" do
      account = account!()
      pid = start!(Platform.Mail.Inbound.Poller, account.id)

      turn = turn!(pid, :poll, unquote(fault))
      assert turn.down == nil
      assert turn.state == turn.before
      armed!(turn, :poll, :any)
      one_line!(turn, Platform.Mail.Inbound.Poller)

      assert turn!(pid, :poll).queries > 0
      Repo.delete!(Repo.get!(Platform.Mail.Account, account.id))
      assert turn!(pid, :poll).down == :normal
    end

    test "a room waiting for its transcriber keeps its loop through #{fault}" do
      pid = Process.whereis(TranscriberRedispatcher) || start_supervised!(TranscriberRedispatcher)
      {room, ref} = {Ecto.UUID.generate(), make_ref()}
      loops = :sys.replace_state(pid, &Map.put(&1, room, ref))

      turn = turn!(pid, {:attempt, room, ref}, unquote(fault))
      assert turn.down == nil
      assert turn.state == loops
      assert [{{:attempt, ^room, ^ref}, _ms}] = turn.timers
      one_line!(turn, TranscriberRedispatcher)
      :sys.replace_state(pid, &Map.delete(&1, room))
    end

    test "a cron duty that is due during #{fault} stays due" do
      {pid, duty, due} = router_with_duty!()
      watch_events!([:platform, :responsibility, :unfilled])

      turn = turn!(pid, {:tick_at, due}, unquote(fault))
      assert turn.down == nil
      assert turn.state == turn.before
      one_line!(turn, Router)
      refute_received {:event, _}

      back = turn!(pid, {:tick_at, DateTime.add(due, 30)})
      assert_received {:event, %{key: key}} when key == duty.key
      assert Map.fetch!(back.state.cron_last_fire, duty.id) == DateTime.add(due, 30)
    end
  end

  # As measured: they turn together, and more than 3 restarts within 5 s end a
  # supervisor with the default limits, which the application's has.
  test "all of them turning while the database is away leave their supervisor alone" do
    together = Enum.filter(@workers, &(elem(&1, 0) in @measured))
    ready!(DeployMergeReconciler)
    ready!(TaskRouterWatcher)

    children =
      for {w, arg, _, _} <- together, do: %{id: w, start: {GenServer, :start_link, [w, arg]}}

    supervisor =
      start_supervised!(%{
        id: :parent,
        type: :supervisor,
        start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
      })

    before = Supervisor.which_children(supervisor)

    for {worker, _, message, _} <- together do
      {_, pid, _, _} = List.keyfind(before, worker, 0)
      assert turn!(pid, message, :refused).down == nil
    end

    assert Supervisor.which_children(supervisor) == before
  end

  # Mutant: `first_delay/2` returns the interval -> red in BackgroundSweepTest too.
  test "the workers with a long interval don't all begin in the same second" do
    for worker <- @first_turn_spread do
      {_, arg, message, interval} = List.keyfind(@workers, worker, 0)
      ready!(worker)
      assert [{^message, ms}] = init_timers(worker, arg)
      assert ms >= div(interval, 2) and ms < interval, "#{inspect(worker)}: #{ms}"
    end
  end

  # ── A real fault still ends the worker, or shows as it did ─────────────

  test "a real fault ends a worker that had no catch" do
    for {worker, table, code} <- [
          {AttachmentReaper, "chat_attachments", "42P01"},
          {AttachmentReaper, "chat_attachments", "23505"},
          {DeployMergeReconciler, "validations", "42501"},
          {CalendarRefresh, "calendar_subscriptions", "08006"},
          {TaskRouterWatcher, "tasks", "42P01"}
        ] do
      {_, arg, message, _} = List.keyfind(@workers, worker, 0)
      ready!(worker)
      pid = start!(worker, arg)
      unreadable!(table, code)
      turn = turn!(pid, message)
      readable!(table)
      assert {%Postgrex.Error{postgres: %{pg_code: ^code}}, _stack} = turn.down
      refute Enum.any?(turn.lines, fn {_level, line} -> line =~ "database away" end)
    end
  end

  test "a real fault is still logged by a worker that catches" do
    pid = start!(Platform.Memory.Insights.Purger, [])
    unreadable!("memory_insights", "42P01")
    turn = turn!(pid, :tick)
    assert turn.down == nil
    assert [{:error, line}] = turn.lines
    assert line =~ "[insight_purger] sweep crashed" and line =~ "Postgrex.Error"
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
    user = user!()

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

  # Mutant: a failed read of the last run is taken for "never ran" -> red.
  test "the scheduler doesn't start the historian inside its waiting time" do
    env!(:historian_threshold_tokens, 0)
    :ok = Platform.Agents.Historian.mark_run_started(nil)
    watch_events!([:platform, :agents, :historian_scheduler, :threshold_fired])
    pid = start!(SystemEventScheduler, anchors: [])

    unreadable!("org_historian_cursors", "57P01", column: "last_run_at")
    turn = turn!(pid, :check)
    readable!("org_historian_cursors")

    one_line!(turn, SystemEventScheduler)
    assert turn.state == turn.before
    refute_received {:event, _}

    # It would have: without the last run the same turn starts it.
    Repo.delete_all(Platform.Agents.HistorianCursor)
    turn!(pid, :check)
    assert_received {:event, _}
  end

  test "an anchor that is due while the database is away stays due" do
    pid = start!(SystemEventScheduler, [])
    evening = %{DateTime.utc_now() | hour: 23, minute: 59}

    unreadable!("org_historian_cursors")
    assert GenServer.call(pid, {:run_anchor_check_now, evening}) == {:error, :database_away}
    assert :sys.get_state(pid).last_fired == %{}
    readable!("org_historian_cursors")
    assert [_ | _] = GenServer.call(pid, {:run_anchor_check_now, evening})
  end

  test "a key whose holder couldn't be read is not reported as unfilled, and its scan is made up for" do
    {:ok, _} =
      Platform.Responsibilities.register_all([Platform.Responsibilities.Handlers.SecurityCveScan])

    key = "security.cve_scan"
    now = DateTime.utc_now()
    earlier = DateTime.add(now, -3 * 3_600)

    Repo.get_by!(Responsibility, key: key)
    |> then(
      &Ecto.Changeset.change(&1,
        metadata: Map.put(&1.metadata, "cadence", "#{earlier.minute} #{earlier.hour} * * *")
      )
    )
    |> Repo.update!()

    watch_events!(SecuritySweeper.unfilled_telemetry_event())
    pid = start!(SecuritySweeper, [])
    # The last turn that completed was 4 hours ago; the ones since met an outage.
    :sys.replace_state(pid, &%{&1 | last_turn_at: DateTime.add(now, -4 * 3_600)})

    unreadable!("role_assignments")
    turn = turn!(pid, :tick)
    readable!("role_assignments")
    assert turn.state == turn.before
    refute_received {:event, _}

    assert DateTime.compare(turn!(pid, :tick).state.last_turn_at, now) != :lt
    assert_received {:event, %{key: ^key}}
    turn!(pid, :tick)
    refute_received {:event, _}
  end

  # Mutant: the control's half-life for a person whose own couldn't be read -> red.
  test "a person whose retention couldn't be read keeps every signal, the others' go" do
    [one, two] = [user!(), user!()]
    ago = DateTime.add(DateTime.utc_now(), -200, :day)

    {:ok, experiment} =
      Platform.Experiments.create_experiment(%{
        slug: "away-half-life",
        name: "Away",
        surface_key: "habits.learned_defaults",
        surface_target: "chat.message_attention"
      })

    {:ok, _} =
      Platform.Experiments.add_variant(experiment, %{
        slug: "year",
        payload: %{"half_life_days" => 365},
        weight: 1
      })

    {:ok, _} = Platform.Experiments.Assignments.assign_once(experiment, {"user", one.id})

    pid = start!(Platform.Habits.Pruner, [])

    # The arm is read for those who are in one.
    for code <- ["57P01", "42P01"] do
      for user <- [one, two] do
        {:ok, _} =
          Platform.Habits.record(%{
            actor_user_id: user.id,
            space_id: nil,
            action: "chat.message_attention",
            target_type: "agent",
            target_id: Ecto.UUID.generate(),
            outcome: "chosen",
            rung: "rank"
          })
      end

      Repo.update_all(Platform.Habits.Signal, set: [inserted_at: ago])
      kept = signals_of(one)
      unreadable!("experiment_variants", code)
      turn = turn!(pid, :tick)
      readable!("experiment_variants")

      assert turn.down == nil
      assert Enum.any?(turn.lines, fn {_, line} -> line =~ "unreadable for 1 user(s)" end)
      assert signals_of(one) == kept
      assert signals_of(two) == 0
      turn!(pid, :tick)
      assert signals_of(one) == kept
    end
  end

  defp signals_of(user) do
    import Ecto.Query
    Repo.aggregate(from(s in Platform.Habits.Signal, where: s.actor_user_id == ^user.id), :count)
  end

  test "a sharing switch that couldn't be read is not a switch that is off" do
    {:ok, _} = Sharing.set(:usage_counts, true, :system)
    pid = start!(UsageBatcher, interval_ms: :manual)
    [{name, event} | _] = UsageEvents.telemetry_events()
    :telemetry.execute(event, %{}, %{})
    assert UsageEvents.pending() == %{name => 1}

    unreadable!("install_sharing")
    turn = turn!(pid, :flush)
    readable!("install_sharing")

    assert turn.state == turn.before
    assert UsageEvents.counting?()
    assert UsageEvents.pending() == %{name => 1}
  end

  # Mutant: the watcher goes on with an empty list -> red.
  test "a task's router isn't stopped because the list of tasks couldn't be read" do
    ready!(TaskRouterWatcher)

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

  # A change made to an empty state would replace the token that is stored.
  test "a rollup link that couldn't be read is never written over" do
    child = fn token ->
      %{
        "rollup" => %{
          "role" => "child",
          "status" => "linked",
          "hq" => %{"feed_url" => "http://hq.test/feed", "token" => token}
        }
      }
    end

    {:ok, {:child, _}} = Link.apply_link(child.("brf_stored"))

    # Every read notes its use; the write after it would work.
    Repo.query!("""
    CREATE FUNCTION away_vault() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN RAISE EXCEPTION 'away' USING ERRCODE = '57P03'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER away_vault BEFORE UPDATE OF last_used_at ON vault_credentials
    FOR EACH ROW EXECUTE FUNCTION away_vault()
    """)

    Link.reset_cache()
    assert Link.apply_link(child.(nil)) == {:error, :database_away}
    assert Link.apply_link(child.("brf_new")) == {:error, :database_away}
    Repo.query!("DROP FUNCTION away_vault() CASCADE")
    Link.reset_cache()
    assert Link.child_feed_token() == "brf_stored"

    # Nor one that can't be decrypted.
    Repo.query!("UPDATE vault_credentials SET encrypted_data = '\\x00ff' WHERE slug = $1", [
      Link.vault_key()
    ])

    Link.reset_cache()
    assert Link.apply_link(child.(nil)) == {:error, :unreadable}

    assert %{rows: [[<<0, 255>>]]} =
             Repo.query!("SELECT encrypted_data FROM vault_credentials WHERE slug = $1", [
               Link.vault_key()
             ])

    assert {:error, _} = Vault.get("not-stored")
  end

  # ── Fixtures ──────────────────────────────────────────────────────────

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

  defp watch_events!(event) do
    id = "away-#{System.unique_integer([:positive])}"
    test = self()
    :telemetry.attach(id, event, fn _, _, metadata, _ -> send(test, {:event, metadata}) end, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp router_with_duty! do
    {:ok, duty} =
      Platform.Responsibilities.create_responsibility(%{
        key: "away.duty",
        feature: "away",
        scope: "global",
        cost_profile: "high_freq_low_cost",
        trigger_kind: "cron",
        trigger_config: %{"expression" => "30 7 * * *"},
        enabled: true
      })

    pid = start!(Router, now_fn: fn -> ~U[2026-03-02 07:00:00.000000Z] end)

    assert Map.fetch!(:sys.get_state(pid).cron_next_fire, duty.id) ==
             ~U[2026-03-02 07:30:00.000000Z]

    {pid, duty, ~U[2026-03-02 07:30:00.000000Z]}
  end

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(
      Platform.Accounts.User.changeset(%Platform.Accounts.User{}, %{
        email: "away-#{n}@example.com",
        name: "Away",
        oidc_sub: "oidc-away-#{n}"
      })
    )
  end

  defp account! do
    n = System.unique_integer([:positive])
    user = user!()

    org_id = Platform.Tenancy.get_org_by_slug!("initech").id

    Repo.insert!(
      Platform.Tenancy.OrgMembership.changeset(%Platform.Tenancy.OrgMembership{}, %{
        user_id: user.id,
        org_id: org_id,
        role: "admin"
      })
    )

    {:ok, space} = Platform.Chat.create_space(%{name: "Away", slug: "away-#{n}", kind: "channel"})

    {:ok, account} =
      Platform.Mail.create_account(
        user,
        org_id,
        %{
          "name" => "away-#{n}",
          "smtp_tls" => "starttls",
          "username" => "away@acme.test",
          "imap_host" => "imap-#{n}.acme.test",
          "imap_port" => 993,
          "imap_tls" => "tls",
          "read_enabled" => true,
          "inbound_space_id" => space.id
        },
        %{imap: "imap-pass"}
      )

    account
  end
end
