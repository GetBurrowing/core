defmodule Platform.BackgroundEventsDatabaseTest do
  @moduledoc """
  The second half of `Platform.BackgroundWorkersDatabaseTest` (task 01a2aa81 stage
  2): a process that works by events, and what a process reads when it starts.

    * An event that arrives while the database is away doesn't end the process. It
      is lost with one line that names it, or kept where the process has a place
      for it. For a task's router see
      `Platform.Orchestration.TaskRouterDatabaseTest`.
    * A process starts without the database, and what it couldn't read then it
      reads later: "couldn't read" is never "nothing stored".
  """
  use Platform.DataCase, async: false

  import Ecto.Query
  import Platform.DatabaseFaults

  alias Platform.Agents.MeetingHistorianHandler
  alias Platform.Chat.AdHocFreezeListener
  alias Platform.Files.CatalogEmitter
  alias Platform.Meetings
  alias Platform.Meetings.{IntentClassifier, IntentDispatcher, MeetingNotifier}
  alias Platform.Orchestration.TaskRouterWatcher
  alias Platform.Org.Wiki.Indexer
  alias Platform.Responsibilities.{Registry, Responsibility, Router}
  alias Platform.Rollup.{Curation, Link, Pusher, Sweeper}
  alias Platform.Sharing
  alias Platform.Sharing.{UsageBatcher, UsageEvents}
  alias Platform.Tasks

  @moduletag :capture_log
  @again 30_000
  @quiet [first_push_ms: 60_000, first_sweep_ms: 60_000, first_curate_ms: 60_000]

  defmodule Memory do
    @behaviour Platform.Memory.Provider
    @impl true
    def ingest(entries, config) do
      send(config[:test_pid], {:ingest, Enum.map(entries, & &1.content)})
      {:ok, length(entries)}
    end

    @impl true
    def search(_query, _opts, _config), do: {:ok, []}
    @impl true
    def delete(ids, _config), do: {:ok, length(ids)}
    @impl true
    def health(_config), do: :ok
  end

  defmodule Notifications do
    def fan_out_to_humans(_ids, _payload, _opts \\ []), do: :ok
    def fan_out_to_user(_id, _payload, _opts \\ []), do: :ok
  end

  setup do
    Link.reset_cache()
    on_exit(&Link.reset_cache/0)
    env!(:notifications_module, Notifications)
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

  # Not linked and not named: a process that ends is seen, and doesn't end the test.
  defp start!(module, arg) do
    {:ok, pid} = GenServer.start(module, arg)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    _ = :sys.get_state(pid)
    pid
  end

  defp one_line!(turn, module) do
    assert [{:warning, line}] = turn.lines
    assert line =~ "[#{inspect(module)}] database away, "
    refute line =~ "\n"
    line
  end

  # ── Events that are lost ───────────────────────────────────────────────

  # {process, event}
  @events [
    {AdHocFreezeListener, :agent_first_state_op},
    {MeetingNotifier, :meeting_started},
    {MeetingNotifier, :meeting_cancelled},
    {MeetingHistorianHandler, :meeting_ended},
    {CatalogEmitter, :ingested},
    {IntentDispatcher, :intent_enqueued},
    {IntentClassifier, :transcript_chunk}
  ]

  # The start argument, the message, and the id its line names.
  defp event!(AdHocFreezeListener, name) do
    id = Ecto.UUID.generate()
    {[], {name, id, Ecto.UUID.generate()}, id}
  end

  defp event!(module, name) when module in [MeetingNotifier, MeetingHistorianHandler] do
    meeting = meeting!()
    {[], {name, meeting}, meeting.id}
  end

  defp event!(CatalogEmitter, name) do
    id = Ecto.UUID.generate()
    server = :"catalog_#{System.unique_integer([:positive])}"
    cast = {:"$gen_cast", {name, id, project!().id, false}}
    {[name: server], cast, id}
  end

  defp event!(IntentDispatcher, name) do
    id = Ecto.UUID.generate()
    {[], {name, %{meeting_id: id}}, id}
  end

  # The classifier needs somebody to classify for before it asks for the mute.
  defp event!(IntentClassifier, name) do
    id = Ecto.UUID.generate()
    text = "we should book a follow-up meeting about the onboarding funnel next week"

    payload = %{
      room_id: "room-#{id}",
      meeting_id: id,
      transcript_id: id,
      segment: %{id: "segment", text: text, speaker_identity: "user:#{id}"}
    }

    {[assignee_fun: nil], {name, payload}, id}
  end

  for {{module, name}, n} <- Enum.with_index(@events), fault <- faults() do
    test "#{n} #{inspect(module)} outlives #{fault} at #{name}" do
      {module, name, fault} = {unquote(module), unquote(name), unquote(fault)}
      {arg, message, id} = event!(module, name)
      pid = start!(module, arg)

      turn = turn!(pid, message, fault)
      assert turn.down == nil, "ended with #{inspect(turn.down, limit: 5)}"
      lost!(module, turn, id, fault)

      next = turn!(pid, message)
      assert next.down == nil
      assert next.queries > 0
      refute Enum.any?(next.lines, fn {_level, line} -> line =~ "database away" end)
      done!(module, name, next, message)
    end
  end

  # The card is missing, and counted as that.
  defp lost!(CatalogEmitter, turn, id, _fault) do
    assert turn.state == %{turn.before | seen: 1, errors: 1}
    assert one_line!(turn, CatalogEmitter) =~ id
  end

  # Its reads for an utterance have catches of their own.
  defp lost!(IntentClassifier, turn, _id, _fault) do
    assert Map.delete(turn.state, :recent_chunks) == Map.delete(turn.before, :recent_chunks)
  end

  defp lost!(module, turn, id, _fault) do
    assert turn.state == turn.before
    assert one_line!(turn, module) =~ id
  end

  defp done!(MeetingNotifier, :meeting_started, _turn, {_, meeting}),
    do: assert(Repo.reload!(meeting).notified_at)

  defp done!(MeetingNotifier, :meeting_cancelled, _turn, {_, meeting}),
    do: assert(Repo.reload!(meeting).cancellation_notified_at)

  # It wasn't recorded as done, so this wasn't a duplicate.
  defp done!(MeetingHistorianHandler, _name, turn, {_, meeting}),
    do: assert(Map.has_key?(turn.state.last_dispatched_at, meeting.id))

  defp done!(_module, _name, _turn, _message), do: :ok

  test "a meeting's muted switch that couldn't be read ends neither process" do
    id = Ecto.UUID.generate()

    unreadable!("meetings")
    pid = start!(IntentDispatcher, [])
    turn = turn!(pid, {:"$gen_call", {self(), make_ref()}, {:drain, id}})
    readable!("meetings")

    assert turn.down == nil
    assert_received {_ref, :database_away}
    assert one_line!(turn, IntentDispatcher) =~ id
  end

  # These had a catch of their own.
  for fault <- faults() do
    test "a message for the attention router and the recent index already outlived #{fault}" do
      {:ok, index} =
        Platform.Chat.RecentElsewhere.Index.start_link(name: :away_index, table: :away_index)

      Process.unlink(index)
      on_exit(fn -> if Process.alive?(index), do: GenServer.stop(index) end)
      posted = %{message_id: Ecto.UUID.generate()}

      attention =
        Process.whereis(Platform.Chat.AttentionRouter) ||
          start_supervised!(Platform.Chat.AttentionRouter)

      for {pid, message} <- [
            {attention, {:telemetry_message_posted, posted}},
            {index, {:recent_elsewhere_posted, posted}}
          ] do
        turn = turn!(pid, message, unquote(fault))
        assert turn.down == nil
        assert turn.state == turn.before
        assert turn!(pid, message).queries > 0
      end
    end
  end

  # Mutant: it isn't built again -> red.
  test "the recent index is built once the database is there" do
    {:ok, space} =
      Platform.Chat.create_space(%{name: "Away", slug: "away-index", kind: "channel"})

    user = user!()

    {:ok, participant} =
      Platform.Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        joined_at: DateTime.utc_now()
      })

    {:ok, _} =
      Platform.Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: "said before the start"
      })

    unreadable!("chat_messages")
    index = Platform.Chat.RecentElsewhere.Index
    {:ok, pid} = index.start_link(name: :away_index, table: :away_index)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    assert :sys.get_state(pid).rings == 0

    turn = turn!(pid, :rebuild)
    readable!("chat_messages")
    assert turn.timers == [{:rebuild, @again}]
    assert one_line!(turn, index)
    assert turn!(pid, :rebuild).state.rings > 0
  end

  # ── The indexer keeps what waits ───────────────────────────────────────

  # Mutants: counts towards `max_attempts`; a lost read is a deleted row -> red.
  test "pages and entries wait for the database, however long it's away" do
    env!(:memory_service, provider: Memory, test_pid: self())
    {:ok, page} = Platform.Org.Wiki.upsert_page("org/away.md", %{content: "a page"})
    {:ok, entry} = Platform.Org.Wiki.Journal.append(%{content: "an entry", date: ~D[2026-05-19]})
    pid = start!(Indexer, tick_ms: 60_000, retry_max_ms: 40, max_attempts: 3)

    for fault <- faults() do
      send(pid, {:wiki_page_written, %{page_id: page.id}})
      turn = turn!(pid, :flush, fault)
      assert turn.down == nil
      assert Map.keys(turn.state.pending_pages) == [page.id]
      assert one_line!(turn, Indexer) =~ "1 of pages"
      assert [{:retry_flush, ms}] = turn.timers
      assert ms <= 40

      # Its own retry, with the database back.
      assert_receive {:ingest, ["a page"]}, 1_000
    end

    _ = :sys.get_state(pid)
    send(pid, {:wiki_page_written, %{page_id: page.id}})
    send(pid, {:wiki_journal_appended, %{entry_id: entry.id}})
    for table <- ["org_wiki_pages", "org_wiki_journal_entries"], do: unreadable!(table)

    for _ <- 1..5 do
      send(pid, :retry_flush)
      Process.sleep(50)
      waiting!(turn!(pid, :flush), page, entry)
    end

    for table <- ["org_wiki_pages", "org_wiki_journal_entries"], do: readable!(table)
    assert Indexer.flush_now(pid) == :ok
    assert_received {:ingest, ["a page"]}
    assert_received {:ingest, ["an entry"]}
    assert %{pending_pages: pages, pending_journal: journal} = :sys.get_state(pid)
    assert pages == %{} and journal == %{}
  end

  defp waiting!(turn, page, entry) do
    assert Map.keys(turn.state.pending_pages) == [page.id]
    assert Map.keys(turn.state.pending_journal) == [entry.id]
    assert turn.state.retry_attempts == %{pages: 0, journal: 0, deletes: 0}
    refute_received {:ingest, _}
  end

  # A page that was deleted is not asked for again.
  test "a page without a row is dropped, with the database there" do
    env!(:memory_service, provider: Memory, test_pid: self())
    pid = start!(Indexer, tick_ms: 60_000)
    send(pid, {:wiki_page_written, %{page_id: Ecto.UUID.generate()}})
    assert turn!(pid, :flush).state.pending_pages == %{}
  end

  # ── Starting without the database ──────────────────────────────────────

  # Mutant: a read that failed is an empty list -> red.
  for fault <- faults() do
    test "duties that couldn't be read at the start (#{fault}) are read later, and fire" do
      duty = duty!("cron", %{"expression" => "30 7 * * *"})
      hook = duty!("webhook", %{"path" => "/away"})
      watch_events!([:platform, :responsibility, :unfilled])
      now = ~U[2026-03-02 07:00:00.000000Z]

      start = start_away!(Router, [now_fn: fn -> now end], unquote(fault))
      assert start.state.not_loaded == [:cron, :event_topic, :chat_pattern, :webhook]
      assert start.timers == [{:tick, 60_000}]

      turn = turn!(start.pid, {:tick_at, now}, unquote(fault))
      assert turn.down == nil
      assert turn.state == turn.before

      back = turn!(start.pid, {:tick_at, now})
      assert back.state.not_loaded == []
      assert Enum.any?(back.state.by_trigger.webhooks, &(&1.id == hook.id))

      turn!(start.pid, {:tick_at, DateTime.add(now, 30 * 60)})
      assert_received {:event, %{key: key}} when key == duty.key
      turn!(start.pid, {:"$gen_cast", {:webhook_fire, "/away", %{}}})
      assert_received {:event, %{key: key}} when key == hook.key
    end

    test "duties that couldn't be registered at the start (#{fault}) are registered later" do
      provider = Platform.Responsibilities.Handlers.SecurityCveScan
      Repo.delete_all(from(r in Responsibility, where: r.key == "security.cve_scan"))
      Phoenix.PubSub.subscribe(Platform.PubSub, Router.changed_topic())

      start = start_away!(Registry, [providers: [provider]], unquote(fault))
      assert start.state.last_results.ok == []
      assert start.timers == [{{:register, true}, @again}]
      assert one_line!(start, Registry)

      turn!(start.pid, {:register, true})
      assert Repo.get_by(Responsibility, key: "security.cve_scan")
      assert_received {:responsibilities_changed, :all}
    end

    test "the task routers' watcher starts without the database (#{fault})" do
      env!(:task_router_watcher_reconcile, true)
      start = start_away!(TaskRouterWatcher, [], unquote(fault))
      assert start.timers == [{:boot, @again}]
      assert one_line!(start, TaskRouterWatcher)

      turn = turn!(start.pid, :boot)
      assert turn.queries > 0
      assert [{:reconcile, _ms}] = turn.timers
    end

    # Mutant: no guard against a second subscription -> red.
    for module <- [MeetingNotifier, MeetingHistorianHandler] do
      test "#{inspect(module)} hears a project once after a start without the database (#{fault})" do
        [known, added] = [project!(), project!()]
        start = start_away!(unquote(module), [], unquote(fault))
        assert start.timers == [{:subscribe_projects, @again}]
        assert one_line!(start, unquote(module))
        assert subscriptions(start.pid, known) == 0

        turn!(start.pid, {:project_meetings_topic_added, added.id})
        turn = turn!(start.pid, :subscribe_projects, unquote(fault))
        assert turn.timers == [{:subscribe_projects, @again}]
        turn!(start.pid, :subscribe_projects)
        assert subscriptions(start.pid, known) == 1
        assert subscriptions(start.pid, added) == 1
      end
    end

    # Mutant: a role that couldn't be read is no role -> red.
    test "the rollup's processes start without the database (#{fault}), and end if it isn't theirs" do
      for {module, role, message} <- rollup() do
        {:ok, pid} = start_rollup!(module, unquote(fault))
        turn = turn!(pid, message, unquote(fault))
        assert turn.down == nil
        assert turn.state == turn.before
        assert turn.timers == [{message, @again}]
        assert one_line!(turn, module)
        assert turn!(pid, message).down == :normal
        assert module.start_link(name: :"#{role}_none") == :ignore
      end
    end
  end

  test "the rollup's processes work once the role could be read" do
    for {module, role, message} <- rollup() do
      {:ok, _} = Link.apply_link(%{"rollup" => %{"role" => "#{role}", "status" => "unlinked"}})
      {:ok, pid} = start_rollup!(module, :refused)
      assert :sys.get_state(pid).role == :unread
      Link.reset_cache()

      send(pid, message)
      assert :sys.get_state(pid).role == role
      # The message it sent itself.
      _ = :sys.get_state(pid)
      Link.reset_cache()
      turn = turn!(pid, message)
      assert turn.down == nil
      assert [{^message, ms}] = turn.timers
      assert ms != @again
    end
  end

  # Mutant: `restart: :permanent` for the three -> red.
  test "the rollup's processes that end because it isn't theirs don't count as restarts" do
    env!(:rollup_supervise_on_link, true)
    # The limits of `Platform.Supervisor`, the defaults: a fourth restart within 5 s
    # ends it.
    children = [%{id: :crashes, start: {Agent, :start_link, [fn -> :ok end]}}]

    supervisor =
      start_supervised!(%{
        id: :parent,
        type: :supervisor,
        start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
      })

    Link.reset_cache()
    use_repo!(supervisor, away_repo!())

    started =
      for {module, _role, message} <- rollup() do
        {:ok, pid} = Supervisor.start_child(supervisor, {module, @quiet})
        assert :sys.get_state(pid).role == :unread
        {module, pid, message}
      end

    use_repo!(supervisor, Repo)

    for {module, pid, message} <- started do
      ref = Process.monitor(pid)
      send(pid, message)
      assert_receive {:DOWN, ^ref, _, _, :normal}, 5_000
      assert running(supervisor, module) == :undefined
    end

    # A crash is still a restart, and only that one was counted.
    crashed = running(supervisor, :crashes)
    Process.exit(crashed, :kill)
    assert_eventually(fn -> running(supervisor, :crashes) not in [crashed, :restarting] end)
    assert Process.alive?(supervisor)

    {:ok, _} = Link.apply_link(%{"rollup" => %{"role" => "parent", "status" => "unlinked"}})
    Link.reset_cache()
    Platform.Rollup.Supervision.ensure_started(:parent, supervisor)
    assert is_pid(running(supervisor, Sweeper))
    assert is_pid(running(supervisor, Curation))
    assert running(supervisor, Pusher) == :undefined

    # A crash of one of the three is started again, as ever.
    sweeper = running(supervisor, Sweeper)
    Process.exit(sweeper, :kill)

    assert_eventually(fn ->
      pid = running(supervisor, Sweeper)
      is_pid(pid) and pid != sweeper
    end)
  end

  defp running(supervisor, id) do
    {^id, pid, _, _} = supervisor |> Supervisor.which_children() |> List.keyfind(id, 0)
    pid
  end

  defp rollup,
    do: [{Pusher, :child, :push}, {Sweeper, :parent, :sweep}, {Curation, :parent, :curate}]

  defp start_rollup!(module, fault) do
    Link.reset_cache()
    name = :"away_#{System.unique_integer([:positive])}"
    started = with_fault!(fault, fn -> module.start_link([name: name] ++ @quiet) end)

    with {:ok, pid} <- started do
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
      started
    end
  end

  test "mailboxes are polled after a start without the database" do
    account = account!()
    unreadable!("mail_accounts")
    start_supervised!(Platform.Mail.Inbound.Supervisor)
    Process.sleep(200)
    assert Platform.Mail.Inbound.poller_pid(account.id) == nil
    readable!("mail_accounts")
    assert_eventually(fn -> is_pid(Platform.Mail.Inbound.poller_pid(account.id)) end, 10_000)
  end

  test "the sharing switch that couldn't be read at the start is read before the next flush" do
    {:ok, _} = Sharing.set(:usage_counts, true, :system)
    UsageEvents.set_counting(false)
    unreadable!("install_sharing")
    pid = start!(UsageBatcher, interval_ms: :manual)
    turn = turn!(pid, :refresh)
    readable!("install_sharing")

    assert turn.timers == [{:refresh, @again}]
    refute UsageEvents.counting?()
    assert turn!(pid, :refresh).timers == []
    assert UsageEvents.counting?()
  end

  # ── Fixtures ───────────────────────────────────────────────────────────

  defp subscriptions(pid, project) do
    Platform.PubSub
    |> Elixir.Registry.lookup(Meetings.project_meetings_topic(project.id))
    |> Enum.count(fn {subscriber, _} -> subscriber == pid end)
  end

  defp project! do
    {:ok, project} = Tasks.create_project(%{name: "Away #{System.unique_integer([:positive])}"})
    project
  end

  defp meeting! do
    n = System.unique_integer([:positive])
    {:ok, meeting} = Meetings.create_meeting(%{project_id: project!().id, name: "Away #{n}"})
    meeting
  end

  defp duty!(kind, config) do
    {:ok, duty} =
      Platform.Responsibilities.create_responsibility(%{
        key: "away.#{kind}",
        feature: "away",
        scope: "global",
        cost_profile: "high_freq_low_cost",
        trigger_kind: kind,
        trigger_config: config,
        enabled: true
      })

    duty
  end

  defp watch_events!(event) do
    id = "away-#{System.unique_integer([:positive])}"
    test = self()
    :telemetry.attach(id, event, fn _, _, metadata, _ -> send(test, {:event, metadata}) end, nil)
    on_exit(fn -> :telemetry.detach(id) end)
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
          "imap_host" => "127.0.0.1",
          "imap_port" => 1,
          "imap_tls" => "tls",
          "read_enabled" => true,
          "inbound_space_id" => space.id
        },
        %{imap: "imap-pass"}
      )

    account
  end
end
