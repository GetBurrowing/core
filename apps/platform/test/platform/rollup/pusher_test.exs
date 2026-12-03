defmodule Platform.Rollup.PusherTest do
  @moduledoc """
  Task 01a23287 stage 3: a location pushes its feed to its headquarters
  install; nothing else ever starts the pusher.

  Mutant killed: starting the pusher for a parent ("a parent or a
  never-linked install does not start", whose positive control is that a
  linked child does).

  `async: false`: the link state cache is node-wide and the pusher's HTTP
  goes to a shared `Req.Test` stub.
  """

  use Platform.DataCase, async: false

  alias Platform.Rollup.{Ledger, Link, Pusher, RollupFixtures, SentBatch}

  @feed_url "http://hq.test/api/rollup/v1/feed"

  setup context do
    Req.Test.set_req_test_to_shared(context)
    Link.reset_cache()
    on_exit(fn -> Link.reset_cache() end)
    :ok
  end

  defp token(prefix),
    do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp link!(rollup), do: {:ok, _} = Link.apply_link(%{"rollup" => rollup})

  defp child!(status, token) do
    link!(%{
      "role" => "child",
      "status" => status,
      "counterpart_name" => "Headquarters",
      "hq" => %{"feed_url" => @feed_url, "token" => token}
    })
  end

  defp parent! do
    link!(%{
      "role" => "parent",
      "status" => "linked",
      "curator" => %{"base_url" => "http://curator.test/api/rollup/v1", "token" => nil},
      "children" => []
    })
  end

  # Every POST to headquarters, as a message; answers with `status`.
  defp hq!(status \\ 200) do
    test = self()

    Req.Test.stub(Pusher, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test,
        {:push, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
         Plug.Conn.get_req_header(conn, "content-type"), body}
      )

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{status: "ok"})
    end)
  end

  describe "who starts it" do
    test "a parent or a never-linked install does not start; a linked child does" do
      assert Link.role() == :none
      assert Pusher.start_link(name: nil) == :ignore

      parent!()
      assert Link.role() == :parent
      assert Pusher.start_link(name: nil) == :ignore

      # Positive control: the same call starts for a child.
      child!("linked", token("brf_"))
      hq!()
      pid = start_supervised!({Pusher, name: nil, first_push_ms: 3_600_000})
      assert is_pid(pid)
    end
  end

  describe "push_now/1" do
    test "a linked child POSTs its feed to hq.feed_url with its brf_ bearer and records it" do
      brf = token("brf_")
      child!("linked", brf)
      seed = RollupFixtures.seed_install!()
      hq!()

      assert Pusher.push_now() == :accepted

      assert_received {:push, "/api/rollup/v1/feed", ["Bearer " <> ^brf], [type], body}
      assert type =~ "application/x-ndjson"
      assert body =~ seed.carried.channel_message
      for {_name, canary} <- seed.excluded, do: refute(body =~ canary)

      assert %SentBatch{outcome: "accepted", cursor_from: nil} = batch = Ledger.latest()
      assert batch.item_count == length(String.split(body, "\n", trim: true)) - 1
      assert Ledger.cursor() == batch.cursor_to
    end

    test "the next push starts from the last accepted cursor; a refused one is resent" do
      child!("linked", token("brf_"))
      hq!(200)
      assert Pusher.push_now() == :accepted
      first = Ledger.latest()

      hq!(401)
      assert Pusher.push_now() == :unauthorized
      refused = Ledger.latest()
      assert refused.outcome == "unauthorized"
      assert DateTime.compare(refused.cursor_from, first.cursor_to) == :eq

      hq!(200)
      assert Pusher.push_now() == :accepted
      assert DateTime.compare(Ledger.latest().cursor_from, first.cursor_to) == :eq
    end

    test "410 is recorded as unlinked; an unreachable hq as unreachable" do
      child!("linked", token("brf_"))
      hq!(410)
      assert Pusher.push_now() == :unlinked

      Req.Test.stub(Pusher, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      assert Pusher.push_now() == :unreachable
      assert Ledger.latest().outcome == "unreachable"
    end

    test "an unlinked child sends nothing and records not_sending once" do
      child!("linked", token("brf_"))
      child!("unlinked", nil)
      hq!()

      assert Pusher.push_now() == :not_sending
      assert Pusher.push_now() == :not_sending
      refute_received {:push, _, _, _, _}

      assert [%SentBatch{outcome: "not_sending", body_gz: nil}] = Platform.Repo.all(SentBatch)
    end

    test "a never-linked install sends nothing and records nothing" do
      hq!()
      assert Pusher.push_now() == :not_sending
      refute_received {:push, _, _, _, _}
      assert Platform.Repo.all(SentBatch) == []
    end
  end
end
