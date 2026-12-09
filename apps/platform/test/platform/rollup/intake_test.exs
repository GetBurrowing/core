defmodule Platform.Rollup.IntakeTest do
  @moduledoc """
  Task 01a23287 stage 3: headquarters' intake, `POST /api/rollup/v1/feed`.

  Mutants killed:

    * accepting intake when the role is none: "on a never-linked install the
      route is the router's ordinary 404" (positive control: the same POST
      is accepted once the install is headquarters);
    * skipping the delete on a limit header: "a limit in the header deletes
      the items it covers" (positive control: they were stored before).

  `async: false`: the link state cache is node-wide.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{ChildLimit, FeedItem, Intake, Link}

  @path "/api/rollup/v1/feed"
  @child_a "0b7f1c4e-0000-4000-8000-00000000000a"
  @child_b "0b7f1c4e-0000-4000-8000-00000000000b"

  setup do
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)

    tokens = %{a: token(), b: token(), other_hq_child: token()}
    %{tokens: tokens}
  end

  defp token, do: "brf_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  defp sha(token), do: :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)

  defp parent!(tokens) do
    {:ok, _} =
      Link.apply_link(%{
        "rollup" => %{
          "role" => "parent",
          "status" => "linked",
          "curator" => %{"base_url" => "http://curator.test/api/rollup/v1", "token" => nil},
          "children" => [
            child_row(@child_a, "linked", tokens.a),
            child_row(@child_b, "unlinked", tokens.b)
          ]
        }
      })
  end

  defp child_row(id, status, token) do
    %{
      "install_id" => id,
      "name" => "Location #{String.last(id)}",
      "base_url" => "http://loc-#{String.last(id)}.test",
      "status" => status,
      "feed_token_sha256" => sha(token)
    }
  end

  defp header(limits \\ []) do
    %{
      "format" => "burrow-rollup-feed",
      "version" => 1,
      "install_id" => "loc",
      "install_name" => "Location",
      "base_url" => "http://loc-a.test",
      "generated_at" => "2026-12-02T00:00:00Z",
      "cursor_from" => nil,
      "cursor_to" => "2026-12-02T00:00:00Z",
      "limits" => limits,
      "never_sent" => []
    }
  end

  defp item(kind, id, opts \\ []) do
    %{
      "kind" => kind,
      "id" => id,
      "source_path" => "x/#{id}",
      "space" => opts[:space] && %{"id" => opts[:space]},
      "title" => opts[:title],
      "body" => opts[:body] || "body-#{id}",
      "author" => %{"display_name" => "Author"},
      "created_at" => "2026-12-01T00:00:00.000000Z",
      "updated_at" => opts[:updated_at] || "2026-12-01T00:00:00.000000Z",
      "url" => "http://loc-a.test/x/#{id}"
    }
  end

  defp tombstone(of, id) do
    %{"kind" => "tombstone", "of" => of, "id" => id, "updated_at" => "2026-12-02T00:00:00Z"}
  end

  defp jsonl(header, items) do
    Enum.map_join([header | items], "", &(Jason.encode!(&1) <> "\n"))
  end

  defp push_feed(token, body) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/x-ndjson")
    |> post(@path, body)
  end

  defp stored(child \\ @child_a) do
    from(f in FeedItem, where: f.child_install_id == ^child, order_by: f.item_id)
    |> Repo.all()
  end

  defp ids(rows), do: Enum.map(rows, & &1.item_id)

  describe "a never-linked install" do
    test "the route is the router's ordinary 404, identical to an unknown route", %{
      tokens: tokens
    } do
      body = jsonl(header(), [item("message", "m1")])
      assert Link.role() == :none

      ours = push_feed(tokens.a, body)

      unknown =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> tokens.a)
        |> put_req_header("content-type", "application/x-ndjson")
        |> post("/api/rollup/v1/no-such-route", body)

      assert ours.status == 404
      assert ours.status == unknown.status
      assert ours.resp_body == unknown.resp_body
      assert get_resp_header(ours, "content-type") == get_resp_header(unknown, "content-type")
      assert stored() == []

      # Positive control: the same POST is accepted once this install is
      # headquarters.
      parent!(tokens)
      assert push_feed(tokens.a, body).status == 200
      assert ids(stored()) == ["m1"]
    end

    test "a location install also answers 404", %{tokens: tokens} do
      {:ok, _} =
        Link.apply_link(%{
          "rollup" => %{"role" => "child", "status" => "linked", "hq" => %{"token" => nil}}
        })

      assert push_feed(tokens.a, jsonl(header(), [])).status == 404
    end
  end

  describe "headquarters" do
    setup %{tokens: tokens} do
      parent!(tokens)
      :ok
    end

    test "a good token stores the items", %{tokens: tokens} do
      body =
        jsonl(header(), [
          item("page", "p1", title: "Opening checklist"),
          item("journal_entry", "j1"),
          item("message", "m1", space: "s1")
        ])

      conn = push_feed(tokens.a, body)
      assert %{"status" => "accepted", "items" => 3} = json_response(conn, 200)

      rows = stored()
      assert ids(rows) == ["j1", "m1", "p1"]
      page = Enum.find(rows, &(&1.item_id == "p1"))
      assert page.title == "Opening checklist"
      assert page.author_name == "Author"
      assert Enum.find(rows, &(&1.item_id == "m1")).space_id == "s1"

      child = Intake.child(@child_a)
      assert child.last_received_at
      assert [%{"outcome" => "accepted"}] = child.recent_outcomes
    end

    test "a wrong token is 401 and stores nothing", %{tokens: _tokens} do
      conn = push_feed(token(), jsonl(header(), [item("message", "m1")]))
      assert json_response(conn, 401) == %{"error" => %{"code" => "unauthorized"}}
      assert Repo.all(FeedItem) == []
    end

    test "a token of another headquarters' child is 401", %{tokens: tokens} do
      conn = push_feed(tokens.other_hq_child, jsonl(header(), [item("message", "m1")]))
      assert json_response(conn, 401)
      assert Repo.all(FeedItem) == []
    end

    test "no bearer is 401", %{tokens: _tokens} do
      conn =
        build_conn()
        |> put_req_header("content-type", "application/x-ndjson")
        |> post(@path, jsonl(header(), []))

      assert json_response(conn, 401)
    end

    test "an unlinked child is 410 and stores nothing", %{tokens: tokens} do
      conn = push_feed(tokens.b, jsonl(header(), [item("message", "m1")]))
      assert json_response(conn, 410) == %{"error" => %{"code" => "unlinked"}}
      assert stored(@child_b) == []
      assert [%{"outcome" => "unlinked"}] = Intake.child(@child_b).recent_outcomes
    end

    test "a malformed body is 400", %{tokens: tokens} do
      assert json_response(push_feed(tokens.a, "not json\n"), 400)

      assert json_response(
               push_feed(tokens.a, Jason.encode!(%{"format" => "other"}) <> "\n"),
               400
             )
    end

    test "replay is a no-op; a newer updated_at replaces", %{tokens: tokens} do
      body = jsonl(header(), [item("message", "m1", body: "first")])
      assert %{"items" => 1} = json_response(push_feed(tokens.a, body), 200)
      [before] = stored()

      assert %{"items" => 0} = json_response(push_feed(tokens.a, body), 200)
      [after_replay] = stored()
      assert after_replay == before

      newer =
        jsonl(header(), [
          item("message", "m1", body: "second", updated_at: "2026-12-01T01:00:00.000000Z")
        ])

      assert %{"items" => 1} = json_response(push_feed(tokens.a, newer), 200)
      assert [%{body: "second"}] = stored()
    end

    test "a tombstone deletes the item", %{tokens: tokens} do
      push_feed(tokens.a, jsonl(header(), [item("message", "m1"), item("message", "m2")]))
      # Positive control: both were stored.
      assert ids(stored()) == ["m1", "m2"]

      push_feed(tokens.a, jsonl(header(), [tombstone("message", "m1")]))
      assert ids(stored()) == ["m2"]
    end

    test "a limit in the header deletes the items it covers", %{tokens: tokens} do
      push_feed(
        tokens.a,
        jsonl(header(), [
          item("message", "hr1", space: "space-hr"),
          item("page", "hrp", space: "space-hr"),
          item("message", "floor1", space: "space-floor"),
          item("journal_entry", "j1")
        ])
      )

      # Positive control: everything was stored before the limit.
      assert ids(stored()) == ["floor1", "hr1", "hrp", "j1"]

      limits = [
        %{
          "category" => "space",
          "target_id" => "space-hr",
          "set_by" => %{"display_name" => "Admin"},
          "set_at" => "2026-12-02T00:00:00Z"
        },
        %{
          "category" => "journal",
          "target_id" => nil,
          "set_by" => %{"display_name" => "Admin"},
          "set_at" => "2026-12-02T00:00:00Z"
        }
      ]

      conn = push_feed(tokens.a, jsonl(header(limits), []))
      assert %{"deleted" => 3} = json_response(conn, 200)
      assert ids(stored()) == ["floor1"]

      assert [
               %ChildLimit{category: "journal", target_id: nil, set_by: "Admin"},
               %ChildLimit{category: "space", target_id: "space-hr"}
             ] = Intake.child_limits(@child_a)

      # The header's limits replace the held set.
      push_feed(tokens.a, jsonl(header([]), []))
      assert Intake.child_limits(@child_a) == []
    end

    test "a location's real feed is accepted end to end", %{tokens: tokens} do
      seed = Platform.Rollup.RollupFixtures.seed_install!()
      body = nil |> Platform.Rollup.Feed.build() |> Platform.Rollup.Feed.encode()

      conn = push_feed(tokens.a, IO.iodata_to_binary(body))
      assert %{"status" => "accepted"} = json_response(conn, 200)

      bodies = Enum.map(stored(), & &1.body)
      assert seed.carried.channel_message in bodies
      for {_name, canary} <- seed.excluded, do: refute(Enum.any?(bodies, &(&1 =~ canary)))
    end

    test "raw items older than the retention window are purged", %{tokens: tokens} do
      push_feed(tokens.a, jsonl(header(), [item("message", "m1")]))
      [row] = stored()

      later = DateTime.add(row.received_at, Intake.retention_days() * 86_400 + 1, :second)
      before = DateTime.add(row.received_at, Intake.retention_days() * 86_400 - 1, :second)

      assert Intake.purge(before) == 0
      assert Intake.purge(later) == 1
      assert stored() == []
    end
  end
end
