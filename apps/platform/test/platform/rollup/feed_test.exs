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

  Stage 3 (a review finding): pages are read through
  `Platform.Org.Wiki.list_pages_updated_since/2` with `readers:
  :unrestricted`. Dropping that filter fails "a page with readers: admins
  never appears in the feed", whose positive control is an identical page
  without the key.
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

  test "a page with readers: admins never appears in the feed, on any read path" do
    n = System.unique_integer([:positive])
    admin = RollupFixtures.user!("admin")

    RollupFixtures.page!(
      "org/page/hr/rota-#{n}.md",
      "canary-readers-admins-#{n}",
      %{"readers" => ["admins"]}
    )

    RollupFixtures.page!("org/page/hr/open-#{n}.md", "canary-readers-open-#{n}")

    # Positive control: the same page without `readers:` IS carried, on the
    # whole-history read and on a cursor read.
    cursor = DateTime.add(DateTime.utc_now(), -60, :second)
    assert encoded() =~ "canary-readers-open-#{n}"
    assert encoded(cursor) =~ "canary-readers-open-#{n}"

    refute encoded() =~ "canary-readers-admins-#{n}"
    refute encoded(cursor) =~ "canary-readers-admins-#{n}"

    # The resend path: clearing a pages limit re-reads every page, whatever
    # its age. The open page comes back; the restricted one still does not.
    {:ok, limit} = Platform.Rollup.Limits.set(admin, "pages")
    refute encoded() =~ "canary-readers-open-#{n}"
    since_limit = DateTime.add(DateTime.utc_now(), -1, :millisecond)
    {:ok, _} = Platform.Rollup.Limits.clear(admin, limit)

    resent = encoded(since_limit)
    assert resent =~ "canary-readers-open-#{n}"
    refute resent =~ "canary-readers-admins-#{n}"
  end
end
