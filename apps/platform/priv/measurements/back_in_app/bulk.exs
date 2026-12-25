# Dev-only bulk seed for task 01a2abe6 ("Chat page loads in a fraction of the
# time"), stage 1. Reached from seed.exs with WAKE_BULK=1, or run directly:
#
#     podman exec -e WAKE_BULK=1 dev-platform-<wt> \
#       mix run priv/measurements/back_in_app/bulk.exs
#
# Run ui_sluggishness/seed.exs and back_in_app/seed.exs first (people, tasks,
# the wake channels and the long-history channel).
#
# It fills the dev database to about the size of a busy team install:
# about 2,000 spaces, 830,000 messages, 8,700 participant rows, 2,800 tasks,
# 12,800 attachment rows, a few hundred inbox rows, and ONE measured person
# (the dev user) in about 1,070 spaces. Only those totals describe a real
# install. EVERY ROW IS INVENTED: no row, name or text is read or copied from
# anywhere, and the mix below (kinds, read states, authors) is an assumption.
#
# The mix, because the unread count reads every kind a person reaches:
#   * most spaces are `execution` spaces of single tasks, plus channels, dm,
#     group and a few meeting spaces; some are archived;
#   * the person's rows: never opened (with fewer and with more than 10
#     messages), read to the tip, part read, far behind; some with
#     notifications off; a few pinned task conversations;
#   * messages: thread replies, deleted messages, the person's own, messages
#     of a user the person blocked and of an agent the person muted, and a
#     few messages the person reported.
#
# Messages are inserted with `Repo.insert_all` (no `Chat.post_message/1`, so
# no side effects), in global time order across spaces, UUIDv7 ids carrying
# the invented time. Knobs:
#
#   WAKE_BULK_SPACES=2000         total spaces to reach
#   WAKE_BULK_MESSAGES=830000     total messages to reach
#   WAKE_BULK_TASKS=2800          total tasks to reach
#   WAKE_BULK_PERSON_SPACES=1070  spaces the measured person is in
#   WAKE_BULK_STOP_AFTER=<n>      insert at most n messages in this run
#   WAKE_BULK_BATCH=5000          messages per batch (never more than 5,000)
#   WAKE_BULK_PAUSE_MS=400        pause between batches
#   WAKE_BULK_IO_MAX=10           wait while the host's io pressure (avg10 of
#                                 the first line of /proc/pressure/io) is at
#                                 or over this; stop if it cannot be read
#   WAKE_BULK_STOP_AT=HH:MM       stop at the first batch boundary at or
#                                 after this UTC time of day
#   WAKE_BULK_FINISH=1            set read cursors and reports even though
#                                 the message total has not been reached
#
# Idempotent and resumable: the structure is built once (in one transaction);
# each run then tops the messages up towards the total and, once it is
# reached, sets the read cursors. Row counts are printed at the end.

{guard, _} = Code.eval_file("../ui_sluggishness/guard.exs", __DIR__)
:ok = guard.({Mix.env(), System.get_env("MIX_ENV")})

Logger.configure(level: :warning)

