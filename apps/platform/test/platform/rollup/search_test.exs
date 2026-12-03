defmodule Platform.Rollup.SearchTest do
  @moduledoc """
  Task 01a23287 stage 4: headquarters-local search over the rolled-up
  entries and the locations' channel messages. Every hit carries its
  sources, every answer the coverage line, and no curator call is made.

  `async: false`: the link state cache is node-wide.
  """

  use Platform.DataCase, async: false

  alias Platform.Rollup.{Curation, Entries, Intake, Link, Search}
  alias Platform.Rollup.RollupFixtures

  @a "0b7f1c4e-0000-4000-8000-0000000000e1"
  @b "0b7f1c4e-0000-4000-8000-0000000000e2"

  setup do
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)

    RollupFixtures.parent!([
      %{"install_id" => @a, "name" => "Location A", "base_url" => "http://loc-a.test"},
      %{"install_id" => @b, "name" => "Location B", "base_url" => "http://loc-b.test"}
    ])

    {:ok, _} =
      Intake.ingest(
        @a,
        RollupFixtures.feed_body([
          RollupFixtures.feed_item("page", "pa",
            title: "Opening checklist",
            url: "http://loc-a.test/org_memory/pa"
          ),
          RollupFixtures.feed_item("message", "ma",
            body: "canary-floor-ok the float was short",
            url: "http://loc-a.test/chat/floor"
          )
        ])
      )

    {:ok, _} =
      Intake.ingest(
        @b,
        RollupFixtures.feed_body([
          RollupFixtures.feed_item("page", "pb",
            title: "opening Checklist",
            url: "http://loc-b.test/org_memory/pb"
          )
        ])
      )

    Entries.apply_response(
      %{
        "curator_version" => "v1",
        "upserts" => [
          %{
            "key" => "opening-checklist",
            "title" => "Opening checklist",
            "sections" => [
              %{
                "source_item_ids" => ["pa"],
                "location_install_id" => @a,
                "body" => "Unlock the back door."
              },
              %{
                "source_item_ids" => ["pb"],
                "location_install_id" => @b,
                "body" => "Lights on, then the till."
              }
            ]
          }
        ],
        "deletes" => []
      },
      MapSet.new(),
      DateTime.utc_now()
    )

    test = self()

    Req.Test.stub(Curation, fn conn ->
      send(test, :curator_called)
      Req.Test.transport_error(conn, :econnrefused)
    end)

    :ok
  end

  test "an entry hit names every location it came from, with item links" do
    result = Search.search("till")

    assert result.total == 1
    assert [%{kind: "entry", title: "Opening checklist", sources: sources}] = result.hits

    assert sources == [
             %{
               location_name: "Location A",
               location_url: "http://loc-a.test",
               item_url: "http://loc-a.test/org_memory/pa"
             },
             %{
               location_name: "Location B",
               location_url: "http://loc-b.test",
               item_url: "http://loc-b.test/org_memory/pb"
             }
           ]

    assert result.coverage_line == "From all 2 locations."
    refute_received :curator_called
  end

  test "a title matches too, case-insensitively" do
    assert %{total: 1, hits: [%{kind: "entry"}]} = Search.search("OPENING")
  end

  test "a raw channel message is found with its source" do
    result = Search.search("canary-floor-ok")

    assert [%{kind: "message", snippet: snippet, sources: [source]}] = result.hits
    assert snippet =~ "canary-floor-ok"

    assert source == %{
             location_name: "Location A",
             location_url: "http://loc-a.test",
             item_url: "http://loc-a.test/chat/floor"
           }
  end

  test "pages that were never curated are not hits; LIKE wildcards are literal" do
    # The raw page bodies are not searched; only entries and messages are.
    assert Search.search("body-pa").total == 0
    assert Search.search("%").total == 0
    assert Search.search("_").total == 0
    assert Search.search("   ").total == 0
  end

  test "total counts every match; the limit caps the hits" do
    result = Search.search(query: "o", limit: 1)
    assert result.total == 2
    assert length(result.hits) == 1
  end

  test "the coverage line reports a gap" do
    Platform.Repo.insert!(%Platform.Rollup.ChildLimit{
      child_install_id: @b,
      category: "messages",
      set_by: "A. Admin",
      set_at: DateTime.utc_now()
    })

    assert Search.search("till").coverage_line ==
             "ⓘ Location B limits messages, so this may leave it out."
  end
end
