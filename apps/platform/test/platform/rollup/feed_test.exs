defmodule Platform.Rollup.FeedTest do
  @moduledoc """
  Task 01a23287 stage 1: the feed carries only its allow-listed sources.

  One fixture install holds a row of every class the feed must never carry,
  each with its own canary, plus the three classes it must carry. The
  exclusion assertions scan the ENCODED JSONL, so a canary that reaches any
  field of any line fails. The positive control (the channel message, org
  page and journal canaries DO appear) is what makes the exclusions mean
  something: without it, an empty feed would pass.

  Mutants this file kills (stage 1 spec): dropping `is_direct == false` from
  `Platform.Chat.rollup_eligible_spaces_query/0` lets `dm_disguised` through;
  letting `:private` routing pass lets `private_note` through.
  """

  use Platform.DataCase, async: true

  alias Platform.Rollup.Feed
  alias Platform.Rollup.RollupFixtures

  setup do
    %{seed: RollupFixtures.seed_install!()}
  end

  defp encoded(cursor \\ nil, opts \\ []) do
    cursor |> Feed.build(opts) |> Feed.encode() |> IO.iodata_to_binary()
  end

  test "positive control: the channel message, org page and journal canaries appear", %{
    seed: seed
  } do
    jsonl = encoded()

    for {name, canary} <- seed.carried do
      assert jsonl =~ canary, "carried class #{name} is missing from the feed"
    end
  end

  test "no excluded canary appears anywhere in the encoded feed", %{seed: seed} do
    jsonl = encoded()

    for {name, canary} <- seed.excluded do
      refute jsonl =~ canary, "excluded class #{name} leaked into the feed"
    end
  end

  test "every line is JSON; line 1 is the header, the rest are items" do
    [header | items] = encoded() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

    assert header["format"] == "burrow-rollup-feed"
    assert header["version"] == 1
    assert Map.keys(header) |> Enum.sort() == Enum.sort(Feed.header_keys())
    assert header["never_sent"] == Feed.never_sent()
    assert header["limits"] == []

    kinds = items |> Enum.map(& &1["kind"]) |> Enum.uniq() |> Enum.sort()
    assert kinds == ["journal_entry", "message", "page"]

    for item <- items do
      assert Map.keys(item) |> Enum.sort() == Enum.sort(Feed.item_keys())
    end
  end

  test "items carry a display name and never an email", %{seed: seed} do
    jsonl = encoded()
    assert jsonl =~ seed.user.name
    refute jsonl =~ seed.user.email
  end

  test "the cursor bounds what is carried", %{seed: seed} do
    later = DateTime.add(DateTime.utc_now(), 60, :second)
    jsonl = encoded(later, now: DateTime.add(later, 60, :second))

    for {_name, canary} <- seed.carried, do: refute(jsonl =~ canary)

    message = RollupFixtures.message!(seed.channel, seed.user, "canary-after-cursor")

    after_jsonl = encoded(DateTime.add(message.inserted_at, -1, :microsecond))
    assert after_jsonl =~ "canary-after-cursor"
    refute after_jsonl =~ seed.carried.org_page
  end

  test "a message deleted inside the window becomes a tombstone without its body", %{seed: seed} do
    message = RollupFixtures.message!(seed.channel, seed.user, "canary-to-delete")
    cursor = DateTime.add(DateTime.utc_now(), -1, :second)

    message
    |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
    |> Platform.Repo.update!()

    %{items: items} = Feed.build(cursor)
    tombstone = Enum.find(items, &(&1["id"] == message.id))

    assert tombstone["kind"] == "tombstone"
    assert tombstone["of"] == "message"
    assert tombstone["body"] == nil
    refute encoded(cursor) =~ "canary-to-delete"
  end
end
