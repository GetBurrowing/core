defmodule Platform.Rollup.LimitsTest do
  @moduledoc """
  Task 01a23287 stage 1: a location admin's limits on the rollup feed.

  The space's NAME is a canary (its slug carries the same string, and a
  carried message's `url` carries the slug). The positive control is that
  the canary IS in the feed while the space is unlimited, so its absence
  under a limit is caused by the limit and not by a feed that never names
  spaces. Mutant killed: putting the space name into the limit header.
  """

  use Platform.DataCase, async: true

  alias Platform.Rollup.{Feed, Limits, RollupLimit}
  alias Platform.Rollup.RollupFixtures

  setup do
    n = System.unique_integer([:positive])
    name = "hr-notes-canary-#{n}"
    admin = RollupFixtures.user!("admin")
    member = RollupFixtures.user!("member")
    space = RollupFixtures.space!("channel", name: name, slug: name)
    message = space |> RollupFixtures.message!(member, "canary-hr-limited-#{n}") |> backdate()
    other = RollupFixtures.space!("channel")
    other |> RollupFixtures.message!(member, "canary-floor-ok-#{n}") |> backdate()

    %{
      n: n,
      name: name,
      admin: admin,
      member: member,
      space: space,
      message: message
    }
  end

  # An hour old, so a cursor taken "just now" excludes it by time alone.
  defp backdate(message) do
    message
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -3600, :second))
    |> Platform.Repo.update!()
  end

  defp encoded(cursor \\ nil),
    do: cursor |> Feed.build() |> Feed.encode() |> IO.iodata_to_binary()

  test "positive control: without a limit the space's name and message are in the feed", ctx do
    jsonl = encoded()
    assert jsonl =~ ctx.name
    assert jsonl =~ "canary-hr-limited-#{ctx.n}"
  end

  test "a space limit removes its messages, and the header never carries the space name", ctx do
    cursor = DateTime.add(DateTime.utc_now(), -1, :second)
    assert {:ok, %RollupLimit{} = limit} = Limits.set(ctx.admin, "space", ctx.space.id)

    jsonl = encoded()
    refute jsonl =~ "canary-hr-limited-#{ctx.n}"
    refute jsonl =~ ctx.name
    assert jsonl =~ "canary-floor-ok-#{ctx.n}"

    %{header: header} = Feed.build(cursor)

    assert [
             %{
               "category" => "space",
               "target_id" => target_id,
               "set_by" => set_by,
               "set_at" => set_at
             } = entry
           ] = header["limits"]

    assert target_id == ctx.space.id
    assert set_by == %{"display_name" => ctx.admin.name}
    assert set_at == DateTime.to_iso8601(limit.set_at)
    assert Map.keys(entry) |> Enum.sort() == ~w(category set_at set_by target_id)
    refute Jason.encode!(header) =~ ctx.name
  end

  test "a limit set inside the window emits a tombstone for the item it now withholds", ctx do
    cursor = DateTime.add(DateTime.utc_now(), -1, :second)
    {:ok, _} = Limits.set(ctx.admin, "space", ctx.space.id)

    %{items: items} = Feed.build(cursor)
    tombstone = Enum.find(items, &(&1["id"] == ctx.message.id))

    assert %{"kind" => "tombstone", "of" => "message", "body" => nil, "title" => nil} = tombstone
    assert tombstone["space"] == %{"id" => ctx.space.id}
    refute encoded(cursor) =~ ctx.name

    # With a ledger that never sent it, there is nothing to retract.
    %{items: narrowed} = Feed.build(cursor, sent_item_ids: [])
    refute Enum.any?(narrowed, &(&1["kind"] == "tombstone"))
  end

  test "a limit cleared inside the window resends what it had withheld", ctx do
    {:ok, limit} = Limits.set(ctx.admin, "space", ctx.space.id)
    refute encoded() =~ "canary-hr-limited-#{ctx.n}"

    cursor = DateTime.add(DateTime.utc_now(), -1, :second)
    # The message is older than the cursor; only the clear brings it back.
    {:ok, _} = Limits.clear(ctx.admin, limit)

    feed = encoded(cursor)
    assert feed =~ "canary-hr-limited-#{ctx.n}"
    refute feed =~ "canary-floor-ok-#{ctx.n}"
  end

  test "a category limit withholds the whole category", ctx do
    {:ok, _} = Limits.set(ctx.admin, "messages")
    jsonl = encoded()
    refute jsonl =~ "canary-hr-limited-#{ctx.n}"
    refute jsonl =~ "canary-floor-ok-#{ctx.n}"
  end

  test "set is idempotent while the limit is active", ctx do
    {:ok, first} = Limits.set(ctx.admin, "space", ctx.space.id)
    {:ok, second} = Limits.set(ctx.admin, "space", ctx.space.id)
    assert first.id == second.id
    assert length(Limits.active()) == 1
  end

  test "a non-admin is refused, and nothing is written", ctx do
    assert {:error, :forbidden} = Limits.set(ctx.member, "space", ctx.space.id)
    assert {:error, :forbidden} = Limits.set(nil, "messages")
    assert Limits.active() == []

    {:ok, limit} = Limits.set(ctx.admin, "messages")
    assert {:error, :forbidden} = Limits.clear(ctx.member, limit)
    assert [%{cleared_at: nil}] = Limits.active()
  end

  test "a space the feed never carries cannot be limited, and targets are validated", ctx do
    dm = RollupFixtures.space!("dm", is_direct: true)
    assert {:error, :not_a_channel} = Limits.set(ctx.admin, "space", dm.id)
    assert {:error, %Ecto.Changeset{}} = Limits.set(ctx.admin, "space", nil)
    assert {:error, %Ecto.Changeset{}} = Limits.set(ctx.admin, "journal", ctx.space.id)
    assert {:error, %Ecto.Changeset{}} = Limits.set(ctx.admin, "everything")
  end

  test "malformed ids are refused, not raised", ctx do
    assert {:error, :not_a_channel} = Limits.set(ctx.admin, "space", "not-a-uuid")
    assert {:error, %Ecto.Changeset{}} = Limits.set(ctx.admin, "journal", "not-a-uuid")
    assert {:error, :not_found} = Limits.clear(ctx.admin, "not-a-uuid")
    assert {:error, :not_found} = Limits.clear(ctx.admin, Ecto.UUID.generate())
    assert Limits.active() == []
  end
end
