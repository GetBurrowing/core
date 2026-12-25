defmodule PlatformWeb.ChatLiveMountQueryBudgetTest do
  @moduledoc """
  Task 01a2abe6 stage 5: the chat page runs the same number of Repo queries
  for a person in 10 spaces and for a person in 500.

  The page is built twice on a landing, and both are counted, each for the
  process that builds it (`:telemetry` runs a handler in the emitting
  process, so the handler sends `self()` along):

    * (a) the mount that is not connected: the whole HTTP request, which
      `get/2` runs in the test process;
    * (b) the connected mount with its first `handle_params/3` and its first
      render: the LiveView process, from `[:phoenix, :live_view, :mount,
      :start]` to its first `[:phoenix, :live_view, :render, :stop]`. That is
      the span `PlatformWeb.MountTiming` logs as `queries=`, and it ends
      before anything the view sent to itself or started as a task.

  TWO PEOPLE BUILT THE SAME WAY, each in an organisation of their own, one
  unit of ten spaces repeated once and fifty times. A unit holds four
  channels (one never opened, one part read and set to Off, one read to the
  tip, one archived), two direct messages
  with two different people, one group, and three task conversations (one
  pinned, two not). Every space has three messages from somebody else. Half
  the spaces of a unit carry a chat-mention inbox row on an unread message,
  so the person in 500 spaces has 250 such rows and the person in 10 has 5:
  the inbox check at mount once ran two queries for each of them, and a
  budget with equal inboxes would not see that come back. None of the rows
  is stale, because a stale row costs two queries once, when it is dismissed.

  Both people open the same kind of space: the read channel of their first
  unit.

  WHAT IS ASSERTED: the count at 500 equals the count at 10, for (a) and for
  (b) separately; and each count is pinned as a number, so a growth that does
  not depend on the number of spaces is seen too. When a count differs, the
  failure message lists the statements that ran a different number of times.

  NAMED MUTATIONS, each of which turns the equality red: one query for each
  row of the chat list put back into the mount; the per-space loop in
  `Platform.Chat.unread_counts_for_user/1`; the per-row check in
  `Platform.Inbox.reconcile_for_user/1`. NOT caught here, by construction:
  the old join in `Platform.Chat.list_user_conversations/2` runs the same
  number of queries as the new one and differs only in the rows it reads;
  `test/platform/chat/list_user_conversations_comparison_test.exs` guards it.

  `async: false`: the handler is attached VM-wide and the Agents row reads a
  feature flag from application env.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Inbox.Item
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.ChatPin
  alias Platform.Tasks.Task, as: TaskRow
  alias Platform.Types.UUIDv7

  @repo_query [:platform, :repo, :query]
  @mount_start [:phoenix, :live_view, :mount, :start]
  @render_stop [:phoenix, :live_view, :render, :stop]
  @span {__MODULE__, :span}

  # Measured on this branch (task 01a2abe6 stage 5, head 6d80e75ed) with the
  # fixture below: 180 and 177 for the person in 10 spaces and the same for
  # the person in 500. Lower them when a change removes queries; a change
  # that has to raise one says here which query it added and why that query
  # does not run once per space, per row or per inbox item.
  @not_connected_queries 180
  @connected_queries 177

  @few 10
  @many 500
  @unit 10
  @mentions_per_unit 5
  # Rows of a unit the chat list shows: three channels that are not archived,
  # two direct messages, the group and the pinned task conversation.
  @listed_per_unit 7

  # ── counting ─────────────────────────────────────────────────────────────

  @doc false
  # Runs in the EMITTING process and must never raise: `:telemetry` detaches
  # a raising handler VM-wide. Only this test's own process and processes
  # that have it in `$callers` (its LiveViews) are forwarded.
  def forward(event, _measurements, metadata, %{test_pid: test_pid, tag: tag}) do
    try do
      if self() == test_pid or test_pid in Process.get(:"$callers", []) do
        observe(event, metadata, test_pid, tag)
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  defp observe(@mount_start, %{socket: %{view: PlatformWeb.ChatLive} = socket}, _test_pid, _tag) do
    if Phoenix.LiveView.connected?(socket) and Process.get(@span) == nil do
      Process.put(@span, :open)
    end
  end

  defp observe(@render_stop, _metadata, _test_pid, _tag) do
    if Process.get(@span) == :open, do: Process.put(@span, :closed)
  end

  defp observe(@repo_query, metadata, test_pid, tag) do
    send(test_pid, {tag, :query, self(), Process.get(@span), statement(metadata)})
  end

  defp observe(_event, _metadata, _test_pid, _tag), do: :ok

  # The statement as Ecto sends it: parameters are placeholders ($1, $2) and a
  # list of ids is one array parameter, so two runs of one query read the
  # same whatever they were asked for. No values, no ids.
  defp statement(%{query: query}) when is_binary(query) do
    query
    |> String.replace(~r/\s+/, " ")
    |> String.slice(0, 220)
  end

  defp statement(_metadata), do: "(no statement)"

  defp attach_counters! do
    tag = make_ref()
    id = "chat-mount-budget-#{inspect(self())}-#{u()}"

    :ok =
      :telemetry.attach_many(
        id,
        [@repo_query, @mount_start, @render_stop],
        &__MODULE__.forward/4,
        %{test_pid: self(), tag: tag}
      )

    on_exit(fn -> :telemetry.detach(id) end)
    tag
  end

  defp flush(tag) do
    receive do
      {^tag, :query, _pid, _span, _statement} -> flush(tag)
    after
      0 -> :ok
    end
  end

  # Statements the given process ran; `span` narrows them to one span value.
  defp drain(tag, pid, span, acc \\ []) do
    receive do
      {^tag, :query, ^pid, got, statement} when span == :any or got == span ->
        drain(tag, pid, span, [statement | acc])

      {^tag, :query, _other, _got, _statement} ->
        drain(tag, pid, span, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  # (a): every query of the request, which runs in this process.
  defp not_connected_mount(person, tag) do
    flush(tag)
    html = person.conn |> get(person.path) |> html_response(200)
    {html, drain(tag, self(), :any)}
  end

  # (b): the LiveView's queries from mount start to its first render. The
  # request `live/2` makes first runs in this process and is not counted.
  defp connected_mount(person, tag) do
    flush(tag)
    {:ok, view, html} = live(person.conn, person.path)
    statements = drain(tag, view.pid, :open)
    # The span was opened and closed: the count is of a whole mount.
    {:dictionary, dictionary} = Process.info(view.pid, :dictionary)
    assert List.keyfind(dictionary, @span, 0) == {@span, :closed}
    {view, html, statements}
  end

  # Statements that ran a different number of times, most different first.
  defp difference(few, many) do
    f = Enum.frequencies(few)
    m = Enum.frequencies(many)

    (Map.keys(f) ++ Map.keys(m))
    |> Enum.uniq()
    |> Enum.map(&{&1, Map.get(f, &1, 0), Map.get(m, &1, 0)})
    |> Enum.reject(fn {_s, a, b} -> a == b end)
    |> Enum.sort_by(fn {_s, a, b} -> -abs(a - b) end)
    |> Enum.take(25)
    |> Enum.map_join("\n", fn {s, a, b} -> "  #{a} -> #{b}  #{s}" end)
  end

  # ── fixture ──────────────────────────────────────────────────────────────

  defp u, do: System.unique_integer([:positive])

  defp user!(label) do
    n = u()

    Repo.insert!(%User{
      email: "mount-budget-#{label}-#{n}@example.com",
      name: "Mount Budget #{label} #{n}",
      oidc_sub: "oidc-mount-budget-#{label}-#{n}",
      avatar_url: nil,
      preferences: %{"first_run_goal" => "existing"}
    })
  end

  defp member_of!(user, org_id) do
    %Platform.Tenancy.OrgMembership{}
    |> Platform.Tenancy.OrgMembership.changeset(%{
      user_id: user.id,
      org_id: org_id,
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp seat_row(space_id, %User{} = user, now, attrs \\ %{}) do
    Map.merge(
      %{
        id: UUIDv7.generate(),
        space_id: space_id,
        participant_type: "user",
        participant_id: user.id,
        role: "member",
        display_name: user.name,
        attention_mode: "mention",
        attention_config: %{},
        silenced: false,
        joined_at: now
      },
      attrs
    )
  end

  defp message_row(space_id, seat) do
    %{
      id: UUIDv7.generate(),
      space_id: space_id,
      participant_id: seat.id,
      content_type: "text",
      content: "message",
      structured_content: %{},
      metadata: %{},
      log_only: false,
      author_display_name: seat.display_name,
      author_participant_type: "user",
      author_user_id: seat.participant_id,
      author_agent_id: nil,
      inserted_at: DateTime.utc_now()
    }
  end

  # The ten spaces of one unit: `{kind, what the person has read, extras}`.
  # `:never` = never opened, `:oldest` = read up to the oldest of the three
  # messages, `:tip` = read to the newest.
  @unit_shape [
    {"channel", :never, []},
    {"channel", :oldest, [:off]},
    {"channel", :tip, []},
    {"channel", :never, [:archived]},
    {"dm", :oldest, []},
    {"dm", :never, []},
    {"group", :oldest, []},
    {"execution", :never, [:pinned]},
    {"execution", :oldest, []},
    {"execution", :never, []}
  ]
  # Positions in a unit whose newest message carries a chat-mention row.
  @mentioned [0, 1, 4, 6, 7]

  # A person in `count` spaces (a multiple of ten) with `count / 2`
  # chat-mention rows, and the path of the space they open.
  defp person_in!(count, conn) when rem(count, @unit) == 0 do
    # An organisation of the person's own: every member of an organisation
    # is shown all of its channels, so in a shared one the person in 10
    # spaces would be shown the other person's channels as well.
    org_id = Platform.TenancyFixtures.tenant_org_id("mount_budget_#{u()}")
    person = user!("in#{count}") |> member_of!(org_id)
    writer = user!("writer#{count}")
    third = user!("third#{count}")
    {:ok, project} = Tasks.create_project(%{name: "Mount budget #{u()}", org_id: org_id})
    now = DateTime.utc_now()

    shaped =
      for unit <- 1..div(count, @unit),
          {{kind, read, extras}, pos} <- Enum.with_index(@unit_shape) do
        n = u()

        task =
          if kind == "execution" do
            %TaskRow{}
            |> TaskRow.changeset(%{project_id: project.id, title: "Mount budget task #{n}"})
            |> Repo.insert!()
          end

        space = %{
          id: UUIDv7.generate(),
          kind: kind,
          name: if(kind in ["channel", "execution"], do: "Mount budget #{kind} #{n}"),
          slug: if(kind == "channel", do: "mount-budget-#{n}"),
          org_id: if(kind == "channel", do: org_id),
          is_direct: kind == "dm",
          metadata: if(task, do: %{"task_id" => task.id}, else: %{}),
          archived_at: if(:archived in extras, do: now),
          inserted_at: now,
          updated_at: now
        }

        # Each direct message is with a different person.
        other = if kind == "dm", do: user!("dm#{n}"), else: writer

        %{
          unit: unit,
          pos: pos,
          read: read,
          extras: extras,
          space: space,
          task: task,
          mine:
            seat_row(
              space.id,
              person,
              now,
              if(:off in extras, do: %{attention_mode: "off"}, else: %{})
            ),
          theirs: seat_row(space.id, other, now),
          extra_seat: if(kind == "group", do: seat_row(space.id, third, now))
        }
      end

    {^count, _} = Repo.insert_all(Space, Enum.map(shaped, & &1.space))

    seats =
      Enum.flat_map(
        shaped,
        &Enum.reject([&1.mine, &1.theirs, &1.extra_seat], fn s -> is_nil(s) end)
      )

    {_, _} = Repo.insert_all(Participant, seats)

    # Three messages a space, in two batches so that "the oldest" has the
    # smallest id whatever the order of two ids of one millisecond.
    oldest = Map.new(shaped, &{&1.space.id, message_row(&1.space.id, &1.theirs)})
    {^count, _} = Repo.insert_all(Message, Map.values(oldest))
    Process.sleep(2)
    middle = Enum.map(shaped, &message_row(&1.space.id, &1.theirs))
    {^count, _} = Repo.insert_all(Message, middle)
    Process.sleep(2)
    newest = Map.new(shaped, &{&1.space.id, message_row(&1.space.id, &1.theirs)})
    {^count, _} = Repo.insert_all(Message, Map.values(newest))

    for s <- shaped, s.read != :never do
      cursor = if s.read == :oldest, do: oldest[s.space.id].id, else: newest[s.space.id].id

      {1, _} =
        Repo.update_all(from(p in Participant, where: p.id == ^s.mine.id),
          set: [last_read_message_id: cursor]
        )
    end

    for s <- shaped, :pinned in s.extras do
      %ChatPin{}
      |> ChatPin.changeset(%{
        task_id: s.task.id,
        participant_kind: "user",
        participant_id: person.email,
        pinned_by: person.email
      })
      |> Repo.insert!()
    end

    items =
      for s <- shaped, s.pos in @mentioned do
        %{
          id: UUIDv7.generate(),
          user_id: person.id,
          kind: "chat_mention",
          source_type: "chat_message",
          source_id: newest[s.space.id].id,
          title: "You were mentioned",
          body: "body",
          url: "/chat",
          inserted_at: now
        }
      end

    mentions = div(count, @unit) * @mentions_per_unit
    {^mentions, _} = Repo.insert_all(Item, items)

    open = Enum.find(shaped, &(&1.unit == 1 and &1.pos == 2))

    %{
      user: person,
      conn: init_test_session(conn, current_user_id: person.id),
      path: "/chat/#{open.space.slug}",
      spaces: count,
      mentions: mentions
    }
  end

  defp live_mentions(person) do
    Repo.aggregate(
      from(i in Item,
        where:
          i.user_id == ^person.user.id and i.kind == "chat_mention" and is_nil(i.dismissed_at)
      ),
      :count
    )
  end

  # Distinct spaces the chat list of this HTML has a row for.
  defp listed(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(~s([data-role="chat-list-row"][data-space-id]))
    |> LazyHTML.attribute("data-space-id")
    |> Enum.uniq()
    |> length()
  end

  @flag_key :agents_goal_surface

  setup %{conn: conn} do
    previous = Application.get_env(:platform, @flag_key)
    on_exit(fn -> Application.put_env(:platform, @flag_key, previous) end)
    Application.put_env(:platform, @flag_key, false)

    tag = attach_counters!()

    # One landing by somebody else first, so that nothing the VM reads once
    # (and then keeps) is counted for whoever happens to be measured first.
    warm = person_in!(@unit, conn)
    _ = not_connected_mount(warm, tag)
    _ = connected_mount(warm, tag)

    few = person_in!(@few, conn)
    many = person_in!(@many, conn)
    flush(tag)

    %{tag: tag, few: few, many: many}
  end

  # ── tests ────────────────────────────────────────────────────────────────

  test "the handler forwards only this test's processes, and counts what they run", %{tag: tag} do
    flush(tag)
    for _ <- 1..3, do: Repo.aggregate(User, :count)
    assert length(drain(tag, self(), :any)) == 3

    {stranger, ref} =
      spawn_monitor(fn ->
        Process.delete(:"$callers")
        Repo.aggregate(User, :count)
      end)

    assert_receive {:DOWN, ^ref, :process, ^stranger, _reason}
    refute_received {^tag, :query, ^stranger, _span, _statement}
  end

  test "the fixture is what the page works through: 10 and 500 spaces, 5 and 250 mentions", %{
    tag: tag,
    few: few,
    many: many
  } do
    assert few.mentions == 5
    assert many.mentions == 250

    {few_html, _} = not_connected_mount(few, tag)
    {many_html, _} = not_connected_mount(many, tag)
    {_view, few_live_html, _} = connected_mount(few, tag)
    {_view, many_live_html, _} = connected_mount(many, tag)

    # The list shows a row for seven of every ten spaces, in both mounts.
    assert listed(few_html) == div(@few, @unit) * @listed_per_unit
    assert listed(many_html) == div(@many, @unit) * @listed_per_unit
    assert listed(few_live_html) == listed(few_html)
    assert listed(many_live_html) == listed(many_html)

    # Unread: every space but the read channel of each unit; the open space
    # is that channel of the first unit and was read to the tip already.
    assert map_size(Chat.unread_counts_for_user(few.user.id)) == div(@few, @unit) * 9
    assert map_size(Chat.unread_counts_for_user(many.user.id)) == div(@many, @unit) * 9

    # None of the mention rows was stale: four mounts later all are live.
    assert live_mentions(few) == 5
    assert live_mentions(many) == 250
  end

  test "(a) the mount that is not connected runs the same number of queries at 10 and 500", %{
    tag: tag,
    few: few,
    many: many
  } do
    {_html, few_statements} = not_connected_mount(few, tag)
    {_html, many_statements} = not_connected_mount(many, tag)

    assert length(many_statements) == length(few_statements),
           "the number of queries grew with the number of spaces: " <>
             "#{length(few_statements)} for #{@few} spaces, " <>
             "#{length(many_statements)} for #{@many}. Statements that ran a different " <>
             "number of times (10 -> 500):\n" <> difference(few_statements, many_statements)

    assert length(few_statements) == @not_connected_queries,
           "the mount that is not connected ran #{length(few_statements)} queries, " <>
             "pinned at #{@not_connected_queries}"
  end

  test "(b) the connected mount runs the same number of queries at 10 and 500", %{
    tag: tag,
    few: few,
    many: many
  } do
    {_view, _html, few_statements} = connected_mount(few, tag)
    {_view, _html, many_statements} = connected_mount(many, tag)

    assert length(many_statements) == length(few_statements),
           "the number of queries grew with the number of spaces: " <>
             "#{length(few_statements)} for #{@few} spaces, " <>
             "#{length(many_statements)} for #{@many}. Statements that ran a different " <>
             "number of times (10 -> 500):\n" <> difference(few_statements, many_statements)

    assert length(few_statements) == @connected_queries,
           "the connected mount ran #{length(few_statements)} queries, " <>
             "pinned at #{@connected_queries}"
  end
end
