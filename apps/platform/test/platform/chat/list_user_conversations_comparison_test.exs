defmodule Platform.Chat.ListUserConversationsComparisonTest do
  @moduledoc """
  Task 01a2abe6 stage 3: `Platform.Chat.list_user_conversations/2` finds each
  space's activity time through `chat_messages_space_idx (space_id, id DESC)`
  (the newest ten not deleted messages by id, the latest `inserted_at` among
  them) instead of joining every message of every space.

  THE REFERENCE is the query the function ran before this stage
  (`COALESCE(MAX(m.inserted_at), s.inserted_at)` over a LEFT JOIN of all not
  deleted messages), kept here as a private function and nowhere in `lib`.

  WHAT IS COMPARED, old against new, without sorting either side:

    * every space struct, `last_activity_at` included, per space id;
    * the sequence of activity times, position by position;
    * the order of the space ids. Where one activity time belongs to one
      space, the position must be the same. Where several spaces share one
      activity time, SQL left their order undefined in the old query; the two
      sides must then hold the same ids in that run, and the new list has
      them by descending id. The fixture has exactly one such run and the
      test names it.

  The fixture states the activity time it expects for each space, and the
  reference is checked against those first.

  THE KNOWN LIMIT is named by its own test: a space in which ten or more not
  deleted messages carry a larger id than the message with the latest
  `inserted_at`. There the new list differs from the old on purpose.

  WHAT COULD BE RED FIRST. A comparison of the old query against itself is
  green by construction, so against the code before this stage only "the
  list reads at most ten message rows per space" fails: it counts the rows
  the database reads from `chat_messages`.

  NAMED MUTATIONS of the query in `list_user_conversations/2`: read one row
  instead of ten; apply the limit before the deleted filter; leave thread
  replies out; drop the fallback to the space's own `inserted_at`.
  """
  use Platform.DataCase, async: true

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.ClosedDms
  alias Platform.Chat.ExternalScope
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.PeopleVisible
  alias Platform.Chat.Space
  alias Platform.Chat.Thread
  alias Platform.Repo
  alias Platform.Types.UUIDv7

  @repo_query [:platform, :repo, :query]

  # ── THE REFERENCE: the query before task 01a2abe6 stage 3 ───────────────
  #
  # Copied from `Platform.Chat.list_user_conversations/2` at 2f0b9fa5b,
  # unchanged apart from module prefixes. Do not "fix" it: it is what the new
  # query has to equal.
  defp reference_list(user_id, opts \\ []) do
    scope = Keyword.get(opts, :scope)

    last_activity =
      dynamic(
        [s, _p, m],
        type(fragment("COALESCE(MAX(?), ?)", m.inserted_at, s.inserted_at), :utc_datetime_usec)
      )

    from(s in Space,
      as: :space,
      join: p in Participant,
      on: p.space_id == s.id,
      left_join: m in Message,
      on: m.space_id == s.id and is_nil(m.deleted_at),
      where:
        p.participant_type == "user" and p.participant_id == ^user_id and
          is_nil(s.archived_at),
      group_by: s.id,
      order_by: ^[desc: last_activity],
      select: s,
      select_merge: ^%{last_activity_at: last_activity}
    )
    |> PeopleVisible.scope(kinds: PeopleVisible.reachable_kinds(), marker: false)
    |> ExternalScope.scope_spaces(scope)
    |> Repo.all()
  end

  # ── Fixture helpers ──────────────────────────────────────────────────────
  #
  # Every message gets an explicit `inserted_at` and an explicit UUIDv7 id
  # whose timestamp part is a chosen minute, so that "newest by id" and
  # "newest by time" are decided by the fixture and not by the clock.

  @t0 ~U[2026-06-01 12:00:00.000000Z]

  defp at(minutes), do: DateTime.add(@t0, minutes * 60, :second)

  # A UUIDv7 whose 48-bit millisecond part is `at(minutes)`.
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
      email: "list-cmp-#{label}-#{n}@example.com",
      name: "#{String.capitalize(label)} #{n}",
      oidc_sub: "oidc-list-cmp-#{label}-#{n}"
    })
  end

  defp space!(kind, attrs) do
    n = u()

    Repo.insert!(
      struct(
        Space,
        Map.merge(%{kind: kind, name: "#{kind} #{n}", slug: "list-cmp-#{kind}-#{n}"}, attrs)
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

  # One message whose id AND `inserted_at` are both `at(minute)`, unless
  # `attrs` says otherwise.
  defp message_row(space, %Participant{} = author, minute, attrs) do
    Map.merge(
      %{
        id: id_at(minute),
        space_id: space.id,
        participant_id: author.id,
        content_type: "text",
        content: "m#{minute}",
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

  # An out-of-order row: a very large id, and an OLD `inserted_at`.
  defp outlier!(space, author, id_minute, time_minute, attrs \\ %{}) do
    msg!(space, author, id_minute, Map.merge(%{inserted_at: at(time_minute)}, attrs))
  end

  defp thread!(space, parent) do
    Repo.insert!(%Thread{space_id: space.id, parent_message_id: parent.id})
  end

  # A space created at `at(-100_000 - n)` (unless `attrs` gives its own
  # `inserted_at`) with the viewer and `other` seated. Returns the space and
  # `other`'s seat, which writes the messages.
  defp room!(ctx, n, kind \\ "channel", attrs \\ %{}) do
    space = space!(kind, Map.merge(%{inserted_at: at(-100_000 - n)}, attrs))
    seat!(space, "user", ctx.viewer.id)
    {space, seat!(space, "user", ctx.other.id)}
  end

  # ── The person and their spaces ──────────────────────────────────────────
  #
  # Each case is `{label, space, expected}`: `expected` is the activity time
  # the stage text gives for that space, or `:absent` when the list must not
  # contain it. Every present space but the three of `tie_cases/1` has an
  # activity time of its own.
  defp world! do
    ctx = %{viewer: user!("viewer"), other: user!("other")}

    cases =
      Enum.flat_map(
        [
          &plain_cases/1,
          &deleted_cases/1,
          &thread_cases/1,
          &out_of_order_cases/1,
          &absent_cases/1,
          &tie_cases/1
        ],
        & &1.(ctx)
      )

    Map.put(ctx, :cases, cases)
  end

  defp plain_cases(ctx) do
    {empty, _} = room!(ctx, 1)

    by_kind =
      for {kind, i} <- Enum.with_index(PeopleVisible.reachable_kinds(), 1) do
        {space, writer} = room!(ctx, 10 + i, kind)
        for k <- 1..3, do: msg!(space, writer, 1000 * i + k)
        {"#{kind}, three messages", space, at(1000 * i + 3)}
      end

    # A space another surface owns stays on this list (`marker: false`).
    {marked, marked_writer} = room!(ctx, 20, "channel", %{metadata: %{"surface" => "mail"}})
    msg!(marked, marked_writer, 20_001)

    # Within the newest ten by id the times are in another order: the latest
    # time is on the fourth newest id.
    {shuffled, shuffled_writer} = room!(ctx, 22)
    msg!(shuffled, shuffled_writer, 22_001)
    msg!(shuffled, shuffled_writer, 22_002)
    msg!(shuffled, shuffled_writer, 22_003, %{inserted_at: at(22_090)})
    msg!(shuffled, shuffled_writer, 22_004, %{inserted_at: at(22_010)})
    msg!(shuffled, shuffled_writer, 22_005, %{inserted_at: at(22_020)})
    msg!(shuffled, shuffled_writer, 22_006, %{inserted_at: at(22_001)})

    [{"channel without messages", empty, empty.inserted_at}] ++
      by_kind ++
      [
        {"a space another surface owns", marked, at(20_001)},
        {"latest time on the fourth newest id", shuffled, at(22_090)}
      ]
  end

  defp deleted_cases(ctx) do
    {one, one_writer} = room!(ctx, 30)
    msg!(one, one_writer, 30_001)
    msg!(one, one_writer, 30_002)
    deleted!(one, one_writer, 30_003)

    {ten, ten_writer} = room!(ctx, 31)
    for k <- 1..3, do: msg!(ten, ten_writer, 31_000 + k)
    for k <- 4..13, do: deleted!(ten, ten_writer, 31_000 + k)

    {twelve, twelve_writer} = room!(ctx, 32)
    for k <- 1..3, do: msg!(twelve, twelve_writer, 32_000 + k)
    for k <- 4..15, do: deleted!(twelve, twelve_writer, 32_000 + k)

    {all, all_writer} = room!(ctx, 33)
    for k <- 1..3, do: deleted!(all, all_writer, 33_000 + k)

    [
      {"newest message deleted", one, at(30_002)},
      {"the newest ten deleted", ten, at(31_003)},
      {"the newest twelve deleted", twelve, at(32_003)},
      {"every message deleted", all, all.inserted_at}
    ]
  end

  defp thread_cases(ctx) do
    # Thread replies COUNT for the activity time (unlike the list excerpt).
    {reply_tip, reply_tip_writer} = room!(ctx, 40)
    parent = msg!(reply_tip, reply_tip_writer, 40_001)
    thread = thread!(reply_tip, parent)
    msg!(reply_tip, reply_tip_writer, 40_005, %{thread_id: thread.id})

    {reply_gone, reply_gone_writer} = room!(ctx, 41)
    gone_parent = msg!(reply_gone, reply_gone_writer, 41_001)
    msg!(reply_gone, reply_gone_writer, 41_002)
    gone_thread = thread!(reply_gone, gone_parent)

    msg!(reply_gone, reply_gone_writer, 41_005, %{
      thread_id: gone_thread.id,
      deleted_at: at(41_006)
    })

    {only_replies, only_replies_writer} = room!(ctx, 42)
    lost_parent = deleted!(only_replies, only_replies_writer, 42_001)
    lost_thread = thread!(only_replies, lost_parent)
    msg!(only_replies, only_replies_writer, 42_002, %{thread_id: lost_thread.id})
    msg!(only_replies, only_replies_writer, 42_003, %{thread_id: lost_thread.id})

    [
      {"a thread reply is the newest", reply_tip, at(40_005)},
      {"the newest is a deleted thread reply", reply_gone, at(41_002)},
      {"a deleted parent and its replies", only_replies, at(42_003)}
    ]
  end

  defp out_of_order_cases(ctx) do
    # CASE (a): one message with a too-large id, then newer ones.
    {one, one_writer} = room!(ctx, 50)
    msg!(one, one_writer, 50_001)
    msg!(one, one_writer, 50_002)
    outlier!(one, one_writer, @far, 50_000)
    msg!(one, one_writer, 50_003)
    msg!(one, one_writer, 50_004)

    # Nine such rows: the tenth newest by id is still the time-newest.
    {nine, nine_writer} = room!(ctx, 51)
    msg!(nine, nine_writer, 51_001)
    for k <- 1..9, do: outlier!(nine, nine_writer, @far + k, 51_000 - k)
    msg!(nine, nine_writer, 51_002)

    # The out-of-order row is itself deleted.
    {gone, gone_writer} = room!(ctx, 52)
    msg!(gone, gone_writer, 52_001)
    outlier!(gone, gone_writer, @far, 52_000, %{deleted_at: at(52_010)})
    msg!(gone, gone_writer, 52_002)

    # The other direction: an old id carries the latest time, under exactly
    # nine newer ids.
    {buried, buried_writer} = room!(ctx, 53)
    msg!(buried, buried_writer, 53_001, %{inserted_at: at(53_900)})
    for k <- 2..10, do: msg!(buried, buried_writer, 53_000 + k)

    [
      {"case (a): one out-of-order row, then newer messages", one, at(50_004)},
      {"nine out-of-order rows", nine, at(51_002)},
      {"a deleted out-of-order row", gone, at(52_002)},
      {"the latest time under nine newer ids", buried, at(53_900)}
    ]
  end

  defp absent_cases(ctx) do
    {archived, archived_writer} = room!(ctx, 60, "channel", %{archived_at: at(60_500)})
    msg!(archived, archived_writer, 60_001)

    # A HIDDEN kind: a plugin's background space.
    {:ok, background} =
      Platform.Plugins.Spaces.get_or_create("list_cmp", "doc-#{u()}", name: "Background")

    seat!(background, "user", ctx.viewer.id)
    msg!(background, seat!(background, "user", ctx.other.id), 61_001)

    not_in = space!("channel", %{inserted_at: at(-100_062)})
    msg!(not_in, seat!(not_in, "user", ctx.other.id), 62_001)

    # The same id on a seat that is not a person's.
    as_agent = space!("channel", %{inserted_at: at(-100_063)})
    seat!(as_agent, "agent", ctx.viewer.id)
    msg!(as_agent, seat!(as_agent, "user", ctx.other.id), 63_001)

    [
      {"archived channel", archived, :absent},
      {"a hidden kind (background)", background, :absent},
      {"a space the person is not in", not_in, :absent},
      {"a seat of another participant type", as_agent, :absent}
    ]
  end

  # THE ONE RUN OF EQUAL ACTIVITY TIMES: two spaces without messages created
  # at the same instant, and a third whose only message was written at that
  # instant.
  defp tie_cases(ctx) do
    {first, _} = room!(ctx, 70, "channel", %{inserted_at: at(-200_000)})
    {second, _} = room!(ctx, 71, "channel", %{inserted_at: at(-200_000)})
    {third, third_writer} = room!(ctx, 72, "channel", %{inserted_at: at(-300_000)})
    msg!(third, third_writer, -200_000)

    [
      {"tie: no messages, same creation time (1)", first, at(-200_000)},
      {"tie: no messages, same creation time (2)", second, at(-200_000)},
      {"tie: one message at that same time", third, at(-200_000)}
    ]
  end

  # ── The comparison ───────────────────────────────────────────────────────

  defp ids(spaces), do: Enum.map(spaces, & &1.id)

  # Runs of spaces with one activity time, in list order, as lists of ids.
  defp runs(spaces) do
    spaces |> Enum.chunk_by(& &1.last_activity_at) |> Enum.map(&ids/1)
  end

  # Asserts the new list equals the old one and returns the runs of TIED
  # spaces (more than one space with one activity time) of the new list.
  defp assert_same_list!(new, old) do
    assert length(new) == length(old)
    assert length(Enum.uniq(ids(new))) == length(new), "a space is listed twice"

    # Every space struct, `last_activity_at` included.
    assert Map.new(new, &{&1.id, &1}) == Map.new(old, &{&1.id, &1})

    # The sort key, position by position, and it is descending.
    times = Enum.map(new, & &1.last_activity_at)
    assert times == Enum.map(old, & &1.last_activity_at)

    for [a, b] <- Enum.chunk_every(times, 2, 1, :discard) do
      assert DateTime.compare(a, b) != :lt, "the list is not ordered by activity time"
    end

    new_runs = runs(new)
    old_runs = runs(old)
    assert length(new_runs) == length(old_runs)

    for {new_run, old_run} <- Enum.zip(new_runs, old_runs) do
      case old_run do
        [_one] ->
          assert new_run == old_run

        _tied ->
          assert MapSet.new(new_run) == MapSet.new(old_run)
          assert new_run == Enum.sort(new_run, :desc), "tied spaces are not by descending id"
      end
    end

    Enum.filter(new_runs, &(length(&1) > 1))
  end

  describe "old against new" do
    setup do
      %{world: world!()}
    end

    test "the reference gives the activity time the fixture states", %{world: world} do
      by_id = Map.new(reference_list(world.viewer.id), &{&1.id, &1.last_activity_at})

      for {label, space, expected} <- world.cases do
        case expected do
          :absent ->
            refute Map.has_key?(by_id, space.id), "#{label}: listed"

          %DateTime{} ->
            assert %DateTime{} = got = Map.get(by_id, space.id), "#{label}: not listed"

            assert DateTime.compare(got, expected) == :eq,
                   "#{label}: expected #{expected}, the reference says #{got}"
        end
      end

      present = Enum.count(world.cases, fn {_, _, expected} -> expected != :absent end)
      assert map_size(by_id) == present
    end

    test "the list equals the reference: every last_activity_at and the order", %{world: world} do
      new = Chat.list_user_conversations(world.viewer.id)
      old = reference_list(world.viewer.id)

      tied = assert_same_list!(new, old)

      # The ties are named, not hidden: exactly the three spaces of
      # `tie_cases/1`, and nothing else shares an activity time.
      tie_ids =
        for {"tie: " <> _, space, _} <- world.cases, do: space.id

      assert length(tie_ids) == 3
      assert tied == [Enum.sort(tie_ids, :desc)]

      # Outside that run the position of every space is exactly the old one.
      assert ids(new) -- tie_ids == ids(old) -- tie_ids

      # And each time is the one the fixture states.
      by_id = Map.new(new, &{&1.id, &1.last_activity_at})

      for {label, space, %DateTime{} = expected} <- world.cases do
        assert DateTime.compare(Map.fetch!(by_id, space.id), expected) == :eq, label
      end

      for {label, space, :absent} <- world.cases do
        refute Map.has_key?(by_id, space.id), label
      end
    end

    test "the other person's list equals the reference too", %{world: world} do
      new = Chat.list_user_conversations(world.other.id)
      old = reference_list(world.other.id)

      assert_same_list!(new, old)
      # `other` is a person in two spaces the viewer is not.
      assert length(new) > length(Chat.list_user_conversations(world.viewer.id))
    end

    test "an external scope narrows both the same way", %{world: world} do
      guest = user!("guest")

      [{_, a, _}, {_, b, _} | _] =
        Enum.filter(world.cases, fn {_, _, expected} -> expected != :absent end)

      seat!(a, "user", guest.id)
      seat!(b, "user", guest.id)

      scope = %ExternalScope{user_id: guest.id, external?: true}

      new = Chat.list_user_conversations(world.viewer.id, scope: scope)
      old = reference_list(world.viewer.id, scope: scope)

      assert_same_list!(new, old)
      assert MapSet.new(ids(new)) == MapSet.new([a.id, b.id])

      # The guest's own list, scoped by themselves.
      assert_same_list!(
        Chat.list_user_conversations(guest.id, scope: scope),
        reference_list(guest.id, scope: scope)
      )
    end

    test "a person in no space gets an empty list" do
      nobody = user!("nobody")
      assert Chat.list_user_conversations(nobody.id) == []
      assert reference_list(nobody.id) == []
    end
  end

  describe "the known limit" do
    # Normal messages at minutes 1 to 3 (the time-newest is `at(3)`), and
    # `count` out-of-order rows with larger ids and OLDER times, the latest of
    # which is `at(-100 + count)`.
    defp space_with_outliers!(ctx, n, count) do
      {space, writer} = room!(ctx, n)
      for k <- 1..3, do: msg!(space, writer, k)
      for k <- 1..count, do: outlier!(space, writer, @far + k, -100 + k)
      space
    end

    defp activity(list, space), do: Enum.find(list, &(&1.id == space.id)).last_activity_at

    test "nine out-of-order rows above the time-newest message: old and new agree" do
      ctx = %{viewer: user!("viewer"), other: user!("other")}
      space = space_with_outliers!(ctx, 1, 9)

      new = Chat.list_user_conversations(ctx.viewer.id)
      old = reference_list(ctx.viewer.id)

      assert DateTime.compare(activity(old, space), at(3)) == :eq
      assert DateTime.compare(activity(new, space), at(3)) == :eq
    end

    # THE KNOWN LIMIT, named. With TEN OR MORE not deleted rows whose ids are
    # larger than the id of the message with the latest `inserted_at`, that
    # message is not among the newest ten by id. The new list then reports
    # the latest time among those ten; the old one reported the true latest
    # time. This is the accepted price of reading ten rows per space instead
    # of all of them. Ten, because of two counts of 25 Dec 2026: on the team
    # install 1 of 1,912 spaces has such a row, and it has one; the
    # measurement seed `priv/measurements/ui_sluggishness/seed.exs` back-dates
    # messages and leaves one space with exactly five.
    test "ten, and eleven, out-of-order rows: the new list differs from the old, on purpose" do
      ctx = %{viewer: user!("viewer"), other: user!("other")}
      ten = space_with_outliers!(ctx, 1, 10)
      eleven = space_with_outliers!(ctx, 2, 11)

      new = Chat.list_user_conversations(ctx.viewer.id)
      old = reference_list(ctx.viewer.id)

      # The old way: the true latest time, in both spaces.
      assert DateTime.compare(activity(old, ten), at(3)) == :eq
      assert DateTime.compare(activity(old, eleven), at(3)) == :eq

      # The new way: the latest time among the newest ten BY ID, which are
      # all out-of-order rows.
      assert DateTime.compare(activity(new, ten), at(-90)) == :eq
      assert DateTime.compare(activity(new, eleven), at(-89)) == :eq

      refute activity(new, ten) == activity(old, ten)
      refute activity(new, eleven) == activity(old, eleven)
    end
  end

  describe "the closed direct message rule (ClosedDms.filter/2)" do
    test "a closed direct message comes back on a newer message, for ordinary and out-of-order data" do
      ctx = %{viewer: user!("viewer"), other: user!("other")}
      closed_at = at(500)

      # Ordinary data.
      {newer, newer_writer} = room!(ctx, 1, "dm")
      msg!(newer, newer_writer, 100)
      msg!(newer, newer_writer, 600)

      {quiet, quiet_writer} = room!(ctx, 2, "dm")
      msg!(quiet, quiet_writer, 100)
      msg!(quiet, quiet_writer, 400)

      {exactly, exactly_writer} = room!(ctx, 3, "dm")
      msg!(exactly, exactly_writer, 500)

      # Out-of-order data (case a): one row with a too-large id and an old
      # time sits above everything written later.
      {odd_newer, odd_newer_writer} = room!(ctx, 4, "dm")
      msg!(odd_newer, odd_newer_writer, 100)
      outlier!(odd_newer, odd_newer_writer, @far, 50)
      msg!(odd_newer, odd_newer_writer, 600)

      {odd_quiet, odd_quiet_writer} = room!(ctx, 5, "dm")
      msg!(odd_quiet, odd_quiet_writer, 100)
      outlier!(odd_quiet, odd_quiet_writer, @far, 50)
      msg!(odd_quiet, odd_quiet_writer, 400)

      all = [newer, quiet, exactly, odd_newer, odd_quiet]
      closed_map = Map.new(all, &{&1.id, closed_at})

      back = MapSet.new([newer.id, odd_newer.id])
      stay = MapSet.new([quiet.id, exactly.id, odd_quiet.id])

      for {name, list} <- [
            new: Chat.list_user_conversations(ctx.viewer.id),
            old: reference_list(ctx.viewer.id)
          ] do
        {visible, closed} = ClosedDms.filter(list, closed_map)

        assert MapSet.new(ids(visible)) == back, "#{name}: wrong conversations came back"
        assert MapSet.new(ids(closed)) == stay, "#{name}: wrong conversations stayed closed"
      end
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
    id = "list-cmp-#{inspect(self())}-#{u()}"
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

    test "the list reads at most ten message rows per space, however many the space holds" do
      ctx = %{viewer: user!("viewer"), other: user!("other")}

      for n <- 1..@spaces do
        {space, writer} = room!(ctx, n)
        rows = for k <- 1..@per_space, do: message_row(space, writer, 1000 * n + k, %{})
        {@per_space, _} = Repo.insert_all(Message, rows)
      end

      {new, new_queries} = capture_queries(fn -> Chat.list_user_conversations(ctx.viewer.id) end)
      {old, old_queries} = capture_queries(fn -> reference_list(ctx.viewer.id) end)

      assert_same_list!(new, old)

      for {space, n} <- Enum.zip(new, @spaces..1//-1) do
        assert DateTime.compare(space.last_activity_at, at(1000 * n + @per_space)) == :eq
      end

      # One query each.
      assert [{new_sql, new_params}] = new_queries
      assert [{old_sql, old_params}] = old_queries

      # The instrument sees the old way: it read every message.
      old_read = message_rows_read(old_sql, old_params)
      assert old_read >= @spaces * @per_space

      new_read = message_rows_read(new_sql, new_params)

      assert new_read <= 10 * @spaces,
             "the list read #{new_read} message rows for #{@spaces} spaces of #{@per_space} " <>
               "messages each (the old query read #{old_read}); at most 10 per space are needed"
    end
  end
end
