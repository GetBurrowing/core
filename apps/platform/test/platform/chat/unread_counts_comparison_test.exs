defmodule Platform.Chat.UnreadCountsComparisonTest do
  @moduledoc """
  Task 01a2abe6 stage 2: `Platform.Chat.unread_counts_for_user/1` counts with
  one query. A wrong unread count is worse than a slow one, so the proof is
  equality with the old result.

  THE REFERENCE is the per-space implementation the function had before this
  stage (one participant query, then one count query per space), kept here as
  private functions and nowhere in `lib`. Every comparison asserts the new
  map `==` the reference map over one person's spaces, which between them
  cover every clause of the count:

    * rows: the person's own `participant_type: "user"` rows, every kind a
      person reaches (archived spaces and spaces set to Off included), no
      hidden kind;
    * per space: top-level, not deleted, not the person's own, newer than the
      read cursor;
    * never opened (no cursor): capped at 10, AFTER every filter;
    * minus blocked users, muted agents and reported messages;
    * a space with nothing unread is absent from the map.

  The fixture also states the number it expects for each space, and the
  reference is checked against those numbers first: a comparison of two
  empty maps would otherwise pass.

  Messages are inserted from the schema (with the author snapshot
  `Chat.post_message/1` stamps) and not posted, so that no router, push or
  inbox work runs; the posted path is covered by
  `test/platform/chat/moderation_test.exs` and `member_space_ids_test.exs`.

  NAMED MUTATIONS of the query in `unread_counts_for_user/1`, each of which
  turns "the one query returns the reference map" red: drop the cap; apply
  the cap before the moderation filter; drop the thread filter; drop the
  own-message filter; drop the moderation filter; count hidden kinds. For
  the query-count test: the per-space loop put back.
  """
  use Platform.DataCase, async: true

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Message
  alias Platform.Chat.Moderation
  alias Platform.Chat.Moderation.ContentReport
  alias Platform.Chat.Moderation.UserBlock
  alias Platform.Chat.Participant
  alias Platform.Chat.PeopleVisible
  alias Platform.Chat.Space
  alias Platform.Chat.Thread
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.ChatPin
  alias Platform.Tasks.ChatPins
  alias Platform.Tasks.Task, as: TaskRow
  alias Platform.Types.UUIDv7

  @repo_query [:platform, :repo, :query]

  # ── THE REFERENCE: the implementation before task 01a2abe6 stage 2 ──────
  #
  # Copied from `Platform.Chat` at e4ccb2bc5 (`unread_counts_for_user/1` and
  # both clauses of `count_unread/4`), unchanged apart from module prefixes.
  # Do not "fix" it: it is what the new query has to equal.

  defp reference_unread_counts(user_id) do
    from(p in Participant,
      join: s in Space,
      as: :space,
      on: s.id == p.space_id,
      where: p.participant_id == ^user_id and p.participant_type == "user",
      select: {p.space_id, p.last_read_message_id, p.id}
    )
    |> PeopleVisible.scope(kinds: PeopleVisible.reachable_kinds(), marker: false)
    |> Repo.all()
    |> Enum.map(fn {space_id, last_read_id, participant_pk} ->
      {space_id, reference_count_unread(space_id, last_read_id, participant_pk, user_id)}
    end)
    |> Enum.filter(fn {_, count} -> count > 0 end)
    |> Map.new()
  end

  defp reference_count_unread(space_id, nil, participant_pk, user_id) do
    from(m in Message,
      where:
        m.space_id == ^space_id and is_nil(m.thread_id) and is_nil(m.deleted_at) and
          m.participant_id != ^participant_pk,
      select: count(m.id)
    )
    |> Moderation.exclude_hidden(user_id)
    |> Repo.one()
    |> min(10)
  end

  defp reference_count_unread(space_id, last_read_id, participant_pk, user_id) do
    from(m in Message,
      where:
        m.space_id == ^space_id and m.id > ^last_read_id and is_nil(m.thread_id) and
          is_nil(m.deleted_at) and m.participant_id != ^participant_pk,
      select: count(m.id)
    )
    |> Moderation.exclude_hidden(user_id)
    |> Repo.one()
  end

  # ── Fixture helpers ──────────────────────────────────────────────────────

  defp u, do: System.unique_integer([:positive])

  defp user!(label) do
    n = u()

    Repo.insert!(%User{
      email: "unread-cmp-#{label}-#{n}@example.com",
      name: "#{String.capitalize(label)} #{n}",
      oidc_sub: "oidc-unread-cmp-#{label}-#{n}"
    })
  end

  defp agent!(label) do
    Repo.insert!(%Agent{slug: "unread-cmp-#{label}-#{u()}", name: label, status: "active"})
  end

  defp space!(kind, attrs \\ %{}) do
    n = u()

    Repo.insert!(
      struct(
        Space,
        Map.merge(%{kind: kind, name: "#{kind} #{n}", slug: "unread-cmp-#{kind}-#{n}"}, attrs)
      )
    )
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

  # One message row with the author snapshot `Chat.post_message/1` stamps
  # (`author_snapshot_for/1`): the user id for a person, the agent id for an
  # agent. `attrs` can override anything, a system row's nil authors included.
  defp message_row(space, %Participant{} = author, attrs) do
    Map.merge(
      %{
        id: UUIDv7.generate(),
        space_id: space.id,
        participant_id: author.id,
        content_type: "text",
        content: "message",
        structured_content: %{},
        metadata: %{},
        log_only: false,
        author_display_name: author.display_name,
        author_participant_type: author.participant_type,
        author_user_id: if(author.participant_type == "user", do: author.participant_id),
        author_agent_id: if(author.participant_type == "agent", do: author.participant_id),
        inserted_at: DateTime.utc_now()
      },
      attrs
    )
  end

  # Inserts `count` messages and returns their ids, OLDEST FIRST BY ID. The
  # count compares ids, and two UUIDv7 ids of one millisecond are in random
  # order, so "the third message" always means the third smallest id here.
  defp post!(space, author, count, attrs \\ %{}) do
    rows = for _ <- 1..count, do: message_row(space, author, attrs)
    {^count, _} = Repo.insert_all(Message, rows)
    rows |> Enum.map(& &1.id) |> Enum.sort()
  end

  # Later ids than every id generated so far.
  defp tick!, do: Process.sleep(2)

  defp read_up_to!(%Participant{} = seat, message_id) do
    seat |> Ecto.Changeset.change(last_read_message_id: message_id) |> Repo.update!()
  end

  defp replies!(space, parent_id, author, count) do
    thread = Repo.insert!(%Thread{space_id: space.id, parent_message_id: parent_id})
    post!(space, author, count, %{thread_id: thread.id})
  end

  defp soft_delete!(ids) do
    {n, _} =
      Repo.update_all(from(m in Message, where: m.id in ^ids),
        set: [deleted_at: DateTime.utc_now()]
      )

    ^n = length(ids)
    :ok
  end

  defp archive!(space) do
    space |> Ecto.Changeset.change(archived_at: DateTime.utc_now()) |> Repo.update!()
  end

  defp block_user!(blocker, blocked) do
    Repo.insert!(%UserBlock{blocker_user_id: blocker.id, blocked_user_id: blocked.id})
  end

  defp mute_agent!(blocker, agent) do
    Repo.insert!(%UserBlock{blocker_user_id: blocker.id, blocked_agent_id: agent.id})
  end

  defp report!(reporter, message_id, space) do
    Repo.insert!(%ContentReport{
      reporter_user_id: reporter.id,
      message_id: message_id,
      space_id: space.id,
      reason: "spam"
    })
  end

  # A task conversation: an execution space carrying its task's id. Built
  # from the schemas, as `member_space_ids_test.exs` does, so no sponsor
  # inbox row or push is written.
  defp task_space!(project, attrs \\ %{}) do
    task =
      %TaskRow{}
      |> TaskRow.changeset(%{project_id: project.id, title: "Unread cmp task #{u()}"})
      |> Repo.insert!()

    {task, space!("execution", Map.merge(%{metadata: %{"task_id" => task.id}}, attrs))}
  end

  defp pin!(task, user) do
    %ChatPin{}
    |> ChatPin.changeset(%{
      task_id: task.id,
      participant_kind: "user",
      participant_id: user.email,
      pinned_by: user.email
    })
    |> Repo.insert!()
  end

  # ── The person and their spaces ──────────────────────────────────────────
  #
  # `viewer` reads. `other` writes ordinary messages, `blocked` is a person
  # the viewer blocked, `muted` an agent the viewer muted, `helper` an agent
  # they did not. Each case returns `{label, space, expected}`; `expected` is
  # the number the stage text gives for that space (0 = absent from the map).
  defp world! do
    viewer = user!("viewer")
    other = user!("other")
    blocked = user!("blocked")
    muted = agent!("muted")
    helper = agent!("helper")

    block_user!(viewer, blocked)
    mute_agent!(viewer, muted)
    # Somebody else's block and report must not change the viewer's numbers.
    block_user!(other, viewer)

    {:ok, project} = Tasks.create_project(%{name: "Unread cmp project #{u()}"})

    ctx = %{
      viewer: viewer,
      other: other,
      blocked: blocked,
      muted: muted,
      helper: helper,
      project: project
    }

    cases =
      Enum.flat_map(
        [
          &never_opened_cases/1,
          &cursor_cases/1,
          &thread_and_own_cases/1,
          &deleted_cases/1,
          &moderation_cases/1,
          &kind_cases/1,
          &membership_cases/1
        ],
        & &1.(ctx)
      )

    Map.put(ctx, :cases, cases)
  end

  # A space of `kind` with the viewer and `other` seated. Returns the space
  # and the seats by name.
  defp room!(ctx, kind \\ "channel", attrs \\ %{}, viewer_attrs \\ %{}) do
    space = space!(kind, attrs)

    {space,
     %{
       viewer: seat!(space, "user", ctx.viewer.id, viewer_attrs),
       other: seat!(space, "user", ctx.other.id)
     }}
  end

  defp never_opened_cases(ctx) do
    for {label, count, expected} <- [
          {"never opened, 3 messages", 3, 3},
          {"never opened, 10 messages", 10, 10},
          {"never opened, 11 messages", 11, 10},
          {"never opened, 25 messages", 25, 10}
        ] do
      {space, seats} = room!(ctx)
      post!(space, seats.other, count)
      {label, space, expected}
    end ++
      [
        (fn ->
           {space, _seats} = room!(ctx)
           {"never opened, no messages", space, 0}
         end).()
      ]
  end

  defp cursor_cases(ctx) do
    # Read to the tip.
    {tip, tip_seats} = room!(ctx)
    tip_ids = post!(tip, tip_seats.other, 7)
    read_up_to!(tip_seats.viewer, List.last(tip_ids))

    # Part read: cursor on the third of seven.
    {part, part_seats} = room!(ctx)
    part_ids = post!(part, part_seats.other, 7)
    read_up_to!(part_seats.viewer, Enum.at(part_ids, 2))

    # A cursor does NOT cap: 14 unread behind a cursor is 14, not 10.
    {many, many_seats} = room!(ctx)
    [first | _] = post!(many, many_seats.other, 15)
    read_up_to!(many_seats.viewer, first)

    # A cursor that names no message of this space (older than all of them).
    {stray, stray_seats} = room!(ctx)
    post!(stray, stray_seats.other, 12)
    read_up_to!(stray_seats.viewer, "00000000-0000-7000-8000-000000000001")

    # A cursor pointing at a message that was deleted afterwards: the three
    # after it still count, the two before it and the deleted one do not.
    {gone, gone_seats} = room!(ctx)
    gone_ids = post!(gone, gone_seats.other, 6)
    cursor = Enum.at(gone_ids, 2)
    read_up_to!(gone_seats.viewer, cursor)
    soft_delete!([cursor])

    # Read to the tip, then messages arrive.
    {later, later_seats} = room!(ctx)
    later_ids = post!(later, later_seats.other, 4)
    read_up_to!(later_seats.viewer, List.last(later_ids))
    tick!()
    post!(later, later_seats.other, 2)

    [
      {"read to the tip", tip, 0},
      {"part read, 4 of 7 unread", part, 4},
      {"cursor, 14 unread: not capped", many, 14},
      {"cursor older than every message: all 12, not capped", stray, 12},
      {"cursor on a deleted message", gone, 3},
      {"read to the tip, then 2 arrive", later, 2}
    ]
  end

  defp thread_and_own_cases(ctx) do
    # Only thread replies are new: the parent is the viewer's own.
    {replies, r_seats} = room!(ctx)
    [parent] = post!(replies, r_seats.viewer, 1)
    replies!(replies, parent, r_seats.other, 5)

    # Thread replies after a cursor, and one top-level message.
    {mixed, m_seats} = room!(ctx)
    [m_parent] = post!(mixed, m_seats.other, 1)
    read_up_to!(m_seats.viewer, m_parent)
    tick!()
    replies!(mixed, m_parent, m_seats.other, 6)
    post!(mixed, m_seats.other, 1)

    # Only the viewer's own messages.
    {own, own_seats} = room!(ctx)
    post!(own, own_seats.viewer, 5)

    # Own and others mixed.
    {both, both_seats} = room!(ctx)
    post!(both, both_seats.viewer, 4)
    post!(both, both_seats.other, 2)

    # THE CAP COMES AFTER THE OWN-MESSAGE FILTER: 12 countable messages sit
    # between two runs of 15 of the viewer's own, so ten rows taken from
    # either end before the filter would all be the viewer's.
    {own_cap, oc_seats} = room!(ctx)
    post!(own_cap, oc_seats.viewer, 15)
    tick!()
    post!(own_cap, oc_seats.other, 12)
    tick!()
    post!(own_cap, oc_seats.viewer, 15)

    # The same for thread replies: 15 replies, 4 top-level, 15 replies.
    {reply_cap, rc_seats} = room!(ctx)
    [rc_parent] = post!(reply_cap, rc_seats.viewer, 1)
    replies!(reply_cap, rc_parent, rc_seats.other, 15)
    tick!()
    post!(reply_cap, rc_seats.other, 4)
    tick!()
    [rc_parent2] = post!(reply_cap, rc_seats.viewer, 1)
    replies!(reply_cap, rc_parent2, rc_seats.other, 15)

    [
      {"never opened, thread replies only", replies, 0},
      {"cursor, 6 thread replies and 1 top-level after it", mixed, 1},
      {"never opened, own messages only", own, 0},
      {"never opened, 4 own and 2 from another", both, 2},
      {"never opened, 12 countable between 30 own: cap after the own filter", own_cap, 10},
      {"never opened, 4 top-level among 30 thread replies", reply_cap, 4}
    ]
  end

  defp deleted_cases(ctx) do
    {del, del_seats} = room!(ctx)
    del_ids = post!(del, del_seats.other, 5)
    soft_delete!(Enum.take(del_ids, 2))

    {del_cursor, dc_seats} = room!(ctx)
    dc_ids = post!(del_cursor, dc_seats.other, 8)
    read_up_to!(dc_seats.viewer, Enum.at(dc_ids, 1))
    soft_delete!([Enum.at(dc_ids, 4), Enum.at(dc_ids, 7)])

    {all_del, ad_seats} = room!(ctx)
    soft_delete!(post!(all_del, ad_seats.other, 3))

    # The cap comes after the deleted filter.
    {del_cap, dcap_seats} = room!(ctx)
    soft_delete!(post!(del_cap, dcap_seats.other, 15))
    tick!()
    post!(del_cap, dcap_seats.other, 6)
    tick!()
    soft_delete!(post!(del_cap, dcap_seats.other, 15))

    [
      {"never opened, 5 messages of which 2 deleted", del, 3},
      {"cursor, 6 after it of which 2 deleted", del_cursor, 4},
      {"never opened, every message deleted", all_del, 0},
      {"never opened, 6 live among 30 deleted", del_cap, 6}
    ]
  end

  defp moderation_cases(ctx) do
    # A blocked person's messages, never opened and behind a cursor.
    {blk, blk_seats} = room!(ctx)
    blk_blocked = seat!(blk, "user", ctx.blocked.id)
    post!(blk, blk_blocked, 4)
    post!(blk, blk_seats.other, 1)

    {blk_cursor, bc_seats} = room!(ctx)
    bc_blocked = seat!(blk_cursor, "user", ctx.blocked.id)
    [bc_first] = post!(blk_cursor, bc_seats.other, 1)
    read_up_to!(bc_seats.viewer, bc_first)
    tick!()
    post!(blk_cursor, bc_blocked, 3)
    post!(blk_cursor, bc_seats.other, 2)

    {blk_only, bo_seats} = room!(ctx)
    post!(blk_only, seat!(blk_only, "user", ctx.blocked.id), 3)
    _ = bo_seats

    # THE CAP COMES AFTER THE MODERATION FILTER: 3 countable messages between
    # two runs of 15 from the blocked person. Ten rows taken before the
    # filter, from either end of the space, are all hidden ones.
    {blk_cap, bcap_seats} = room!(ctx)
    bcap_blocked = seat!(blk_cap, "user", ctx.blocked.id)
    post!(blk_cap, bcap_blocked, 15)
    tick!()
    post!(blk_cap, bcap_seats.other, 3)
    tick!()
    post!(blk_cap, bcap_blocked, 15)

    # A muted agent's messages; an agent that is not muted still counts.
    {agents, ag_seats} = room!(ctx)
    post!(agents, seat!(agents, "agent", ctx.muted.id), 3)
    post!(agents, seat!(agents, "agent", ctx.helper.id), 2)
    post!(agents, ag_seats.other, 1)

    # A message the viewer reported, never opened and behind a cursor.
    {rep, rep_seats} = room!(ctx)
    [_, reported, _] = post!(rep, rep_seats.other, 3)
    report!(ctx.viewer, reported, rep)

    {rep_cursor, rpc_seats} = room!(ctx)
    [rc_first, _, rc_reported, _] = post!(rep_cursor, rpc_seats.other, 4)
    read_up_to!(rpc_seats.viewer, rc_first)
    report!(ctx.viewer, rc_reported, rep_cursor)

    # A message somebody ELSE reported still counts for the viewer.
    {rep_other, ro_seats} = room!(ctx)
    ro_helper = seat!(rep_other, "agent", ctx.helper.id)
    [ro_msg] = post!(rep_other, ro_helper, 1)
    report!(ctx.other, ro_msg, rep_other)
    _ = ro_seats

    # A row with no author snapshot at all (a system notice).
    {system_rows, sys_seats} = room!(ctx)
    post!(system_rows, sys_seats.other, 2, %{author_user_id: nil, author_participant_type: nil})

    [
      {"never opened, 4 from a blocked person and 1 other", blk, 1},
      {"cursor, 3 from a blocked person and 2 others after it", blk_cursor, 2},
      {"never opened, only a blocked person's messages", blk_only, 0},
      {"never opened, 3 countable among 30 blocked: cap after moderation", blk_cap, 3},
      {"never opened, 3 muted agent, 2 other agent, 1 person", agents, 3},
      {"never opened, 3 messages of which 1 reported", rep, 2},
      {"cursor, 3 after it of which 1 reported", rep_cursor, 2},
      {"never opened, a message somebody else reported", rep_other, 1},
      {"never opened, 2 rows without an author snapshot", system_rows, 2}
    ]
  end

  defp kind_cases(ctx) do
    by_kind =
      for {kind, attrs, count} <- [
            {"dm", %{}, 2},
            {"group", %{}, 4},
            {"meeting", %{}, 5},
            {"guest_meeting", %{}, 1},
            {"system", %{}, 2}
          ] do
        {space, seats} = room!(ctx, kind, attrs)
        post!(space, seats.other, count)
        {"never opened #{kind}, #{count} messages", space, count}
      end

    # A group behind a cursor.
    {group, g_seats} = room!(ctx, "group")
    g_ids = post!(group, g_seats.other, 5)
    read_up_to!(g_seats.viewer, Enum.at(g_ids, 1))

    # A task conversation that is not pinned, behind a cursor.
    {_task, exec} = task_space!(ctx.project)
    exec_viewer = seat!(exec, "user", ctx.viewer.id)
    exec_other = seat!(exec, "user", ctx.other.id)
    exec_ids = post!(exec, exec_other, 9)
    read_up_to!(exec_viewer, Enum.at(exec_ids, 3))

    # A PINNED task conversation, never opened, more than the cap.
    {pinned_task, pinned} = task_space!(ctx.project)
    pin!(pinned_task, ctx.viewer)
    seat!(pinned, "user", ctx.viewer.id)
    post!(pinned, seat!(pinned, "user", ctx.other.id), 12)

    # Archived spaces ARE counted.
    {archived, arch_seats} = room!(ctx)
    post!(archived, arch_seats.other, 3)
    archive!(archived)

    {_arch_task, archived_exec} = task_space!(ctx.project)
    seat!(archived_exec, "user", ctx.viewer.id)
    post!(archived_exec, seat!(archived_exec, "user", ctx.other.id), 2)
    archive!(archived_exec)

    # Notifications off does not change the count.
    {off, off_seats} = room!(ctx, "channel", %{}, %{attention_mode: "off"})
    post!(off, off_seats.other, 5)

    # A space another surface owns (a `surface` marker) is still counted
    # here; only the rail badge leaves it out.
    {marked, marked_seats} = room!(ctx, "channel", %{metadata: %{"surface" => "mail"}})
    post!(marked, marked_seats.other, 2)

    # A HIDDEN kind: a plugin's background space is never counted.
    {:ok, background} =
      Platform.Plugins.Spaces.get_or_create("unread_cmp", "doc-#{u()}", name: "Background")

    seat!(background, "user", ctx.viewer.id)
    post!(background, seat!(background, "user", ctx.other.id), 4)

    by_kind ++
      [
        {"group behind a cursor, 3 unread", group, 3},
        {"unpinned task conversation behind a cursor, 5 unread", exec, 5},
        {"pinned task conversation, never opened, 12 messages", pinned, 10},
        {"archived channel, 3 unread", archived, 3},
        {"archived task conversation, 2 unread", archived_exec, 2},
        {"notifications off, 5 unread", off, 5},
        {"a space another surface owns, 2 unread", marked, 2},
        {"a hidden kind (background), 4 messages", background, 0}
      ]
  end

  defp membership_cases(ctx) do
    # A space the viewer is not in.
    not_in = space!("channel")
    post!(not_in, seat!(not_in, "user", ctx.other.id), 3)

    # The only row carrying the viewer's id is not a `user` row.
    wrong_type = space!("channel")
    seat!(wrong_type, "agent", ctx.viewer.id)
    post!(wrong_type, seat!(wrong_type, "user", ctx.other.id), 3)

    [
      {"a space the viewer is not in", not_in, 0},
      {"a seat with the viewer's id that is not a user row", wrong_type, 0}
    ]
  end

  defp expected_map(cases) do
    for {_label, space, expected} <- cases, expected > 0, into: %{}, do: {space.id, expected}
  end

  # Readable failure: `{label, left, right}` for every space where the two
  # maps differ, a key missing on one side shown as 0.
  defp differences(cases, left, right) do
    labels = Map.new(cases, fn {label, space, _} -> {space.id, label} end)

    for id <- Enum.uniq(Map.keys(left) ++ Map.keys(right)),
        Map.get(left, id, 0) != Map.get(right, id, 0) do
      {Map.get(labels, id, "a space outside the fixture: #{id}"), Map.get(left, id, 0),
       Map.get(right, id, 0)}
    end
  end

  describe "old way against new, over every clause" do
    setup do
      world!()
    end

    test "the fixture means what it says: the reference returns the stated numbers", ctx do
      reference = reference_unread_counts(ctx.viewer.id)

      assert differences(ctx.cases, reference, expected_map(ctx.cases)) == []
      assert reference == expected_map(ctx.cases)

      # Not a comparison of empty maps, and every clause has a space whose
      # number depends on it.
      assert map_size(reference) >= 30
      assert Enum.count(ctx.cases, fn {_, _, expected} -> expected == 0 end) >= 8

      # The pinned task conversation really is on the viewer's rail.
      pinned_ids =
        %{kind: "user", id: ctx.viewer.email}
        |> ChatPins.list_pinned_task_spaces_for()
        |> Enum.map(& &1.id)

      {_, pinned, 10} =
        List.keyfind(ctx.cases, "pinned task conversation, never opened, 12 messages", 0)

      assert pinned_ids == [pinned.id]
    end

    test "the one query returns the reference map", ctx do
      reference = reference_unread_counts(ctx.viewer.id)
      new = Chat.unread_counts_for_user(ctx.viewer.id)

      assert differences(ctx.cases, new, reference) == []
      assert new == reference
    end

    test "and for the other people in the same spaces", ctx do
      # `other` wrote most messages (theirs do not count for them), blocked
      # the viewer, reported one message and has no cursor anywhere;
      # `blocked` sits in four spaces.
      for person <- [ctx.other, ctx.blocked] do
        reference = reference_unread_counts(person.id)
        new = Chat.unread_counts_for_user(person.id)

        assert differences(ctx.cases, new, reference) == []
        assert new == reference
        assert map_size(reference) > 0
      end
    end

    test "a person in no space gets an empty map from both" do
      nobody = user!("nobody")

      assert reference_unread_counts(nobody.id) == %{}
      assert Chat.unread_counts_for_user(nobody.id) == %{}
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
    id = "unread-cmp-#{inspect(self())}-#{u()}"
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

  # A person in `count` channels, each with three messages from one other
  # person; two of three never opened (3 unread), every third one behind a
  # cursor on its oldest message (2 unread).
  defp person_in!(count) do
    person = user!("in#{count}")
    writer = user!("writer#{count}")
    now = DateTime.utc_now()

    spaces =
      for i <- 1..count do
        %{
          id: UUIDv7.generate(),
          kind: "channel",
          name: "Budget #{i}",
          slug: "unread-budget-#{u()}",
          metadata: %{},
          inserted_at: now,
          updated_at: now
        }
      end

    {^count, _} = Repo.insert_all(Space, spaces)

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

    readers = Enum.map(spaces, &seat.(&1, person))
    writers = Enum.map(spaces, &seat.(&1, writer))
    {_, _} = Repo.insert_all(Participant, readers ++ writers)

    messages =
      for {space, writer_seat} <- Enum.zip(spaces, writers), _ <- 1..3 do
        message_row(space, struct(Participant, writer_seat), %{})
      end

    {_, _} = Repo.insert_all(Message, messages)

    # Every third space: a cursor on its oldest message.
    by_space = Enum.group_by(messages, & &1.space_id, & &1.id)

    for {reader, i} <- Enum.with_index(readers), rem(i, 3) == 0 do
      oldest = by_space |> Map.fetch!(reader.space_id) |> Enum.min()

      {1, _} =
        Repo.update_all(from(p in Participant, where: p.id == ^reader.id),
          set: [last_read_message_id: oldest]
        )
    end

    person
  end

  describe "query count" do
    test "10 and 500 spaces run the same number of Repo queries: one" do
      few = person_in!(10)
      many = person_in!(500)

      {few_counts, few_queries} = count_queries(fn -> Chat.unread_counts_for_user(few.id) end)
      {many_counts, many_queries} = count_queries(fn -> Chat.unread_counts_for_user(many.id) end)

      # The counting really happened for every space.
      assert map_size(few_counts) == 10
      assert map_size(many_counts) == 500
      assert many_counts |> Map.values() |> Enum.frequencies() == %{2 => 167, 3 => 333}
      assert many_counts == reference_unread_counts(many.id)

      assert many_queries == few_queries,
             "the number of queries grew with the number of spaces: " <>
               "#{few_queries} for 10 spaces, #{many_queries} for 500"

      assert few_queries == 1
    end

    test "the counter sees the old way's queries (it can fail)" do
      person = person_in!(10)

      {_, queries} = count_queries(fn -> reference_unread_counts(person.id) end)

      # One participant query and one count per space.
      assert queries == 11
    end
  end
end