defmodule BackInAppBulkSeed do
  @moduledoc false

  import Ecto.Query

  alias Platform.Accounts
  alias Platform.Chat.{Attachment, Message, Participant, Space, Thread}
  alias Platform.Chat.Moderation.{ContentReport, UserBlock}
  alias Platform.Repo
  alias Platform.Tasks.{ChatPin, Project, Task}

  @marker "back_in_app bulk seed"
  @days 180
  @statement_rows 1_000

  @lines [
    "Pushed the branch, the rig is green.",
    "Can someone look at the column widths on a phone?",
    "The export finished; 1,204 rows, two skipped.",
    "I moved the meeting to Thursday.",
    "That matches what I saw yesterday. The second retry is the slow one.",
    "Notes are in the canvas above. Three open questions at the bottom.",
    "Agreed. Let's keep the old ids so the hooks still resolve.",
    "Stage started. Reading the plan and the files it names.",
    "Validation passed: 41 tests, the format check is clean.",
    "Longer note: the first pass found nothing, the second pass found the cause in the " <>
      "sort order, and the third pass was only to make sure the fix did not move the " <>
      "scroll position. All three runs are in the log with their times."
  ]

  def env_int(name, default) do
    case System.get_env(name) do
      nil -> default
      "" -> default
      value -> String.to_integer(value)
    end
  end

  def run do
    cfg = %{
      spaces: env_int("WAKE_BULK_SPACES", 2_000),
      messages: env_int("WAKE_BULK_MESSAGES", 830_000),
      tasks: env_int("WAKE_BULK_TASKS", 2_800),
      person_spaces: env_int("WAKE_BULK_PERSON_SPACES", 1_070),
      stop_after: env_int("WAKE_BULK_STOP_AFTER", 1_000_000_000),
      batch: min(env_int("WAKE_BULK_BATCH", 5_000), 5_000),
      pause_ms: env_int("WAKE_BULK_PAUSE_MS", 400),
      io_max: env_int("WAKE_BULK_IO_MAX", 10),
      stop_at: System.get_env("WAKE_BULK_STOP_AT"),
      finish: System.get_env("WAKE_BULK_FINISH") == "1"
    }

    {:ok, person} =
      Accounts.find_or_create_from_oidc(%{
        sub: "dev-local-user",
        email: "dev@localhost",
        name: "Dev User"
      })

    if Repo.exists?(from(s in Space, where: s.description == ^@marker)) do
      IO.puts("bulk seed: structure exists, left alone")
    else
      {:ok, :built} = Repo.transaction(fn -> build_structure(cfg, person) end, timeout: :infinity)
      IO.puts("bulk seed: structure built")
    end

    state = fill_messages(cfg, person)

    if state == :complete or cfg.finish do
      set_cursors(person)
      ensure_reports(person)
      IO.puts("bulk seed: read cursors and reports set")
    else
      IO.puts("bulk seed: message total not reached yet; cursors NOT set (run again)")
    end

    report(person)
  end

  # ── Structure ────────────────────────────────────────────────────────────

  defp build_structure(cfg, person) do
    root_org =
      Platform.Tenancy.get_root_org() ||
        raise "no root org in the dev DB; boot the dev server once"

    now = DateTime.utc_now()
    ago = fn days -> DateTime.add(now, -days * 86_400, :second) end

    # The five other people of the earlier seeds, under the same names.
    perf =
      for {slug, name} <- [
            {"perf-ada", "Ada Okafor"},
            {"perf-bo", "Bo Lindqvist"},
            {"perf-cy", "Cyra Patel"},
            {"perf-dm", "Dmitri Hale"},
            {"perf-eve", "Eve Moreau"}
          ] do
        {:ok, u} =
          Accounts.find_or_create_from_oidc(%{
            sub: "dev-#{slug}",
            email: "#{slug}@localhost",
            name: name
          })

        u
      end

    bulk_users =
      for n <- 1..120 do
        nn = String.pad_leading(Integer.to_string(n), 3, "0")

        {:ok, u} =
          Accounts.find_or_create_from_oidc(%{
            sub: "dev-bulk-#{nn}",
            email: "bulk-#{nn}@localhost",
            name: "Bulk Person #{nn}"
          })

        u
      end

    # bulk-001 is the user the measured person blocked; bulk-120 is the
    # person who is in about ten spaces.
    blocked = hd(bulk_users)
    ten = List.last(bulk_users)
    pool = perf ++ (bulk_users -- [ten])
    pool_n = length(pool)
    all_users = perf ++ bulk_users

    agents =
      for n <- 1..12 do
        nn = String.pad_leading(Integer.to_string(n), 2, "0")

        Repo.insert!(%Platform.Agents.Agent{
          slug: "bulk-agent-#{nn}",
          name: "Bulk Agent #{nn}",
          org_id: root_org.id,
          status: "active"
        })
      end

    muted = hd(agents)

    Repo.insert!(%UserBlock{blocker_user_id: person.id, blocked_user_id: blocked.id})
    Repo.insert!(%UserBlock{blocker_user_id: person.id, blocked_agent_id: muted.id})

    # Tasks: top the table up to the total; each new task gets an execution
    # space. The other kinds take what is left of the space total.
    project =
      Repo.one(from(p in Project, where: p.org_id == ^root_org.id, limit: 1)) ||
        raise "no project in the dev DB; run ui_sluggishness/seed.exs first"

    new_tasks = max(cfg.tasks - Repo.aggregate(Task, :count), 0)
    existing_spaces = Repo.aggregate(Space, :count)
    n_channels = 60
    n_dms = 300
    n_groups = 90
    n_meetings = 27

    n_exec =
      min(
        new_tasks,
        max(cfg.spaces - existing_spaces - n_channels - n_dms - n_groups - n_meetings, 0)
      )

    existing_person_spaces =
      Repo.aggregate(
        from(p in Participant,
          where: p.participant_type == "user" and p.participant_id == ^person.id
        ),
        :count
      )

    # 100 dm + 50 channels + 30 groups + 6 meetings of the bulk are the
    # person's; the execution spaces make up the rest.
    person_exec = max(min(cfg.person_spaces - existing_person_spaces - 186, n_exec), 0)

    statuses = ~w(done done done done done done done done cancelled in_progress in_review backlog)

    tasks =
      for i <- 0..(new_tasks - 1)//1 do
        status = Enum.at(statuses, rem(i, length(statuses)))
        sponsor = Enum.at(all_users, rem(i, length(all_users)))
        assignee = Enum.at(agents, rem(i, 12))
        age = 1 + rem(i * 37, @days - 1)

        Repo.insert!(%Task{
          project_id: project.id,
          title: "Bulk task #{i}: #{Enum.at(@lines, rem(i, length(@lines)))}",
          description: "Invented by the bulk measurement seed.",
          status: status,
          priority: Enum.at(~w(low medium medium high), rem(i, 4)),
          kind: Enum.at(~w(feature bug chore), rem(i, 3)),
          sponsor_user_id: sponsor.id,
          assignee_type: "agent",
          assignee_id: assignee.id,
          reported_by: @marker,
          inserted_at: ago.(age + 1),
          updated_at: ago.(age)
        })
      end

    user_p = fn u -> {"user", u.id, u.name} end
    agent_p = fn a -> {"agent", a.id, a.name} end

    add = fn space, members, age ->
      members
      |> Enum.uniq_by(fn {type, id, _} -> {type, id} end)
      |> Enum.each(fn {type, id, name} ->
        mode =
          if type == "user" and :erlang.phash2({space.id, id}, 20) == 7,
            do: "off",
            else: "mention"

        Repo.insert!(%Participant{
          space_id: space.id,
          participant_type: type,
          participant_id: id,
          display_name: name,
          attention_mode: mode,
          joined_at: ago.(age)
        })
      end)
    end

    space = fn attrs, age, archived? ->
      Repo.insert!(
        struct(
          Space,
          Map.merge(attrs, %{
            org_id: root_org.id,
            description: @marker,
            created_by: person.id,
            archived_at: if(archived?, do: ago.(1)),
            inserted_at: ago.(age),
            updated_at: ago.(age)
          })
        )
      )
    end

    # Execution spaces, one per new task. Name and slug are the task id with
    # the dashes stripped, as `Platform.Orchestration.ExecutionSpace` mints.
    pinned =
      tasks
      |> Enum.take(n_exec)
      |> Enum.with_index()
      |> Enum.reduce([], fn {task, i}, pins ->
        name = String.replace(task.id, "-", "")
        archived? = task.status == "done" and rem(i, 5) == 0
        age = 1 + rem(i * 37, @days - 1)

        s =
          space.(
            %{name: name, slug: name, kind: "execution", metadata: %{"task_id" => task.id}},
            age,
            archived?
          )

        person? = n_exec > 0 and rem(i * person_exec, n_exec) < person_exec

        members =
          [agent_p.(Enum.at(agents, rem(i, 12)))] ++
            if(rem(i, 3) == 0, do: [agent_p.(Enum.at(agents, rem(i + 5, 12)))], else: []) ++
            if(person?, do: [user_p.(person)], else: []) ++
            [
              user_p.(Enum.at(pool, rem(i, pool_n))),
              user_p.(Enum.at(pool, rem(i * 7 + 3, pool_n)))
            ] ++
            if(rem(i, 4) == 0, do: [user_p.(Enum.at(perf, rem(div(i, 4), 5)))], else: [])

        add.(s, members, age)

        if person? and not archived? and length(pins) < 8 and rem(i, 9) == 4,
          do: [task.id | pins],
          else: pins
      end)

    # A user's pins are keyed by email (`Platform.Tasks.ChatPins`).
    for task_id <- pinned do
      Repo.insert!(%ChatPin{
        task_id: task_id,
        participant_kind: "user",
        participant_id: person.email,
        pinned_by: person.email
      })
    end

    for j <- 0..(n_channels - 1) do
      nn = String.pad_leading(Integer.to_string(j + 1), 2, "0")

      s =
        space.(
          %{name: "Bulk channel #{nn}", slug: "bulk-ch-#{nn}", kind: "channel"},
          @days,
          j in [47, 48, 49, 58]
        )

      members =
        if(j < 50, do: [user_p.(person)], else: []) ++
          for(k <- 0..17, do: user_p.(Enum.at(pool, rem(j * 5 + k, pool_n)))) ++
          if(rem(j, 2) == 0, do: [user_p.(blocked)], else: []) ++
          if(j < 10, do: [user_p.(ten)], else: [])

      add.(s, members, @days)
    end

    for d <- 0..(n_dms - 1) do
      {a, b} =
        cond do
          d < 88 ->
            {user_p.(person), user_p.(Enum.at(all_users, d))}

          d < 100 ->
            {user_p.(person), agent_p.(Enum.at(agents, d - 88))}

          true ->
            i = rem(d - 100, pool_n)
            j = rem(i + 1 + div(d - 100, pool_n), pool_n)
            {user_p.(Enum.at(pool, i)), user_p.(Enum.at(pool, j))}
        end

      {type_a, id_a, _} = a
      {type_b, id_b, _} = b

      s =
        space.(
          %{
            kind: "dm",
            is_direct: true,
            dm_key: Platform.Chat.dm_pair_key({type_a, id_a}, {type_b, id_b})
          },
          1 + rem(d * 13, @days - 1),
          rem(d, 25) == 24
        )

      add.(s, [a, b], 1 + rem(d * 13, @days - 1))
    end

    for g <- 0..(n_groups - 1) do
      nn = String.pad_leading(Integer.to_string(g + 1), 2, "0")
      s = space.(%{name: "Bulk group #{nn}", kind: "group"}, 90, rem(g, 30) == 29)

      members =
        if(g < 30, do: [user_p.(person)], else: []) ++
          for(k <- 0..3, do: user_p.(Enum.at(pool, rem(g * 11 + k * 3, pool_n))))

      add.(s, members, 90)
    end

    for m <- 0..(n_meetings - 1) do
      nn = String.pad_leading(Integer.to_string(m + 1), 2, "0")

      s =
        space.(%{name: "Bulk meeting #{nn}", slug: "bulk-mtg-#{nn}", kind: "meeting"}, 60, false)

      members =
        if(m < 6, do: [user_p.(person)], else: []) ++
          for(k <- 0..2, do: user_p.(Enum.at(pool, rem(m * 17 + k * 5, pool_n))))

      add.(s, members, 60)
    end

    :built
  end

  # ── Messages ─────────────────────────────────────────────────────────────

  # Raw message counts per space, by kind, cycled over the space's position
  # within its kind. Small ones exist on purpose (never opened, under 10).
  defp raw_quota("execution", i),
    do: Enum.at([5, 20, 60, 150, 300, 500, 800, 1_500], rem(i, 8))

  defp raw_quota("channel", i), do: Enum.at([200, 1_000, 3_000, 8_000], rem(i, 4))
  defp raw_quota("dm", i), do: Enum.at([3, 8, 25, 60, 150, 400], rem(i, 6))
  defp raw_quota("group", i), do: Enum.at([6, 40, 200, 600], rem(i, 4))
  defp raw_quota(_meeting, i), do: Enum.at([4, 12, 50], rem(i, 3))

  defp fill_messages(cfg, person) do
    spaces =
      Repo.all(
        from(s in Space,
          where: s.description == ^@marker,
          order_by: [asc: s.kind, asc: s.inserted_at, asc: s.id],
          select: {s.id, s.kind}
        )
      )

    have =
      Repo.all(
        from(m in Message,
          join: s in Space,
          on: s.id == m.space_id,
          where: s.description == ^@marker,
          group_by: m.space_id,
          select: {m.space_id, count(m.id)}
        )
      )
      |> Map.new()

    have_bulk = have |> Map.values() |> Enum.sum()
    other = Repo.aggregate(Message, :count) - have_bulk
    bulk_target = max(cfg.messages - other, 0)

    raw =
      spaces
      |> Enum.group_by(fn {_id, kind} -> kind end)
      |> Enum.flat_map(fn {kind, list} ->
        list |> Enum.with_index() |> Enum.map(fn {{id, _}, i} -> {id, raw_quota(kind, i)} end)
      end)

    small = raw |> Enum.filter(fn {_, q} -> q <= 60 end) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    large = raw |> Enum.filter(fn {_, q} -> q > 60 end) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    factor = if large > 0, do: max(bulk_target - small, 0) / large, else: 0

    quota =
      Map.new(raw, fn {id, q} -> {id, if(q <= 60, do: q, else: round(q * factor))} end)

    quota_total = quota |> Map.values() |> Enum.sum()

    remaining =
      Enum.flat_map(quota, fn {id, q} ->
        List.duplicate(id, max(q - Map.get(have, id, 0), 0))
      end)

    if remaining == [] do
      :complete
    else
      :rand.seed(:exsss, {length(remaining), 1_070, 830})
      todo = remaining |> Enum.shuffle() |> Enum.take(cfg.stop_after)

      members =
        Repo.all(
          from(p in Participant,
            join: s in Space,
            on: s.id == p.space_id,
            where: s.description == ^@marker,
            select: {p.space_id, {p.id, p.participant_type, p.participant_id, p.display_name}}
          )
        )
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {id, list} -> {id, List.to_tuple(Enum.sort(list))} end)

      kinds = Map.new(spaces)

      # Invented time: the bulk's messages spread evenly over @days, ending
      # about a day before the structure was built (an hour after the newest
      # bulk space row's own invented time). The end is read back from those
      # rows, so a resumed run continues where the earlier runs stopped.
      t1 =
        Repo.one(from(s in Space, where: s.description == ^@marker, select: max(s.updated_at)))
        |> DateTime.to_unix(:millisecond)

      t1 = t1 + 3_600_000
      t0 = t1 - @days * 86_400_000
      step = max(div(t1 - t0, max(quota_total, 1)), 1)

      ctx = %{
        cfg: cfg,
        person: person,
        members: members,
        kinds: kinds,
        t0: t0,
        step: step
      }

      IO.puts(
        "bulk seed: #{have_bulk} of #{quota_total} bulk messages present, " <>
          "inserting #{length(todo)} in batches of #{cfg.batch}"
      )

      result =
        todo
        |> Enum.chunk_every(cfg.batch)
        |> Enum.reduce_while({have_bulk, %{}}, fn batch, {index, last_top} ->
          cond do
            stop_time?(cfg.stop_at) ->
              IO.puts("bulk seed: stop time #{cfg.stop_at} UTC reached at #{index} messages")
              {:halt, :stopped}

            true ->
              wait_for_io(cfg.io_max)
              last_top = insert_batch(batch, index, last_top, ctx)
              Process.sleep(cfg.pause_ms)
              done = index + length(batch)
              if rem(div(done, cfg.batch), 10) == 0, do: IO.puts("bulk seed: #{done} messages")
              {:cont, {done, last_top}}
          end
        end)

      cond do
        result == :stopped -> :partial
        length(todo) == length(remaining) -> :complete
        true -> :partial
      end
    end
  end

  defp stop_time?(nil), do: false
  defp stop_time?(""), do: false

  defp stop_time?(hhmm) do
    [h, m] = hhmm |> String.split(":") |> Enum.map(&String.to_integer/1)
    Time.compare(Time.utc_now(), Time.new!(h, m, 0)) != :lt
  end

  # The host's io pressure, read before each batch. Wait while it is high;
  # stop the run if it cannot be read (a write storm on a shared disk must
  # never go unwatched).
  defp wait_for_io(max) do
    case io_avg10() do
      {:ok, avg} when avg < max ->
        :ok

      {:ok, avg} ->
        IO.puts("bulk seed: io pressure avg10=#{avg}, waiting")
        Process.sleep(5_000)
        wait_for_io(max)

      :error ->
        raise "bulk seed stopped: /proc/pressure/io cannot be read"
    end
  end

  defp io_avg10 do
    with {:ok, text} <- File.read("/proc/pressure/io"),
         [line | _] <- String.split(text, "\n"),
         [_, value] <- Regex.run(~r/avg10=([0-9.]+)/, line),
         {avg, _} <- Float.parse(value) do
      {:ok, avg}
    else
      _ -> :error
    end
  end

  defp uuid7(ms) do
    <<a::12, _::4>> = :crypto.strong_rand_bytes(2)
    <<b::62, _::2>> = :crypto.strong_rand_bytes(8)

    <<u1::32, u2::16, u3::16, u4::16, u5::48>> =
      <<ms::big-48, 0b0111::4, a::12, 0b10::2, b::62>>

    [u1, u2, u3, u4, u5]
    |> Enum.zip([8, 4, 4, 4, 12])
    |> Enum.map_join("-", fn {int, pad} ->
      int |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(pad, "0")
    end)
  end

  defp insert_batch(batch, index, last_top, ctx) do
    {rows, threads, attachments, inbox, last_top_after} =
      batch
      |> Enum.with_index(index)
      |> Enum.reduce({[], [], [], [], last_top}, fn {space_id, i},
                                                    {rows, threads, atts, inbox, tops} ->
        ms = ctx.t0 + i * ctx.step
        at = DateTime.from_unix!(ms * 1_000, :microsecond)
        id = uuid7(ms)
        people = Map.fetch!(ctx.members, space_id)
        {pk, type, pid, name} = elem(people, :erlang.phash2({:author, i}, tuple_size(people)))
        kind = Map.fetch!(ctx.kinds, space_id)

        # A reply answers the newest top-level message an EARLIER batch left
        # in the space, so the parent row is already in the table. `tops`
        # holds, per space, {newest top-level id, parent to reply to, its
        # thread id}; the parent only moves at a batch boundary.
        {newest, parent_id, known_thread} = Map.get(tops, space_id, {nil, nil, nil})
        reply? = is_binary(parent_id) and :erlang.phash2({:thread, i}, 100) < 8

        {thread_id, threads, known_thread} =
          cond do
            not reply? ->
              {nil, threads, known_thread}

            is_binary(known_thread) ->
              {known_thread, threads, known_thread}

            true ->
              tid = uuid7(ms)

              thread = %{
                id: tid,
                space_id: space_id,
                parent_message_id: parent_id,
                metadata: %{},
                inserted_at: at,
                updated_at: at
              }

              {tid, [thread | threads], tid}
          end

        newest = if reply?, do: newest, else: id
        tops = Map.put(tops, space_id, {newest, parent_id, known_thread})

        row = %{
          id: id,
          space_id: space_id,
          thread_id: thread_id,
          participant_id: pk,
          content_type: "text",
          content: "#{i}. #{Enum.at(@lines, rem(i, length(@lines)))}",
          structured_content: %{},
          metadata: %{},
          deleted_at: if(:erlang.phash2({:deleted, i}, 1_000) < 15, do: at),
          log_only: kind == "execution" and type == "agent" and :erlang.phash2({:log, i}, 10) < 4,
          author_display_name: name,
          author_participant_type: type,
          author_agent_id: if(type == "agent", do: pid),
          author_user_id: if(type == "user", do: pid),
          inserted_at: at
        }

        atts =
          if :erlang.phash2({:attachment, i}, 10_000) < 155 do
            [
              %{
                id: uuid7(ms),
                space_id: space_id,
                message_id: id,
                uploaded_by_agent_id: if(type == "agent", do: pid),
                uploaded_by_user_id: if(type == "user", do: pid),
                filename: "bulk-#{i}.png",
                content_type: "image/png",
                byte_size: 20_000 + rem(i, 400_000),
                storage_key: "bulk-seed/#{i}.png",
                state: "ready",
                metadata: %{},
                inserted_at: at,
                updated_at: at
              }
              | atts
            ]
          else
            atts
          end

        inbox =
          if rem(i, 2_000) == 0 do
            [
              %{
                id: uuid7(ms),
                user_id: ctx.person.id,
                kind: "chat_mention",
                source_type: "chat_message",
                source_id: id,
                title: "Bulk mention #{i}",
                body: Enum.at(@lines, rem(i, length(@lines))),
                url: "/chat",
                read_at: if(rem(div(i, 2_000), 10) < 7, do: at),
                inserted_at: at
              }
              | inbox
            ]
          else
            inbox
          end

        {[row | rows], threads, atts, inbox, tops}
      end)

    # Replies point at a thread row, so threads go first; a thread's parent
    # is from an earlier batch (see above).
    insert_chunks(Thread, Enum.reverse(threads))
    insert_chunks(Message, Enum.reverse(rows))
    insert_chunks(Attachment, Enum.reverse(attachments))
    insert_chunks(Platform.Inbox.Item, Enum.reverse(inbox))

    # At the batch boundary the newest top-level message of each space
    # becomes the parent later replies answer. A space whose newest did not
    # move keeps its parent and that parent's thread.
    Map.new(last_top_after, fn
      {space_id, {newest, newest, thread}} -> {space_id, {newest, newest, thread}}
      {space_id, {newest, _parent, _thread}} -> {space_id, {newest, newest, nil}}
    end)
  end

  defp insert_chunks(_schema, []), do: :ok

  defp insert_chunks(schema, rows) do
    rows
    |> Enum.chunk_every(@statement_rows)
    |> Enum.each(fn chunk -> Repo.insert_all(schema, chunk, timeout: 120_000) end)
  end

  # ── Read cursors, reports ────────────────────────────────────────────────

  # One of four read states per person row, by a hash of the row: never
  # opened, read to the tip, part read, far behind. Execution spaces lean to
  # never opened (a sponsor is added and never looks).
  defp set_cursors(_person) do
    rows =
      Repo.all(
        from(p in Participant,
          join: s in Space,
          on: s.id == p.space_id,
          where: s.description == ^@marker and p.participant_type == "user",
          select: {p.id, p.space_id, p.participant_id, s.kind}
        )
      )

    Enum.each(rows, fn {pk, space_id, user_id, kind} ->
      c = :erlang.phash2({:state, space_id, user_id}, 100)
      k = :erlang.phash2({:offset, space_id, user_id}, 400)
      {never, tip, part} = if kind == "execution", do: {45, 70, 90}, else: {15, 60, 90}

      offset =
        cond do
          c < never -> nil
          c < tip -> 0
          c < part -> 1 + rem(k, 30)
          true -> 200 + k
        end

      case offset do
        nil ->
          Repo.query!(
            "UPDATE chat_participants SET last_read_message_id = NULL WHERE id = $1",
            [Ecto.UUID.dump!(pk)]
          )

        n ->
          Repo.query!(
            """
            UPDATE chat_participants SET last_read_message_id =
              (SELECT m.id FROM chat_messages m
                WHERE m.space_id = $1 AND m.thread_id IS NULL
                ORDER BY m.id DESC OFFSET $2 LIMIT 1)
            WHERE id = $3
            """,
            [Ecto.UUID.dump!(space_id), n, Ecto.UUID.dump!(pk)]
          )
      end
    end)
  end

  # 25 messages the measured person reported: the newest top-level message
  # of someone else in 25 of the person's bulk spaces.
  defp ensure_reports(person) do
    if Repo.exists?(from(r in ContentReport, where: r.reporter_user_id == ^person.id)) do
      :ok
    else
      space_ids =
        Repo.all(
          from(p in Participant,
            join: s in Space,
            on: s.id == p.space_id,
            where:
              s.description == ^@marker and p.participant_type == "user" and
                p.participant_id == ^person.id and s.kind in ["channel", "group", "execution"],
            order_by: [asc: p.id],
            select: p.space_id
          )
        )
        |> Enum.take_every(31)
        |> Enum.take(25)

      for space_id <- space_ids do
        message =
          Repo.one(
            from(m in Message,
              where:
                m.space_id == ^space_id and is_nil(m.thread_id) and is_nil(m.deleted_at) and
                  (is_nil(m.author_user_id) or m.author_user_id != ^person.id),
              order_by: [desc: m.id],
              limit: 1
            )
          )

        if message do
          Repo.insert!(%ContentReport{
            reporter_user_id: person.id,
            reported_user_id: message.author_user_id,
            reported_agent_id: message.author_agent_id,
            message_id: message.id,
            space_id: space_id,
            reason: "other",
            status: "open",
            message_excerpt: "bulk seed report"
          })
        end
      end

      :ok
    end
  end

  # ── Report ───────────────────────────────────────────────────────────────

  defp report(person) do
    count = fn queryable -> Repo.aggregate(queryable, :count) end
    by_kind = Repo.all(from(s in Space, group_by: s.kind, select: {s.kind, count(s.id)}))

    %{rows: person_rows} =
      Repo.query!(
        """
        SELECT s.kind, s.archived_at IS NOT NULL, p.last_read_message_id IS NULL, count(*)
          FROM chat_participants p JOIN chat_spaces s ON s.id = p.space_id
         WHERE p.participant_type = 'user' AND p.participant_id = $1
         GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
        """,
        [Ecto.UUID.dump!(person.id)]
      )

    %{rows: [[size]]} = Repo.query!("SELECT pg_database_size(current_database())")

    IO.puts(
      "bulk seed: spaces=#{count.(Space)} #{inspect(Enum.sort(by_kind))} " <>
        "archived=#{count.(from(s in Space, where: not is_nil(s.archived_at)))} " <>
        "messages=#{count.(Message)} threads=#{count.(Thread)} " <>
        "deleted=#{count.(from(m in Message, where: not is_nil(m.deleted_at)))} " <>
        "replies=#{count.(from(m in Message, where: not is_nil(m.thread_id)))} " <>
        "participants=#{count.(Participant)} tasks=#{count.(Task)} " <>
        "attachments=#{count.(Attachment)} inbox=#{count.(Platform.Inbox.Item)} " <>
        "users=#{count.(Platform.Accounts.User)} pins=#{count.(ChatPin)} " <>
        "blocks=#{count.(UserBlock)} reports=#{count.(ContentReport)} " <>
        "database_bytes=#{size}"
    )

    IO.puts(
      "bulk seed: measured person, {kind, archived, never_opened, rows}: " <>
        inspect(person_rows)
    )
  end
end

BackInAppBulkSeed.run()
