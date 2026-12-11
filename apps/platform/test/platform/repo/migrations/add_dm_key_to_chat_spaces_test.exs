defmodule Platform.Repo.Migrations.AddDmKeyToChatSpacesTest do
  @moduledoc """
  Task 01a2627c-5d0b-7000-8a4a-39fc0b6932f2 stage 2: behavioural coverage of
  `20261211150000_add_dm_key_to_chat_spaces`.

  The suite migrates an EMPTY database, so the keeper backfill matches
  nothing there. This file seeds the pre-fix duplicate shape (three live DMs
  for one user/agent pair with messages at different times, one archived DM
  for the same pair, a user-to-user DM and a self-DM), runs the SHIPPED
  backfill SQL (`backfill_sql/0`) on the sandboxed connection, and reads every
  key back, asserting which rows were keyed AND which were not.

  The index itself is the one the suite's own migration run built, so the
  archived-frees-the-key and unarchive tests exercise its real predicate.
  `up/0` as a whole is not run here: `CREATE INDEX CONCURRENTLY` cannot run
  inside the sandbox transaction.
  """
  use Platform.DataCase, async: false

  alias Platform.Chat
  alias Platform.Chat.{Message, Participant, Space}
  alias Platform.Repo

  @migration Platform.Repo.Migrations.AddDmKeyToChatSpaces

  @migration_path Path.expand(
                    "../../../../priv/repo/migrations/" <>
                      "20261211150000_add_dm_key_to_chat_spaces.exs",
                    __DIR__
                  )

  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(@migration_path)
    :ok
  end

  @base ~U[2026-12-01 12:00:00.000000Z]

  defp at(seconds), do: DateTime.add(@base, seconds, :second)

  defp dm!(inserted_offset, opts \\ []) do
    Repo.insert!(%Space{
      kind: "dm",
      is_direct: true,
      archived_at: Keyword.get(opts, :archived_at),
      inserted_at: at(inserted_offset),
      updated_at: at(inserted_offset)
    })
  end

  defp seat!(space, type, id) do
    Repo.insert!(%Participant{
      space_id: space.id,
      participant_type: type,
      participant_id: id,
      role: "member",
      display_name: "row",
      joined_at: space.inserted_at
    })
  end

  defp pair_dm!(inserted_offset, {type_a, id_a}, {type_b, id_b}, opts \\ []) do
    space = dm!(inserted_offset, opts)
    pa = seat!(space, type_a, id_a)
    seat!(space, type_b, id_b)

    for offset <- Keyword.get(opts, :messages, []) do
      Repo.insert!(%Message{
        space_id: space.id,
        participant_id: pa.id,
        content_type: "text",
        content: "hello",
        inserted_at: at(offset)
      })
    end

    space
  end

  defp key(a, b), do: [a, b] |> Enum.sort() |> Enum.join(",")

  defp dm_key(%Space{id: id}), do: Repo.get!(Space, id).dm_key

  defp backfill!, do: Repo.query!(@migration.backfill_sql())

  defp seed do
    user = Ecto.UUID.generate()
    agent = Ecto.UUID.generate()
    other_user = Ecto.UUID.generate()
    u = {"user", user}
    a = {"agent", agent}

    # The newest space is NOT the keeper: the keeper is the one with the
    # latest message, so an inserted_at-first ranking picks the wrong row.
    older_busy = pair_dm!(0, u, a, messages: [100, 500])
    newer_quiet = pair_dm!(200, u, a, messages: [300])
    newest_empty = pair_dm!(400, u, a)
    archived = pair_dm!(600, u, a, archived_at: at(700), messages: [800])
    peer = pair_dm!(10, u, {"user", other_user})
    self_dm = dm!(20)
    seat!(self_dm, "user", user)

    %{
      pair_key: key("user:#{user}", "agent:#{agent}"),
      peer_key: key("user:#{user}", "user:#{other_user}"),
      keeper: older_busy,
      losers: [newer_quiet, newest_empty],
      archived: archived,
      peer: peer,
      self_dm: self_dm
    }
  end

  test "backfill keys only the latest-message DM of a pair and is idempotent" do
    s = seed()

    assert %{num_rows: 2} = backfill!()

    assert dm_key(s.keeper) == s.pair_key
    for loser <- s.losers, do: assert(dm_key(loser) == nil)
    assert dm_key(s.archived) == nil
    assert dm_key(s.peer) == s.peer_key
    # One participant row, not two: stays unkeyed, still found by the
    # participant-join lookup.
    assert dm_key(s.self_dm) == nil

    assert %{num_rows: 0} = backfill!()
    assert dm_key(s.keeper) == s.pair_key
    for loser <- s.losers, do: assert(dm_key(loser) == nil)
  end

  test "Chat.dm_pair_key/2 builds the same key as the SQL backfill" do
    user = Ecto.UUID.generate()
    agent = Ecto.UUID.generate()
    other = Ecto.UUID.generate()

    ua = pair_dm!(0, {"user", user}, {"agent", agent})
    uu = pair_dm!(0, {"user", other}, {"user", user})

    backfill!()

    assert dm_key(ua) == Chat.dm_pair_key({"user", user}, {"agent", agent})
    assert dm_key(ua) == Chat.dm_pair_key({"agent", agent}, {"user", user})
    assert dm_key(uu) == Chat.dm_pair_key({"user", user}, {"user", other})
    assert dm_key(uu) == Chat.dm_pair_key({"user", other}, {"user", user})
  end

  test "backfill keys an unkeyed pair with no messages by latest inserted_at, then id" do
    u = {"user", Ecto.UUID.generate()}
    a = {"agent", Ecto.UUID.generate()}
    older = pair_dm!(0, u, a)
    newer = pair_dm!(50, u, a)

    assert %{num_rows: 1} = backfill!()
    assert dm_key(newer) != nil
    assert dm_key(older) == nil
  end

  test "backfill deletes no space and moves no message" do
    s = seed()
    spaces = Repo.aggregate(Space, :count)
    messages = Repo.all(from(m in Message, select: {m.id, m.space_id}, order_by: m.id))

    backfill!()

    assert Repo.aggregate(Space, :count) == spaces
    assert Repo.all(from(m in Message, select: {m.id, m.space_id}, order_by: m.id)) == messages
    assert dm_key(s.keeper) == s.pair_key
  end

  test "an archived DM frees its key for a new live DM" do
    s = seed()
    backfill!()

    assert {:error, %Ecto.Changeset{}} =
             %Space{kind: "dm", is_direct: true, dm_key: s.pair_key}
             |> Space.changeset(%{})
             |> Repo.insert()

    {1, _} =
      Repo.update_all(from(x in Space, where: x.id == ^s.keeper.id),
        set: [archived_at: at(900)]
      )

    assert {:ok, %Space{}} =
             %Space{kind: "dm", is_direct: true, dm_key: s.pair_key}
             |> Space.changeset(%{})
             |> Repo.insert()
  end

  test "unarchiving a keyed DM while a live keyed DM holds the pair returns a changeset error" do
    s = seed()
    backfill!()

    {1, _} =
      Repo.update_all(from(x in Space, where: x.id == ^s.archived.id), set: [dm_key: s.pair_key])

    archived = Repo.get!(Space, s.archived.id)
    assert archived.archived_at != nil

    assert {:error, %Ecto.Changeset{errors: errors}} = Chat.unarchive_space(archived)
    assert Keyword.has_key?(errors, :dm_key)
    assert Repo.get!(Space, s.archived.id).archived_at != nil
  end
end
