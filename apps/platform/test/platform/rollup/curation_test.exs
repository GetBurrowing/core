defmodule Platform.Rollup.CurationTest do
  @moduledoc """
  Task 01a23287 stage 4: headquarters' calls to the curator, against a
  `Req.Test` stub of `curator_api` 1. Core stores what the curator returns.

  Mutant killed: dropping items on a curator error instead of queueing
  them fails "a lapse or an unreachable curator pauses and keeps the items
  queued; the next success drains the queue" (the queue count after the
  failures).

  `async: false`: the link state cache is node-wide.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{Curation, Entry, EntrySection, Feed, FeedItem, Intake, Link}
  alias Platform.Rollup.RollupFixtures

  @child "0b7f1c4e-0000-4000-8000-0000000000c1"

  setup do
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)
    :ok
  end

  defp ingest!(items, limits \\ []) do
    {:ok, _} = Intake.ingest(@child, RollupFixtures.feed_body(items, limits))
  end

  defp page(id, opts \\ []), do: RollupFixtures.feed_item("page", id, opts)

  # A stub that records each request and answers with `answer.(request)`.
  defp curator(answer) do
    test = self()

    Req.Test.stub(Curation, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)

      send(
        test,
        {:curate, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"), body}
      )

      case answer.(request) do
        {:status, status, json} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
        :down -> Req.Test.transport_error(conn, :econnrefused)
        json -> Req.Test.json(conn, json)
      end
    end)
  end

  defp section(ids, body),
    do: %{"source_item_ids" => ids, "location_install_id" => @child, "body" => body}

  defp ok(upserts, deletes \\ []),
    do: %{"curator_version" => "v1", "upserts" => upserts, "deletes" => deletes}

  defp entries do
    from(e in Entry, order_by: e.key) |> Repo.all()
  end

  defp bodies(key) do
    from(s in EntrySection,
      join: e in Entry,
      on: e.id == s.entry_id,
      where: e.key == ^key,
      order_by: s.position,
      select: s.body
    )
    |> Repo.all()
  end

  test "upserts and deletes are applied; the bearer is the brl_ token; context is sent" do
    [%{"install_id" => _}] = RollupFixtures.parent!([%{"install_id" => @child}])
    token = Link.curator_token()

    ingest!([
      page("p1", title: "Opening checklist"),
      page("p2", title: "Stale", url: "http://loc.test/p2")
    ])

    curator(fn _ ->
      ok([
        %{
          "key" => "opening-checklist",
          "title" => "Opening checklist",
          "sections" => [section(["p1"], "B1")]
        },
        %{"key" => "stale", "title" => "Stale", "sections" => [section(["p2"], "B2")]}
      ])
    end)

    assert {:ok, %{batches: 1, items: 2, upserts: 2}} = Curation.curate_now()

    assert_received {:curate, "/api/rollup/v1/curate", [auth], body}
    assert auth == "Bearer " <> token
    assert %{"curator_api" => 1, "items" => items, "context_entries" => []} = Jason.decode!(body)
    assert items |> Enum.map(& &1["id"]) |> Enum.sort() == ["p1", "p2"]
    assert Enum.all?(items, &(&1["location"]["install_id"] == @child))

    assert Enum.map(entries(), & &1.key) == ["opening-checklist", "stale"]
    assert Enum.all?(entries(), &(&1.curator_version == "v1"))
    assert bodies("stale") == ["B2"]
    [stale] = from(s in EntrySection, where: s.body == "B2") |> Repo.all()
    assert stale.sources == [%{"item_id" => "p2", "url" => "http://loc.test/p2"}]
    assert Curation.queued_count() == 0

    # A second batch: only the new item is sent, the stored entries ride as
    # context, and the answer's delete and whole-entry replace are applied.
    ingest!([page("p3", title: "Opening checklist")])

    curator(fn _ ->
      ok(
        [
          %{
            "key" => "opening-checklist",
            "title" => "Opening checklist",
            "sections" => [section(["p1", "p3"], "B1+B3")]
          }
        ],
        ["stale"]
      )
    end)

    assert {:ok, %{items: 1, upserts: 1, deletes: 1}} = Curation.curate_now()
    assert_received {:curate, _, _, body}
    request = Jason.decode!(body)
    assert Enum.map(request["items"], & &1["id"]) == ["p3"]

    assert request["context_entries"] |> Enum.map(& &1["key"]) |> Enum.sort() == [
             "opening-checklist",
             "stale"
           ]

    assert Enum.map(entries(), & &1.key) == ["opening-checklist"]
    assert bodies("opening-checklist") == ["B1+B3"]
  end

  test "a lapse or an unreachable curator pauses and keeps the items queued; the next success drains the queue" do
    RollupFixtures.parent!([%{"install_id" => @child}])
    ingest!([page("q1", title: "One"), page("q2", title: "Two")])
    assert Curation.status().paused_since == nil

    curator(fn _ -> {:status, 409, %{"error" => "rollup_lapsed"}} end)
    assert {:paused, :lapsed} = Curation.curate_now()
    first = Curation.status()
    assert %DateTime{} = first.paused_since
    assert first.paused_reason == "lapsed"
    assert Curation.queued_count() == 2
    assert entries() == []

    curator(fn _ -> :down end)
    assert {:paused, :unreachable} = Curation.curate_now()
    second = Curation.status()
    assert second.paused_since == first.paused_since
    assert second.failures == 2
    assert Curation.queued_count() == 2

    curator(fn %{"items" => items} ->
      ok(
        Enum.map(items, fn i ->
          %{
            "key" => i["id"],
            "title" => i["title"],
            "sections" => [section([i["id"]], i["body"])]
          }
        end)
      )
    end)

    assert {:ok, %{items: 2, upserts: 2}} = Curation.curate_now()
    assert Curation.queued_count() == 0
    assert Curation.status().paused_since == nil
    assert Curation.status().failures == 0
    assert Enum.map(entries(), & &1.key) == ["q1", "q2"]
  end

  test "backoff doubles from the base and is capped at an hour" do
    assert Curation.backoff_ms(1) == 30_000
    assert Curation.backoff_ms(2) == 60_000
    assert Curation.backoff_ms(3) == 120_000
    assert Curation.backoff_ms(40) == 60 * 60 * 1000
  end

  test "with no curator token, curation pauses without a call" do
    RollupFixtures.parent!([%{"install_id" => @child}], curator_token: nil)
    ingest!([page("t1")])
    curator(fn _ -> ok([]) end)

    assert {:paused, :no_token} = Curation.curate_now()
    refute_received {:curate, _, _, _}
    assert Curation.queued_count() == 1
  end

  test "the request carries no excluded canary; the channel canary is in it" do
    seed = RollupFixtures.seed_install!()
    body = nil |> Feed.build() |> Feed.encode() |> IO.iodata_to_binary()
    {:ok, _} = Intake.ingest(@child, body)
    RollupFixtures.parent!([%{"install_id" => @child}])
    curator(fn _ -> ok([]) end)

    assert {:ok, %{batches: 1}} = Curation.curate_now()
    assert_received {:curate, _, _, request}

    # Positive control: what the feed carries does reach the curator.
    assert request =~ seed.carried.channel_message
    assert request =~ seed.carried.org_page
    assert request =~ seed.carried.journal

    for {name, canary} <- seed.excluded do
      refute request =~ canary, "excluded class #{name} reached the curator"
    end
  end

  test "a section citing an item withdrawn during the call is not written back" do
    RollupFixtures.parent!([%{"install_id" => @child}])
    ingest!([page("w1", title: "Withdrawn"), page("w2", title: "Kept")])

    curator(fn _ ->
      # The location's tombstone lands while the curator is working.
      ingest!([
        %{
          "kind" => "tombstone",
          "id" => "w1",
          "of" => "page",
          "updated_at" => "2026-12-02T00:00:00Z"
        }
      ])

      ok([
        %{"key" => "withdrawn", "title" => "Withdrawn", "sections" => [section(["w1"], "gone")]},
        %{"key" => "kept", "title" => "Kept", "sections" => [section(["w2"], "here")]}
      ])
    end)

    assert {:ok, _} = Curation.curate_now()
    assert Enum.map(entries(), & &1.key) == ["kept"]
    refute Repo.exists?(from(s in EntrySection, where: s.body == "gone"))
  end

  test "only headquarters starts the worker" do
    name = :"curation_#{System.unique_integer([:positive])}"
    assert Curation.start_link(name: name) == :ignore
    assert Curation.curate_now() == :not_parent

    {:ok, _} =
      Link.apply_link(%{
        "rollup" => %{
          "role" => "child",
          "status" => "linked",
          "counterpart_name" => "Headquarters",
          "hq" => %{"feed_url" => "http://hq.test/api/rollup/v1/feed", "token" => nil}
        }
      })

    assert Curation.start_link(name: name) == :ignore
    assert Curation.curate_now() == :not_parent

    RollupFixtures.parent!([%{"install_id" => @child}])
    assert {:ok, pid} = Curation.start_link(name: name, first_curate_ms: 60_000)
    GenServer.stop(pid)
  end

  test "items of a location the link answer does not name are not sent" do
    RollupFixtures.parent!([%{"install_id" => @child}])

    {:ok, _} =
      Intake.ingest(
        "0b7f1c4e-0000-4000-8000-0000000000ff",
        RollupFixtures.feed_body([page("x1")])
      )

    curator(fn _ -> ok([]) end)

    assert {:ok, %{batches: 0}} = Curation.curate_now()
    refute_received {:curate, _, _, _}
    assert Repo.aggregate(from(f in FeedItem, where: is_nil(f.curated_at)), :count) == 1
  end
end
