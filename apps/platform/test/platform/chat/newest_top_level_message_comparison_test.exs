defmodule Platform.Chat.NewestTopLevelMessageComparisonTest do
  @moduledoc """
  Task 01a2abe6 stage 3: the newest-message query shared by
  `Platform.Chat.last_message_excerpts/2` and
  `Platform.Chat.mark_all_chat_spaces_read/1` picks each space's tip with a
  lateral `LIMIT 1` on `chat_messages_space_idx (space_id, id DESC)` instead
  of `DISTINCT ON (space_id)` over every top-level message.

  The result must not change: per space the newest top-level, not deleted
  message BY ID. THE REFERENCE is the old query, kept here as a private
  function and nowhere in `lib`, with the two readers written on top of it
  as they were.

  BOTH READERS are tested, because they must keep naming the same message:

    * `last_message_excerpts/2`: the same map as the reference. Every message
      of the fixture has its own content, so an equal excerpt is the same
      message.
    * `mark_all_chat_spaces_read/1`: it advances exactly the cursors the
      reference tips say it must, and stamps exactly those ids.

  The fixture states the tip it expects for each space, and the reference is
  checked against those first.

  WHAT COULD BE RED FIRST. A comparison of the old query against itself is
  green by construction, so against the code before this stage only the two
  "reads at most two message rows per space" tests fail.

  NAMED MUTATIONS of `newest_top_level_messages_query/1`: order by time
  instead of id; drop the top-level filter (in the query, and in the cursor
  reader's path only).
  """
  use Platform.DataCase, async: true

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.ExternalScope
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Chat.Thread
  alias Platform.Repo
  alias Platform.Types.UUIDv7

  @repo_query [:platform, :repo, :query]

  # ── THE REFERENCE: the query before task 01a2abe6 stage 3 ───────────────
  #
  # Copied from `Platform.Chat` at 2f0b9fa5b (`newest_top_level_messages_query/1`
  # and its two readers), unchanged apart from module prefixes. Do not "fix"
  # it: it is what the new query has to equal.
  defp reference_query(space_ids) do
    from(m in Message,
      where: m.space_id in ^space_ids and is_nil(m.thread_id) and is_nil(m.deleted_at),
      distinct: [asc: m.space_id],
      order_by: [asc: m.space_id, desc: m.id]
    )
  end

  defp reference_tip_ids([]), do: %{}

  defp reference_tip_ids(space_ids) do
    space_ids
    |> reference_query()
    |> select([m], {m.space_id, m.id})
    |> Repo.all()
    |> Map.new()
  end

  defp reference_excerpts(space_ids, opts \\ []) do
    space_ids
    |> reference_query()
    |> ExternalScope.scope_by_space_id(Keyword.get(opts, :scope))
    |> select([m], {m.space_id, m.content, m.metadata, m.author_display_name, m.inserted_at})
    |> Repo.all()
    |> Map.new(fn {space_id, content, metadata, author_name, inserted_at} ->
      {space_id,
       %{
         content:
           Chat.message_excerpt(Chat.human_content(%{content: content, metadata: metadata})),
         author_name: Chat.human_author_name(%{metadata: metadata}) || author_name,
         inserted_at: inserted_at
       }}
    end)
  end

  # ── Fixture helpers ──────────────────────────────────────────────────────
  #
  # Every message gets an explicit `inserted_at` and an explicit UUIDv7 id
  # whose timestamp part is a chosen minute, and its own content.

  @t0 ~U[2026-06-01 12:00:00.000000Z]

  defp at(minutes), do: DateTime.add(@t0, minutes * 60, :second)

  defp id_at(minutes) do
    ms = DateTime.to_unix(at(minutes), :millisecond)
    <<_::48, rest::80>> = Ecto.UUID.dump!(UUIDv7.generate())
    Ecto.UUID.load!(<<ms::48, rest::80>>)
  end

  # An id far above every ordinary id of the fixture.
  @far 900_000

  defp u, do: System.unique_integer([:positive])

  defp user!(label) do
    n = u()

    Repo.insert!(%User{
      email: "tip-cmp-#{label}-#{n}@example.com",
      name: "#{String.capitalize(label)} #{n}",
      oidc_sub: "oidc-tip-cmp-#{label}-#{n}"
    })
  end

  defp space!(kind, attrs) do
    n = u()

    Repo.insert!(
      struct(
        Space,
        Map.merge(%{kind: kind, name: "#{kind} #{n}", slug: "tip-cmp-#{kind}-#{n}"}, attrs)
      )
    )
  end

  defp seat!(space, type, id) do
    Repo.insert!(%Participant{
      space_id: space.id,
      participant_type: type,
      participant_id: id,
      display_name: "seat #{u()}",
      joined_at: DateTime.utc_now()
    })
  end

  defp message_row(space, %Participant{} = author, minute, attrs) do
    Map.merge(
      %{
        id: id_at(minute),
        space_id: space.id,
        participant_id: author.id,
        content_type: "text",
        content: "m#{minute} in #{space.slug}",
        structured_content: %{},
        metadata: %{},
        log_only: false,
        author_display_name: author.display_name,
        author_participant_type: author.participant_type,
        author_user_id: if(author.participant_type == "user", do: author.participant_id),
        author_agent_id: nil,
        inserted_at: at(minute)
      },
      attrs
    )
  end

  defp msg!(space, author, minute, attrs \\ %{}) do
    row = message_row(space, author, minute, attrs)
    {1, _} = Repo.insert_all(Message, [row])
    row
  end

  defp deleted!(space, author, minute),
    do: msg!(space, author, minute, %{deleted_at: at(minute + 1)})

  defp reply!(space, author, parent, minute, attrs \\ %{}) do
    thread =
      Repo.one(from(t in Thread, where: t.parent_message_id == ^parent.id)) ||
        Repo.insert!(%Thread{space_id: space.id, parent_message_id: parent.id})

    msg!(space, author, minute, Map.merge(%{thread_id: thread.id}, attrs))
  end

  defp read_up_to!(%Participant{} = seat, message_id) do
    seat |> Ecto.Changeset.change(last_read_message_id: message_id) |> Repo.update!()
  end

  defp cursor(%Participant{id: id}),
    do: Repo.one(from(p in Participant, where: p.id == ^id, select: p.last_read_message_id))

  # A space with the viewer and `other` seated: the space, the viewer's seat
  # and `other`'s seat, which writes the messages.
  defp room!(ctx, kind \\ "channel", attrs \\ %{}) do
    space = space!(kind, attrs)
    {space, seat!(space, "user", ctx.viewer.id), seat!(space, "user", ctx.other.id)}
  end

  # ── The person and their spaces ──────────────────────────────────────────
  #
  # Each case is a map: `space`, the viewer's `seat`, `tip` (the message the
  # stage text says is the newest top-level, not deleted one BY ID, or nil),
  # `cursor` (where the viewer's cursor stands before "mark all as read") and
  # `after_mark` (where it must stand afterwards).
  defp world! do
    ctx = %{viewer: user!("viewer"), other: user!("other")}

    cases =
      [
        &plain_case/1,
        &reply_tip_case/1,
        &deleted_tip_case/1,
        &deleted_and_reply_case/1,
        &no_top_level_case/1,
        &empty_case/1,
        &out_of_order_case/1,
        &caught_up_case/1,
        &ahead_case/1,
        &dm_case/1,
        &group_case/1,
        &meeting_case/1,
        &archived_case/1
      ]
      |> Enum.map(& &1.(ctx))

    Map.put(ctx, :cases, cases)
  end

  defp case_map(label, space, seat, tip, cursor, after_mark) do
    %{label: label, space: space, seat: seat, tip: tip, cursor: cursor, after_mark: after_mark}
  end

  defp plain_case(ctx) do
    {space, seat, writer} = room!(ctx)
    msg!(space, writer, 1)
    msg!(space, writer, 2)
    # Content with line breaks: the excerpt shaping is part of what is equal.
    tip = msg!(space, writer, 3, %{content: "line one\n   line two of #{space.slug}"})
    case_map("plain, never opened", space, seat, tip, nil, tip.id)
  end

  defp reply_tip_case(ctx) do
    {space, seat, writer} = room!(ctx)
    first = msg!(space, writer, 11)
    tip = msg!(space, writer, 12)
    reply!(space, writer, first, 15)
    read_up_to!(seat, first.id)
    case_map("the newest is a thread reply", space, seat, tip, first.id, tip.id)
  end

  defp deleted_tip_case(ctx) do
    {space, seat, writer} = room!(ctx)
    msg!(space, writer, 21)
    tip = msg!(space, writer, 22)
    deleted!(space, writer, 23)
    case_map("the newest is deleted", space, seat, tip, nil, tip.id)
  end

  defp deleted_and_reply_case(ctx) do
    {space, seat, writer} = room!(ctx)
    first = msg!(space, writer, 31)
    tip = msg!(space, writer, 32)
    deleted!(space, writer, 33)
    reply!(space, writer, first, 35)
    reply!(space, writer, first, 36, %{deleted_at: at(37)})
    case_map("a deleted message and thread replies above the tip", space, seat, tip, nil, tip.id)
  end

  defp no_top_level_case(ctx) do
    {space, seat, writer} = room!(ctx)
    parent = deleted!(space, writer, 41)
    reply!(space, writer, parent, 42)
    case_map("no top-level message left", space, seat, nil, nil, nil)
  end

  defp empty_case(ctx) do
    {space, seat, _writer} = room!(ctx)
    case_map("no messages", space, seat, nil, nil, nil)
  end

  # CASE (a): one top-level row with a too-large id and an old time, then
  # newer messages. Sorted by id, as before, that row IS the tip.
  defp out_of_order_case(ctx) do
    {space, seat, writer} = room!(ctx)
    msg!(space, writer, 51)
    msg!(space, writer, 52)
    tip = msg!(space, writer, @far, %{inserted_at: at(50)})
    msg!(space, writer, 53)
    msg!(space, writer, 54)
    case_map("case (a): an out-of-order row, then newer messages", space, seat, tip, nil, tip.id)
  end

  defp caught_up_case(ctx) do
    {space, seat, writer} = room!(ctx)
    msg!(space, writer, 61)
    tip = msg!(space, writer, 62)
    read_up_to!(seat, tip.id)
    case_map("read to the tip", space, seat, tip, tip.id, tip.id)
  end

  # The cursor sits on a thread reply, past the top-level tip: it must not
  # move backward.
  defp ahead_case(ctx) do
    {space, seat, writer} = room!(ctx)
    tip = msg!(space, writer, 71)
    reply = reply!(space, writer, tip, 75)
    read_up_to!(seat, reply.id)
    case_map("cursor past the tip, on a thread reply", space, seat, tip, reply.id, reply.id)
  end

  defp dm_case(ctx) do
    {space, seat, writer} = room!(ctx, "dm")
    tip = msg!(space, writer, 81)
    case_map("dm", space, seat, tip, nil, tip.id)
  end

  defp group_case(ctx) do
    {space, seat, writer} = room!(ctx, "group")
    tip = msg!(space, writer, 91)
    case_map("group", space, seat, tip, nil, tip.id)
  end

  # Not a chat kind: it has a tip, and "mark all as read" leaves it alone.
  defp meeting_case(ctx) do
    {space, seat, writer} = room!(ctx, "meeting")
    tip = msg!(space, writer, 101)
    case_map("meeting", space, seat, tip, nil, nil)
  end

  defp archived_case(ctx) do
    {space, seat, writer} = room!(ctx, "channel", %{archived_at: at(500)})
    tip = msg!(space, writer, 111)
    case_map("archived channel", space, seat, tip, nil, nil)
  end

  defp space_ids(world), do: Enum.map(world.cases, & &1.space.id)

  describe "old against new" do
    setup do
      %{world: world!()}
    end

    test "the reference gives the tip the fixture states", %{world: world} do
      tips = reference_tip_ids(space_ids(world))

      for c <- world.cases do
        assert Map.get(tips, c.space.id) == (c.tip && c.tip.id), c.label
      end

      assert map_size(tips) == Enum.count(world.cases, & &1.tip)
    end

    test "last_message_excerpts/2 returns the reference map", %{world: world} do
      ids = space_ids(world)
      # A space that is not asked for must not appear.
      {unasked, _seat, writer} = room!(world)
      msg!(unasked, writer, 121)

      new = Chat.last_message_excerpts(ids)
      old = reference_excerpts(ids)

      assert new == old
      refute Map.has_key?(new, unasked.id)

      # And it is the message the fixture names: each has its own content.
      for c <- world.cases do
        case c.tip do
          nil ->
            refute Map.has_key?(new, c.space.id), c.label

          tip ->
            assert %{content: content, inserted_at: inserted_at} = Map.get(new, c.space.id),
                   c.label

            assert content == Chat.message_excerpt(tip.content), c.label
            assert DateTime.compare(inserted_at, tip.inserted_at) == :eq, c.label
        end
      end

      # Case (a) reads the out-of-order row: its time is the OLD one.
      odd = Enum.find(world.cases, &String.starts_with?(&1.label, "case (a)"))
      assert DateTime.compare(new[odd.space.id].inserted_at, at(50)) == :eq

      # In any order, and one space alone (the list patches one entry so).
      assert Chat.last_message_excerpts(Enum.reverse(ids)) == old

      for id <- ids do
        assert Chat.last_message_excerpts([id]) == Map.take(old, [id])
      end

      assert Chat.last_message_excerpts([]) == %{}
    end

    test "an external scope narrows the excerpts the same way", %{world: world} do
      guest = user!("guest")
      [a, b | _] = Enum.filter(world.cases, & &1.tip)
      seat!(a.space, "user", guest.id)
      seat!(b.space, "user", guest.id)
      scope = %ExternalScope{user_id: guest.id, external?: true}

      new = Chat.last_message_excerpts(space_ids(world), scope: scope)

      assert new == reference_excerpts(space_ids(world), scope: scope)
      assert new |> Map.keys() |> Enum.sort() == Enum.sort([a.space.id, b.space.id])
    end

    test "mark_all_chat_spaces_read/1 advances exactly the same cursors to the same ids",
         %{world: world} do
      # The fixture's cursors are in place.
      for c <- world.cases, do: assert(cursor(c.seat) == c.cursor, c.label)

      # WHAT THE OLD WAY DOES, from the reference tips: for each of the
      # viewer's seats in a live chat-kind space, the cursor moves to that
      # space's tip when there is one and the cursor is not already at or
      # past it; every other cursor stays.
      tips = reference_tip_ids(space_ids(world))

      predicted =
        Map.new(world.cases, fn c ->
          tip = Map.get(tips, c.space.id)
          countable? = c.space.kind in ~w(channel dm group) and is_nil(c.space.archived_at)

          moves? = countable? and not is_nil(tip) and (is_nil(c.cursor) or c.cursor < tip)
          {c.space.id, if(moves?, do: tip, else: c.cursor)}
        end)

      # The prediction equals what the fixture states, case by case.
      for c <- world.cases do
        assert Map.fetch!(predicted, c.space.id) == c.after_mark, c.label
      end

      moved = Enum.count(world.cases, &(&1.after_mark != &1.cursor))
      assert moved == 7

      assert {:ok, ^moved} = Chat.mark_all_chat_spaces_read(world.viewer)

      for c <- world.cases do
        assert cursor(c.seat) == c.after_mark,
               "#{c.label}: the cursor is #{inspect(cursor(c.seat))}, expected #{inspect(c.after_mark)}"
      end

      # Nothing is left to advance.
      assert {:ok, 0} = Chat.mark_all_chat_spaces_read(world.viewer)
    end
  end

  # ── Rows read ────────────────────────────────────────────────────────────

  @doc false
  # Runs in the EMITTING process and must never raise (`:telemetry` detaches
  # a raising handler for the whole VM). Only this test's own queries are
  # forwarded.
  def forward(_event, _measurements, metadata, %{test_pid: test_pid, tag: tag}) do
    try do
      if self() == test_pid,
        do: send(test_pid, {tag, Map.get(metadata, :query), Map.get(metadata, :params)})
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  # The Repo queries this process runs inside `fun`, as `{sql, params}`.
  defp capture_queries(fun) do
    tag = make_ref()
    id = "tip-cmp-#{inspect(self())}-#{u()}"
    :ok = :telemetry.attach(id, @repo_query, &__MODULE__.forward/4, %{test_pid: self(), tag: tag})

    try do
      result = fun.()
      {result, drain(tag, [])}
    after
      :telemetry.detach(id)
    end
  end

  defp drain(tag, acc) do
    receive do
      {^tag, sql, params} -> drain(tag, [{sql, params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The SELECTs among `queries` that read FROM `chat_messages`.
  defp message_selects(queries) do
    Enum.filter(queries, fn {sql, _params} ->
      String.starts_with?(sql, "SELECT") and String.contains?(sql, ~s(FROM "chat_messages"))
    end)
  end

  # How many rows of `chat_messages` the database READS to answer `sql`:
  # rows returned by every scan of that table plus rows a scan's filter
  # threw away, from `EXPLAIN (ANALYZE)`. Sequential and bitmap scans are
  # switched off for the statement, because on a test-sized table the planner
  # reads the whole table whatever the query says; with an index scan the
  # number shows what the query's shape lets the database skip.
  defp message_rows_read(sql, params) do
    Repo.query!("SET LOCAL enable_seqscan = off")
    Repo.query!("SET LOCAL enable_bitmapscan = off")

    try do
      %{rows: [[plan]]} = Repo.query!("EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params)
      plan = if is_binary(plan), do: Jason.decode!(plan), else: plan
      [%{"Plan" => root}] = plan
      rows_read(root)
    after
      Repo.query!("SET LOCAL enable_seqscan = on")
      Repo.query!("SET LOCAL enable_bitmapscan = on")
    end
  end

  defp rows_read(node) do
    own =
      if node["Relation Name"] == "chat_messages" do
        round(
          (node["Actual Rows"] + (node["Rows Removed by Filter"] || 0)) * node["Actual Loops"]
        )
      else
        0
      end

    own + (node |> Map.get("Plans", []) |> Enum.map(&rows_read/1) |> Enum.sum())
  end

  describe "rows read" do
    @spaces 3
    @per_space 200

    # A person in three channels of 200 top-level messages each, never
    # opened. Returns the person and the space ids.
    defp busy_person! do
      ctx = %{viewer: user!("viewer"), other: user!("other")}

      ids =
        for n <- 1..@spaces do
          {space, _seat, writer} = room!(ctx)
          rows = for k <- 1..@per_space, do: message_row(space, writer, 1000 * n + k, %{})
          {@per_space, _} = Repo.insert_all(Message, rows)
          space.id
        end

      {ctx.viewer, ids}
    end

    test "the excerpts read at most two message rows per space, however many the space holds" do
      {_viewer, ids} = busy_person!()

      {new, new_queries} = capture_queries(fn -> Chat.last_message_excerpts(ids) end)
      {old, old_queries} = capture_queries(fn -> reference_excerpts(ids) end)

      assert new == old
      assert map_size(new) == @spaces

      # One query each.
      assert [{new_sql, new_params}] = new_queries
      assert [{old_sql, old_params}] = old_queries

      # The instrument sees the old way: it read every top-level message.
      old_read = message_rows_read(old_sql, old_params)
      assert old_read >= @spaces * @per_space

      # The tip's id from the index, then the message by that id.
      new_read = message_rows_read(new_sql, new_params)

      assert new_read <= 2 * @spaces,
             "the excerpts read #{new_read} message rows for #{@spaces} spaces of #{@per_space} " <>
               "messages each (the old query read #{old_read}); at most 2 per space are needed"
    end

    test "mark all as read reads at most two message rows per space to find the tips" do
      {viewer, ids} = busy_person!()

      old_tips = reference_tip_ids(ids)

      {{:ok, moved}, queries} =
        capture_queries(fn -> Chat.mark_all_chat_spaces_read(viewer) end)

      assert moved == @spaces

      # Every cursor is on the reference tip.
      cursors =
        Map.new(
          Repo.all(
            from(p in Participant,
              where: p.participant_id == ^viewer.id and p.participant_type == "user",
              select: {p.space_id, p.last_read_message_id}
            )
          )
        )

      assert cursors == old_tips

      # The tip query is the first read of messages in the call.
      assert [{sql, params} | _] = message_selects(queries)
      read = message_rows_read(sql, params)

      assert read <= 2 * @spaces,
             "finding the tips read #{read} message rows for #{@spaces} spaces of #{@per_space} " <>
               "messages each; at most 2 per space are needed"
    end
  end
end
