defmodule Platform.Rollup.LedgerTest do
  @moduledoc """
  Task 01a23287 stage 3: the location's ledger is its literal record of what
  it sent. The export of a batch is byte-equal to the body headquarters
  received (captured at the `Req.Test` stub, not rebuilt), and it parses as
  feed v1.

  `async: false`: the push goes through the shared link state and stub.
  """

  use Platform.DataCase, async: false

  alias Platform.Rollup.{Feed, Ledger, Link, Pusher, RollupFixtures, SentBatch}

  setup context do
    Req.Test.set_req_test_to_shared(context)
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)
    :ok
  end

  defp linked_child! do
    token = "brf_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    {:ok, _} =
      Link.apply_link(%{
        "rollup" => %{
          "role" => "child",
          "status" => "linked",
          "hq" => %{"feed_url" => "http://hq.test/api/rollup/v1/feed", "token" => token}
        }
      })
  end

  defp capture_hq! do
    test = self()

    Req.Test.stub(Pusher, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, body})
      Req.Test.json(conn, %{status: "accepted"})
    end)
  end

  test "the export of a batch is byte-equal to what was POSTed" do
    linked_child!()
    seed = RollupFixtures.seed_install!()
    capture_hq!()

    assert Pusher.push_now() == :accepted
    assert_received {:posted, posted}
    # Positive control: the POSTed body is a real feed carrying the canary.
    assert posted =~ seed.carried.channel_message

    batch = Ledger.latest()
    assert {:ok, exported} = Ledger.export(batch)
    assert exported == posted
    assert {:ok, ^posted} = Ledger.export(batch.id)
    assert Ledger.export("not-a-batch-id") == {:error, :not_found}

    [header | items] = exported |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert Map.keys(header) |> Enum.sort() == Enum.sort(Feed.header_keys())
    assert length(items) == batch.item_count
  end

  test "export(:all) is every accepted batch's bytes, oldest first" do
    linked_child!()
    capture_hq!()
    assert Pusher.push_now() == :accepted
    assert_received {:posted, first}
    RollupFixtures.seed_install!()
    assert Pusher.push_now() == :accepted
    assert_received {:posted, second}

    assert {:ok, all} = Ledger.export(:all)
    assert all == first <> second
  end

  test "sent_item_ids reads back what headquarters accepted" do
    linked_child!()
    capture_hq!()
    RollupFixtures.seed_install!()
    assert Pusher.push_now() == :accepted
    assert_received {:posted, posted}

    ids =
      posted
      |> String.split("\n", trim: true)
      |> Enum.drop(1)
      |> Enum.map(&Jason.decode!(&1)["id"])
      |> MapSet.new()

    assert MapSet.size(ids) > 0
    assert Ledger.sent_item_ids() == ids
  end

  test "rows older than 90 days are purged; younger ones stay" do
    now = DateTime.utc_now()
    old = DateTime.add(now, -90 * 86_400 - 1, :second)
    young = DateTime.add(now, -90 * 86_400 + 60, :second)

    {:ok, _} = Ledger.record(%{outcome: "accepted", body: "x\n", sent_at: old})
    {:ok, kept} = Ledger.record(%{outcome: "accepted", body: "y\n", sent_at: young})

    assert Ledger.purge(now) == 1
    assert [%SentBatch{id: id}] = Platform.Repo.all(SentBatch)
    assert id == kept.id
  end
end
