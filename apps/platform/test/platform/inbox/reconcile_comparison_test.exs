defmodule Platform.Inbox.ReconcileComparisonTest do
  @moduledoc """
  Task 01a2abe6 stage 4: `Platform.Inbox.reconcile_for_user/1` decides its
  `chat_mention` rows with one query instead of two per row. It runs in both
  mounts of every page, so the number of its queries must not grow with the
  person's inbox; and a dismissed live row is lost attention, so the proof is
  equality with the old result.

  THE REFERENCE is the reconcile as it was before this stage: one clause per
  row, the `chat_mention` clause asking `Platform.Chat.message_read_by_user?/2`
  (two queries) for each row. That function is gone from `lib` with this
  stage: without a caller it was a second definition of "read". The copy
  below is the only one left, and it stays, because it is the reference. The comparison runs the reference inside a rolled-back transaction,
  then the function, over the same rows, and asserts

    * the same set of dismissed rows, and
    * the same `{:inbox_item_dismissed, item}` broadcasts: the same items,
      each once.

  The fixture also states the set it expects, and the reference is checked
  against that first: two empty sets would otherwise agree.

  Every case in which "read" cannot be positively established keeps its row:
  the message is gone from the table, the person is not in the message's
  space, the read cursor is nil, the source is no message at all.
  `inbox_items.source_id` is a `uuid` column, so a malformed id cannot be
  stored; the nearest rows that can exist are a well-formed id that names no
  message and the all-zero id, and both are here.

  Rows are inserted from the schema and cursors are written directly:
  `Inbox.emit/1` pushes and `Chat.mark_space_read/2` dismisses read mentions on
  its own, and either would empty the fixture before the reconcile runs.

  NAMED MUTATIONS, each of which turns "the reconcile dismisses the same rows"
  red: `<` for `<=` at the cursor; a missing participant row treated as read;
  a nil cursor treated as read. For the query-count test: the per-row call put
  back.
  """
  use Platform.DataCase, async: true

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Chat.Thread
  alias Platform.Inbox
  alias Platform.Inbox.Item
  alias Platform.Repo
  alias Platform.Types.UUIDv7

  @repo_query [:platform, :repo, :query]

  # ── THE REFERENCE: the reconcile before task 01a2abe6 stage 4 ───────────
  #
  # Copied from `Platform.Inbox` (`reconcile_for_user/1`, every `row_stale?/1`
  # clause, `review_row_stale?/1`, `review_row_task_id/1`) and `Platform.Chat`
  # (`message_read_by_user?/2`, since deleted from `lib`) at 19ffb9771,
  # unchanged apart from module prefixes and one thing: the reference does
  # not rescue. A reference that
  # raised and returned `:ok` would agree with anything.
  # Do not "fix" it: it is what the new way has to equal.

  defp reference_reconcile_for_user(user_id) when is_binary(user_id) do
    Repo.all(from(i in Item, where: i.user_id == ^user_id and is_nil(i.dismissed_at)))
    |> Enum.each(fn item ->
      if reference_row_stale?(item), do: Inbox.mark_dismissed(item.id, user_id)
    end)

    :ok
  end

  defp reference_row_stale?(%Item{kind: "review_request_pending"} = item),
    do: reference_review_row_stale?(item)

  defp reference_row_stale?(%Item{kind: "chat_mention", source_type: "chat_message"} = item) do
    reference_message_read_by_user?(item.source_id, item.user_id)
  end

  defp reference_row_stale?(%Item{
         kind: "task_plan_review",
         source_type: "task",
         source_id: task_id
       }) do
    Platform.Tasks.task_exists?(task_id) and not Platform.Tasks.plan_pending_review?(task_id)
  end

  defp reference_row_stale?(%Item{
         kind: "meeting_starting",
         source_type: "meeting",
         source_id: meeting_id
       }) do
    Platform.Meetings.meeting_exists?(meeting_id) and
      not Platform.Meetings.meeting_live?(meeting_id)
  end

  defp reference_row_stale?(%Item{
         kind: "briefing",
         source_type: "briefing",
         source_id: briefing_id
       }) do
    Platform.Memory.Insights.Briefings.inbox_row_stale?(briefing_id)
  end

  defp reference_row_stale?(%Item{
         kind: "meeting_briefing",
         source_type: "meeting_briefing",
         source_id: briefing_id
       }) do
    Platform.Meetings.MeetingBriefings.inbox_row_stale?(briefing_id)
  end

  defp reference_row_stale?(%Item{
         kind: "ux_decision",
         source_type: "ux_finding",
         source_id: finding_id
       }) do
    Platform.Ux.Decisions.inbox_row_stale?(finding_id)
  end

  defp reference_row_stale?(%Item{}), do: false

  defp reference_review_row_stale?(item) do
    case reference_review_row_task_id(item) do
      task_id when is_binary(task_id) ->
        not Platform.Tasks.ReviewRequests.task_has_pending_reviews?(task_id)

      _ ->
        false
    end
  end

  defp reference_review_row_task_id(%Item{source_type: st, source_id: sid})
       when st in ["task", "task_review"],
       do: sid

  defp reference_review_row_task_id(%Item{source_type: "review_request", source_id: sid}),
    do: Platform.Tasks.ReviewRequests.task_id_for_request(sid)

  defp reference_review_row_task_id(_), do: nil

  defp reference_message_read_by_user?(message_id, user_id)
       when is_binary(message_id) and is_binary(user_id) do
    with {:ok, message_uuid} <- Platform.UUID.cast(message_id),
         {:ok, user_uuid} <- Platform.UUID.cast(user_id),
         space_id when is_binary(space_id) <-
           Repo.one(from(m in Message, where: m.id == ^message_uuid, select: m.space_id)),
         last_read when is_binary(last_read) <-
           Repo.one(
             from(p in Participant,
               where:
                 p.space_id == ^space_id and p.participant_id == ^user_uuid and
                   p.participant_type == "user",
               select: p.last_read_message_id
             )
           ) do
      message_uuid <= last_read
    else
      _ -> false
    end
  end

  defp reference_message_read_by_user?(_message_id, _user_id), do: false

  # ── Fixture helpers ──────────────────────────────────────────────────────

  defp u, do: System.unique_integer([:positive])

  defp user!(label) do
    n = u()

    Repo.insert!(%User{
      email: "inbox-cmp-#{label}-#{n}@example.com",
      name: "#{String.capitalize(label)} #{n}",
      oidc_sub: "oidc-inbox-cmp-#{label}-#{n}"
    })
  end

  defp space!(kind \\ "channel") do
    n = u()
    Repo.insert!(%Space{kind: kind, name: "#{kind} #{n}", slug: "inbox-cmp-#{kind}-#{n}"})
  end

  defp seat!(space, type, id, attrs \\ %{}) do
    Repo.insert!(
      struct(
        Participant,
        Map.merge(
          %{
            space_id: space.id,
            participant_type: type,
            participant_id: id,
            display_name: "seat #{u()}",
            joined_at: DateTime.utc_now()
          },
          attrs
        )
      )
    )
  end

  defp message_row(space_id, %{} = author, attrs) do
    Map.merge(
      %{
        id: UUIDv7.generate(),
        space_id: space_id,
        participant_id: author.id,
        content_type: "text",
        content: "message",
        structured_content: %{},
        metadata: %{},
        log_only: false,
        author_display_name: author.display_name,
        author_participant_type: author.participant_type,
        author_user_id: author.participant_id,
        author_agent_id: nil,
        inserted_at: DateTime.utc_now()
      },
      attrs
    )
  end

  # Inserts `count` messages and returns their ids, OLDEST FIRST BY ID. "Read"
  # compares ids, and two UUIDv7 ids of one millisecond are in random order,
  # so "the second message" always means the second smallest id here.
  defp post!(space, author, count, attrs \\ %{}) do
    rows = for _ <- 1..count, do: message_row(space.id, author, attrs)
    {^count, _} = Repo.insert_all(Message, rows)
    rows |> Enum.map(& &1.id) |> Enum.sort()
  end

  defp read_up_to!(%Participant{} = seat, message_id) do
    seat |> Ecto.Changeset.change(last_read_message_id: message_id) |> Repo.update!()
  end

  defp row!(user, kind, source_type, source_id) do
    Repo.insert!(%Item{
      user_id: user.id,
      kind: kind,
      source_type: source_type,
      source_id: source_id,
      title: "#{kind} #{u()}",
      body: "body",
      url: "/inbox"
    })
  end

  defp mention!(user, message_id), do: row!(user, "chat_mention", "chat_message", message_id)

  defp task_with_plan!(plan_status) do
    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Inbox cmp #{u()}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, task} = Platform.Tasks.create_task(%{project_id: project.id, title: "Reconciled"})

    {:ok, _plan} =
      %Platform.Tasks.Plan{}
      |> Platform.Tasks.Plan.changeset(%{task_id: task.id, version: 1, status: plan_status})
      |> Repo.insert()

    task
  end

  defp dismissed_ids(user) do
    from(i in Item, where: i.user_id == ^user.id and not is_nil(i.dismissed_at), select: i.id)
    |> Repo.all()
    |> MapSet.new()
  end

  # Everything that arrived on the person's inbox topic, as `{tag, id}`,
  # sorted: an item dismissed twice shows as two entries.
  defp drain_broadcasts(acc \\ []) do
    receive do
      {tag, %Item{id: id}} -> drain_broadcasts([{tag, id} | acc])
      {tag, other} when tag in [:inbox_changed] -> drain_broadcasts([{tag, other} | acc])
    after
      50 -> Enum.sort(acc)
    end
  end

  # The reference over the person's rows, undone afterwards: the rows it
  # dismissed and the broadcasts it sent.
  defp run_reference(user) do
    [] = drain_broadcasts()

    {:error, dismissed} =
      Repo.transaction(fn ->
        :ok = reference_reconcile_for_user(user.id)
        Repo.rollback(dismissed_ids(user))
      end)

    # The rollback really put every row back.
    assert MapSet.size(dismissed_ids(user)) == 0
    {dismissed, drain_broadcasts()}
  end

  defp run_new(user) do
    [] = drain_broadcasts()
    assert :ok = Inbox.reconcile_for_user(user.id)
    {dismissed_ids(user), drain_broadcasts()}
  end

  # One person whose rows cover every clause. Returns the person, the rows by
  # name, and the names the fixture expects to be dismissed.
  defp everything! do
    me = user!("me")
    other = user!("other")
    writer = user!("writer")

    # A space I read part of: two messages below the cursor, one on it, two
    # above it; a thread reply and a soft-deleted message below it.
    part = space!()
    part_me = seat!(part, "user", me.id)
    part_writer = seat!(part, "user", writer.id)
    [below, gone_below] = post!(part, part_writer, 2)
    thread = Repo.insert!(%Thread{space_id: part.id, parent_message_id: below})
    [reply_below] = post!(part, part_writer, 1, %{thread_id: thread.id})
    [soft_deleted_below] = post!(part, part_writer, 1, %{deleted_at: DateTime.utc_now()})
    Process.sleep(2)
    [at_cursor] = post!(part, part_writer, 1)
    Process.sleep(2)
    [above, above_too] = post!(part, part_writer, 2)
    read_up_to!(part_me, at_cursor)

    # A space I left: my participant row is gone, the message is still there,
    # and the other person in it has read everything.
    left = space!()
    left_me = seat!(left, "user", me.id)
    left_writer = seat!(left, "user", writer.id)
    left_other = seat!(left, "user", other.id)
    [in_left] = post!(left, left_writer, 1)
    read_up_to!(left_me, in_left)
    read_up_to!(left_other, in_left)
    {:ok, _} = Platform.Chat.remove_participant(left_me)

    # A space I never opened: no cursor.
    never = space!("group")
    _never_me = seat!(never, "user", me.id)
    never_writer = seat!(never, "user", writer.id)
    [in_never] = post!(never, never_writer, 1)

    # A space where the only row carrying my id is not a person's row.
    agent_typed = space!()
    agent_seat = seat!(agent_typed, "agent", me.id)
    agent_writer = seat!(agent_typed, "user", writer.id)
    [in_agent_typed] = post!(agent_typed, agent_writer, 1)
    read_up_to!(agent_seat, in_agent_typed)

    # A dm I read to the tip.
    dm = space!("dm")
    dm_me = seat!(dm, "user", me.id)
    dm_writer = seat!(dm, "user", writer.id)
    [dm_first, dm_tip] = post!(dm, dm_writer, 2)
    read_up_to!(dm_me, dm_tip)

    settled = task_with_plan!("approved")
    pending = task_with_plan!("pending_review")
    no_reviews = task_with_plan!("approved")

    rows = %{
      # chat mentions
      below: mention!(me, below),
      reply_below: mention!(me, reply_below),
      soft_deleted_below: mention!(me, soft_deleted_below),
      at_cursor: mention!(me, at_cursor),
      above: mention!(me, above),
      above_too: mention!(me, above_too),
      gone_from_table: mention!(me, gone_below),
      left_space: mention!(me, in_left),
      never_opened: mention!(me, in_never),
      agent_typed_seat: mention!(me, in_agent_typed),
      dm_first: mention!(me, dm_first),
      dm_tip: mention!(me, dm_tip),
      no_such_message: mention!(me, Ecto.UUID.generate()),
      zero_id: mention!(me, "00000000-0000-0000-0000-000000000000"),
      # a read message under a source type or a kind the mention clause does
      # not own
      mention_other_source_type: row!(me, "chat_mention", "task", below),
      other_kind_on_read_message: row!(me, "meeting_invited", "chat_message", below),
      # every other kind
      plan_settled: row!(me, "task_plan_review", "task", settled.id),
      plan_pending: row!(me, "task_plan_review", "task", pending.id),
      plan_no_task: row!(me, "task_plan_review", "task", Ecto.UUID.generate()),
      review_none_pending: row!(me, "review_request_pending", "task_review", no_reviews.id),
      review_request_gone:
        row!(me, "review_request_pending", "review_request", UUIDv7.generate()),
      meeting_no_row: row!(me, "meeting_starting", "meeting", Ecto.UUID.generate()),
      meeting_invited: row!(me, "meeting_invited", "meeting", Ecto.UUID.generate()),
      meeting_cancelled: row!(me, "meeting_cancelled", "meeting", Ecto.UUID.generate()),
      sponsor: row!(me, "task_sponsor_assigned", "task", settled.id),
      lifecycle: row!(me, "lifecycle_step_failed", "task", settled.id),
      briefing_no_row: row!(me, "briefing", "briefing", Ecto.UUID.generate()),
      meeting_briefing_no_row:
        row!(me, "meeting_briefing", "meeting_briefing", Ecto.UUID.generate()),
      ux_no_row: row!(me, "ux_decision", "ux_finding", Ecto.UUID.generate()),
      mailbox: row!(me, "mailbox_reassigned", "mail_account", Ecto.UUID.generate()),
      mail_priority: row!(me, "mail_priority", "mail_triage_item", Ecto.UUID.generate()),
      content_report: row!(me, "content_report", "content_report", Ecto.UUID.generate()),
      update_held: row!(me, "update_held", "update_hold", Ecto.UUID.generate()),
      sign_in: row!(me, "agent_sign_in_expired", "agent_sign_in", Ecto.UUID.generate()),
      parked: row!(me, "meeting_completion_parked", "meeting", Ecto.UUID.generate())
    }

    # Hard-delete one message that sat below the cursor: its row can no longer
    # be shown to be read.
    {1, _} = Repo.delete_all(from(m in Message, where: m.id == ^gone_below))

    # Somebody else's mention of a message I have read and they have not.
    part_other = seat!(part, "user", other.id)
    others_row = mention!(other, below)
    assert is_nil(part_other.last_read_message_id)

    expected = [
      :below,
      :reply_below,
      :soft_deleted_below,
      :at_cursor,
      :dm_first,
      :dm_tip,
      :plan_settled,
      :review_none_pending
    ]

    %{me: me, other: other, rows: rows, others_row: others_row, expected: expected}
  end

  defp ids(rows, names), do: MapSet.new(names, &Map.fetch!(rows, &1).id)

  defp names(rows, id_set) do
    for {name, row} <- rows, MapSet.member?(id_set, row.id), into: MapSet.new(), do: name
  end

  # ── Comparison ───────────────────────────────────────────────────────────

  describe "old way against new" do
    test "the reconcile dismisses the same rows and sends the same broadcasts" do
      %{me: me, other: other, rows: rows, others_row: others_row, expected: expected} =
        everything!()

      :ok = Inbox.subscribe(me.id)
      :ok = Inbox.subscribe(other.id)

      {reference_dismissed, reference_broadcasts} = run_reference(me)

      # The reference does what the fixture says, so the comparison below is
      # not one of two empty sets.
      assert names(rows, reference_dismissed) == MapSet.new(expected)
      assert reference_dismissed == ids(rows, expected)

      {new_dismissed, new_broadcasts} = run_new(me)

      assert names(rows, new_dismissed) == names(rows, reference_dismissed)
      assert new_dismissed == reference_dismissed

      # The same items, each once: one `{:inbox_item_dismissed, item}` per
      # dismissed row and nothing else on the topic.
      assert new_broadcasts == reference_broadcasts

      assert new_broadcasts ==
               expected
               |> Enum.map(&{:inbox_item_dismissed, Map.fetch!(rows, &1).id})
               |> Enum.sort()

      # Another person's row is not mine to decide.
      assert is_nil(Repo.get!(Item, others_row.id).dismissed_at)
    end

    test "every row whose message cannot be shown to be read is kept" do
      %{me: me, rows: rows} = everything!()

      {dismissed, _} = run_new(me)
      kept = names(rows, MapSet.new(Map.values(rows), & &1.id) |> MapSet.difference(dismissed))

      for name <- [
            :above,
            :above_too,
            :gone_from_table,
            :left_space,
            :never_opened,
            :agent_typed_seat,
            :no_such_message,
            :zero_id,
            :mention_other_source_type,
            :other_kind_on_read_message
          ] do
        assert MapSet.member?(kept, name), "#{name} was dismissed"
      end
    end

    test "a row whose source is no message does not stop the others" do
      me = user!("bad-row")
      writer = user!("bad-row-writer")
      space = space!()
      seat = seat!(space, "user", me.id)
      writer_seat = seat!(space, "user", writer.id)
      [first, second, third] = post!(space, writer_seat, 3)
      read_up_to!(seat, third)

      good_before = mention!(me, first)
      bad = mention!(me, Ecto.UUID.generate())
      zero = mention!(me, "00000000-0000-0000-0000-000000000000")
      all_f = mention!(me, "ffffffff-ffff-ffff-ffff-ffffffffffff")
      good_after = mention!(me, second)

      {reference_dismissed, _} = run_reference(me)
      {new_dismissed, _} = run_new(me)

      assert new_dismissed == MapSet.new([good_before.id, good_after.id])
      assert new_dismissed == reference_dismissed
      refute MapSet.member?(new_dismissed, bad.id)
      refute MapSet.member?(new_dismissed, zero.id)
      refute MapSet.member?(new_dismissed, all_f.id)
    end

    # The cases `message_read_by_user?/2` had tests for, before it was
    # deleted, on the rule that replaced it: read, unread, no read position,
    # not in the space, message gone.
    test "read and unread around the cursor, no cursor, no seat, no message" do
      me = user!("cases")
      writer = user!("cases-writer")

      space = space!()
      seat = seat!(space, "user", me.id)
      writer_seat = seat!(space, "user", writer.id)
      [earlier] = post!(space, writer_seat, 1)
      Process.sleep(2)
      [later] = post!(space, writer_seat, 1)
      assert earlier < later
      read_up_to!(seat, earlier)

      unopened = space!()
      _no_cursor = seat!(unopened, "user", me.id)
      unopened_writer = seat!(unopened, "user", writer.id)
      [in_unopened] = post!(unopened, unopened_writer, 1)

      elsewhere = space!()
      elsewhere_writer = seat!(elsewhere, "user", writer.id)
      [in_elsewhere] = post!(elsewhere, elsewhere_writer, 1)

      read = mention!(me, earlier)
      unread = mention!(me, later)
      no_cursor = mention!(me, in_unopened)
      no_seat = mention!(me, in_elsewhere)
      no_message = mention!(me, Ecto.UUID.generate())

      {reference_dismissed, _} = run_reference(me)
      {dismissed, _} = run_new(me)

      assert dismissed == MapSet.new([read.id])
      assert dismissed == reference_dismissed

      for row <- [unread, no_cursor, no_seat, no_message] do
        refute MapSet.member?(dismissed, row.id)
      end
    end

    test "an id that is no uuid, or no id at all, answers :ok and touches nothing" do
      %{me: me} = everything!()

      assert :ok = Inbox.reconcile_for_user("not-a-uuid")
      assert :ok = Inbox.reconcile_for_user(nil)
      assert MapSet.size(dismissed_ids(me)) == 0
    end

    test "a second run dismisses nothing and sends nothing" do
      %{me: me} = everything!()
      :ok = Inbox.subscribe(me.id)

      {first, _} = run_new(me)
      {second, broadcasts} = run_new(me)

      assert second == first
      assert broadcasts == []
    end
  end

  # ── Query count ──────────────────────────────────────────────────────────

  @doc false
  # Runs in the EMITTING process and must never raise (`:telemetry` detaches
  # a raising handler for the whole VM). Only this test's own queries are
  # forwarded.
  def forward(_event, _measurements, _metadata, %{test_pid: test_pid, tag: tag}) do
    try do
      if self() == test_pid, do: send(test_pid, {tag, :query})
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  # The number of Repo queries this process runs inside `fun`.
  defp count_queries(fun) do
    tag = make_ref()
    id = "inbox-cmp-#{inspect(self())}-#{u()}"
    :ok = :telemetry.attach(id, @repo_query, &__MODULE__.forward/4, %{test_pid: self(), tag: tag})

    try do
      result = fun.()
      {result, drain(tag, 0)}
    after
      :telemetry.detach(id)
    end
  end

  defp drain(tag, n) do
    receive do
      {^tag, :query} -> drain(tag, n + 1)
    after
      0 -> n
    end
  end

  # A person with `count` live chat-mention rows, none of them read: `spaces`
  # channels, each read up to its first message, the mentions spread over the
  # messages above that cursor. Returns the person and their seats.
  defp person_with_mentions!(count, spaces) do
    person = user!("rows#{count}")
    writer = user!("rows-writer#{count}")
    now = DateTime.utc_now()
    per_space = div(count, spaces)
    ^count = per_space * spaces

    space_rows =
      for i <- 1..spaces do
        %{
          id: UUIDv7.generate(),
          kind: "channel",
          name: "Inbox budget #{i}",
          slug: "inbox-budget-#{u()}",
          metadata: %{},
          inserted_at: now,
          updated_at: now
        }
      end

    {^spaces, _} = Repo.insert_all(Space, space_rows)

    seat = fn space, user ->
      %{
        id: UUIDv7.generate(),
        space_id: space.id,
        participant_type: "user",
        participant_id: user.id,
        role: "member",
        display_name: user.name,
        attention_mode: "mention",
        attention_config: %{},
        silenced: false,
        joined_at: now
      }
    end

    readers = Enum.map(space_rows, &seat.(&1, person))
    writers = Enum.map(space_rows, &seat.(&1, writer))
    {_, _} = Repo.insert_all(Participant, readers ++ writers)

    firsts = for {space, w} <- Enum.zip(space_rows, writers), do: message_row(space.id, w, %{})
    {^spaces, _} = Repo.insert_all(Message, firsts)
    Process.sleep(2)

    mentioned =
      for {space, w} <- Enum.zip(space_rows, writers), _ <- 1..per_space do
        message_row(space.id, w, %{})
      end

    {^count, _} = Repo.insert_all(Message, mentioned)

    for {reader, first} <- Enum.zip(readers, firsts) do
      {1, _} =
        Repo.update_all(from(p in Participant, where: p.id == ^reader.id),
          set: [last_read_message_id: first.id]
        )
    end

    items =
      for m <- mentioned do
        %{
          id: UUIDv7.generate(),
          user_id: person.id,
          kind: "chat_mention",
          source_type: "chat_message",
          source_id: m.id,
          title: "You were mentioned",
          body: "body",
          url: "/chat",
          inserted_at: now
        }
      end

    {^count, _} = Repo.insert_all(Item, items)

    tips =
      mentioned
      |> Enum.group_by(& &1.space_id, & &1.id)
      |> Map.new(fn {space_id, ids} -> {space_id, Enum.max(ids)} end)

    %{person: person, readers: readers, tips: tips, per_space: per_space}
  end

  defp live_count(user) do
    Repo.aggregate(
      from(i in Item, where: i.user_id == ^user.id and is_nil(i.dismissed_at)),
      :count
    )
  end

  describe "query count" do
    test "5 and 300 chat-mention rows run the same number of queries when nothing is stale: two" do
      %{person: few} = person_with_mentions!(5, 5)
      %{person: many} = person_with_mentions!(300, 30)

      {:ok, few_queries} = count_queries(fn -> Inbox.reconcile_for_user(few.id) end)
      {:ok, many_queries} = count_queries(fn -> Inbox.reconcile_for_user(many.id) end)

      # Nothing was stale, and every row was really there to be looked at.
      assert live_count(few) == 5
      assert live_count(many) == 300

      assert many_queries == few_queries,
             "the number of queries grew with the number of inbox rows: " <>
               "#{few_queries} for 5 rows, #{many_queries} for 300"

      # The person's live rows, then the read mentions among them.
      assert few_queries == 2
    end

    test "the counter sees the old way's queries (it can fail)" do
      %{person: person} = person_with_mentions!(5, 5)

      {:ok, queries} = count_queries(fn -> reference_reconcile_for_user(person.id) end)

      # The person's live rows, then the message and the cursor for each row.
      assert queries == 11
    end

    test "what the count still depends on: two queries for each row it dismisses" do
      %{person: person, readers: readers, tips: tips, per_space: per_space} =
        person_with_mentions!(300, 30)

      # Read three of the thirty spaces to the tip, behind the inbox's back.
      stale_spaces = Enum.take(readers, 3)

      for reader <- stale_spaces do
        {1, _} =
          Repo.update_all(from(p in Participant, where: p.id == ^reader.id),
            set: [last_read_message_id: Map.fetch!(tips, reader.space_id)]
          )
      end

      stale = 3 * per_space

      {:ok, queries} = count_queries(fn -> Inbox.reconcile_for_user(person.id) end)

      assert live_count(person) == 300 - stale
      # `mark_dismissed/2` is one owned-row lookup and one update, per row, so
      # that each row's own broadcast goes out.
      assert queries == 2 + 2 * stale
    end

    test "a person without a chat-mention row pays one query, as before" do
      person = user!("no-mentions")
      row!(person, "task_sponsor_assigned", "task", Ecto.UUID.generate())
      row!(person, "meeting_invited", "meeting", Ecto.UUID.generate())

      {:ok, queries} = count_queries(fn -> Inbox.reconcile_for_user(person.id) end)

      assert queries == 1
      assert live_count(person) == 2
    end
  end
end
