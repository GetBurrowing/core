defmodule Platform.Rollup.LimitRemovalTest do
  @moduledoc """
  Task 01a23287 stage 4: what a location withdraws (a limit in its feed
  header, or a tombstone) leaves headquarters' rolled-up entries at once,
  with the curator DOWN. Core deletes every section that drew on a removed
  item and every entry left with no sections; no curator call is made.

  Mutant killed: calling the curator for a limit removal fails "a limited
  space's sections and entries disappear with the curator down" (the stub
  records the call and the test refutes it).

  `async: false`: the link state cache is node-wide.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{Curation, Entry, EntrySection, FeedItem, Intake, Link, Search}
  alias Platform.Rollup.RollupFixtures

  @child "0b7f1c4e-0000-4000-8000-0000000000d1"
  @space "0b7f1c4e-0000-4000-8000-00000000aaaa"

  setup do
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)
    RollupFixtures.parent!([%{"install_id" => @child}])
    :ok
  end

  defp ingest!(items, limits \\ []) do
    {:ok, _} = Intake.ingest(@child, RollupFixtures.feed_body(items, limits))
  end

  defp section(ids, body),
    do: %{"source_item_ids" => ids, "location_install_id" => @child, "body" => body}

  defp keys, do: from(e in Entry, order_by: e.key, select: e.key) |> Repo.all()

  defp canary_rows(canary) do
    pattern = "%#{canary}%"

    Repo.aggregate(from(s in EntrySection, where: ilike(s.body, ^pattern)), :count) +
      Repo.aggregate(from(f in FeedItem, where: ilike(f.body, ^pattern)), :count) +
      Repo.aggregate(from(e in Entry, where: ilike(e.title, ^pattern)), :count)
  end

  # Curate once with a working stub, then take the curator down: every
  # later call is recorded and refused.
  defp curate_then_take_down!(upserts) do
    Req.Test.stub(Curation, fn conn ->
      Req.Test.json(conn, %{"curator_version" => "v1", "upserts" => upserts, "deletes" => []})
    end)

    assert {:ok, %{batches: 1}} = Curation.curate_now()

    test = self()

    Req.Test.stub(Curation, fn conn ->
      send(test, :curator_called)
      Req.Test.transport_error(conn, :econnrefused)
    end)
  end

  test "a limited space's sections and entries disappear with the curator down" do
    n = System.unique_integer([:positive])
    canary = "canary-hr-limited-#{n}"

    ingest!([
      RollupFixtures.feed_item("page", "hr", title: "HR rota", body: canary, space: @space),
      RollupFixtures.feed_item("message", "m1", body: "#{canary} in chat", space: @space),
      RollupFixtures.feed_item("page", "open",
        title: "Opening checklist",
        body: "canary-floor-ok-#{n}"
      ),
      RollupFixtures.feed_item("page", "both", title: "Rota and opening", body: "shared")
    ])

    curate_then_take_down!([
      %{"key" => "hr-rota", "title" => "HR rota", "sections" => [section(["hr"], canary)]},
      %{
        "key" => "opening",
        "title" => "Opening checklist",
        "sections" => [section(["open"], "canary-floor-ok-#{n}")]
      },
      %{
        "key" => "mixed",
        "title" => "Mixed",
        "sections" => [section(["hr", "both"], "#{canary} and shared")]
      }
    ])

    # Positive control: everything is there before the limit.
    assert keys() == ["hr-rota", "mixed", "opening"]
    assert canary_rows(canary) > 0
    assert Search.search(canary).total > 0

    limit = %{
      "category" => "space",
      "target_id" => @space,
      "set_by" => %{"display_name" => "A. Admin"},
      "set_at" => "2026-12-02T00:00:00Z"
    }

    ingest!([], [limit])

    refute_received :curator_called
    assert keys() == ["opening"]
    assert canary_rows(canary) == 0
    assert Search.search(canary).total == 0
    assert Search.search("canary-floor-ok-#{n}").total > 0

    # The removed section's other item is queued again, so a working
    # curator can restore what it said.
    [both] = from(f in FeedItem, where: f.item_id == "both") |> Repo.all()
    assert both.curated_at == nil
    assert Curation.queued_count() == 1

    # While the curator is down, a curation attempt pauses and changes no
    # entry.
    assert {:paused, :unreachable} = Curation.curate_now()
    assert_received :curator_called
    assert keys() == ["opening"]
  end

  test "a tombstone removes the entry drawn only from that item, with the curator down" do
    ingest!([
      RollupFixtures.feed_item("page", "a", title: "A"),
      RollupFixtures.feed_item("page", "b", title: "B")
    ])

    curate_then_take_down!([
      %{"key" => "a", "title" => "A", "sections" => [section(["a"], "body a")]},
      %{"key" => "b", "title" => "B", "sections" => [section(["b"], "body b")]}
    ])

    assert keys() == ["a", "b"]

    ingest!([
      %{
        "kind" => "tombstone",
        "id" => "a",
        "of" => "page",
        "updated_at" => "2026-12-03T00:00:00Z"
      }
    ])

    refute_received :curator_called
    assert keys() == ["b"]
  end

  test "a category limit removes that category's sections" do
    ingest!([
      RollupFixtures.feed_item("journal_entry", "j1",
        title: "Journal, 2026-12-01",
        body: "journal text"
      ),
      RollupFixtures.feed_item("page", "p1", title: "Page", body: "page text")
    ])

    curate_then_take_down!([
      %{
        "key" => "journal",
        "title" => "Journal",
        "sections" => [section(["j1"], "journal text")]
      },
      %{"key" => "page", "title" => "Page", "sections" => [section(["p1"], "page text")]}
    ])

    ingest!([], [
      %{
        "category" => "journal",
        "target_id" => nil,
        "set_by" => %{"display_name" => "A"},
        "set_at" => "2026-12-02T00:00:00Z"
      }
    ])

    refute_received :curator_called
    assert keys() == ["page"]
  end

  test "another location's sections are untouched by this location's limit" do
    other = "0b7f1c4e-0000-4000-8000-0000000000d2"
    RollupFixtures.parent!([%{"install_id" => @child}, %{"install_id" => other}])

    ingest!([RollupFixtures.feed_item("page", "same-id", title: "Shared", space: @space)])

    {:ok, _} =
      Intake.ingest(
        other,
        RollupFixtures.feed_body([RollupFixtures.feed_item("page", "same-id", title: "Shared")])
      )

    curate_then_take_down!([
      %{
        "key" => "shared",
        "title" => "Shared",
        "sections" => [
          section(["same-id"], "mine"),
          %{"source_item_ids" => ["same-id"], "location_install_id" => other, "body" => "theirs"}
        ]
      }
    ])

    ingest!([], [
      %{
        "category" => "space",
        "target_id" => @space,
        "set_by" => %{"display_name" => "A"},
        "set_at" => "2026-12-02T00:00:00Z"
      }
    ])

    assert keys() == ["shared"]
    assert from(s in EntrySection, select: s.body) |> Repo.all() == ["theirs"]
  end
end
