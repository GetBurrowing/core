defmodule Platform.Rollup.LinkTest do
  @moduledoc """
  Task 01a23287 stage 3: `Platform.Rollup.Link` holds the `rollup` value of
  Burrow Cloud's install link answer, and `Platform.Hosting.CloudLink`
  applies it after the gateway.

  The first test is the never-linked guarantee: `rollup: null` (or no
  `rollup` key) with nothing held writes NO vault row. Mutant killed:
  writing the vault row on null.

  Tokens are minted per run, so no token literal is committed; every
  assertion that a token is absent from `inspect/1` or a captured log has
  the positive control that the same token IS what the outbound accessor
  returns.

  `async: false`: the state cache is a node-wide `:persistent_term`.
  """

  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Platform.Hosting.{CloudLink, GatewayRoute}
  alias Platform.Repo
  alias Platform.Rollup.Link
  alias Platform.Vault.Credential

  @cloud "http://cloud.test"
  @hq "http://hq.test"
  @curator "http://curator.test/api/rollup/v1"

  setup context do
    Req.Test.set_req_test_to_shared(context)
    Link.reset_cache()
    GatewayRoute.reset_cache()

    on_exit(fn ->
      Link.reset_cache()
      GatewayRoute.reset_cache()
    end)

    :ok
  end

  defp token(prefix),
    do: prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp vault_rows do
    Repo.aggregate(from(c in Credential, where: c.slug == ^Link.vault_key()), :count)
  end

  defp gateway_off(rollup) do
    %{
      "agent_credits" => false,
      "support_credits" => false,
      "ai_usage_suspended" => false,
      "billing_mode" => "prepaid",
      "gateway" => nil,
      "rollup" => rollup
    }
  end

  defp child(status, token) do
    %{
      "role" => "child",
      "status" => status,
      "counterpart_name" => "Headquarters",
      "linked_by" => "operator",
      "linked_at" => "2026-12-01T00:00:00Z",
      "unlinked_by" => nil,
      "unlinked_at" => nil,
      "hq" => %{"feed_url" => @hq <> "/api/rollup/v1/feed", "token" => token}
    }
  end

  defp parent(status, token, children \\ []) do
    %{
      "role" => "parent",
      "status" => status,
      "curator" => %{"base_url" => @curator, "token" => token},
      "children" => children
    }
  end

  describe "a never-linked install" do
    test "rollup: null or no rollup key writes nothing and holds no state" do
      assert vault_rows() == 0

      assert {:ok, :none} = Link.apply_link(gateway_off(nil))
      assert {:ok, :none} = Link.apply_link(Map.delete(gateway_off(nil), "rollup"))
      assert {:ok, :none} = Link.apply_link(%{rollup: nil})

      assert vault_rows() == 0
      assert Link.state() == :none
      assert Link.role() == :none
      refute Link.licensed?()
      assert Link.child_feed_token() == nil
      assert Link.curator_token() == nil

      # Positive control: the same vault count sees a row once one is written.
      assert {:ok, {:child, _}} = Link.apply_link(gateway_off(child("linked", nil)))
      assert vault_rows() == 1
    end
  end

  describe "child" do
    test "a linked child holds the hq feed url and its token, which never shows" do
      brf = token("brf_")

      log =
        capture_log([level: :debug], fn ->
          assert {:ok, {:child, fp}} = Link.apply_link(gateway_off(child("linked", brf)))
          assert fp == Link.fingerprint(brf)
        end)

      assert {:child, state} = Link.state()
      assert state["status"] == "linked"
      assert state["hq"]["feed_url"] == @hq <> "/api/rollup/v1/feed"
      assert state["token_held"] == true
      assert state["token_fingerprint"] == Link.fingerprint(brf)

      # Positive control: the token IS held, for the outbound header only.
      assert Link.child_feed_token() == brf
      refute inspect(state) =~ brf
      refute inspect(Link.state()) =~ brf
      refute log =~ brf

      # The cloud stops sending the token once acked: the held one is kept.
      assert {:ok, {:child, nil}} = Link.apply_link(gateway_off(child("linked", nil)))
      assert Link.child_feed_token() == brf

      # A restart (cache gone) reads the same state back from the vault.
      Link.reset_cache()
      assert Link.child_feed_token() == brf
    end

    test "an unlinked child holds the record but no token to push with" do
      brf = token("brf_")
      {:ok, _} = Link.apply_link(gateway_off(child("linked", brf)))
      {:ok, _} = Link.apply_link(gateway_off(child("unlinked", nil)))

      assert {:child, %{"status" => "unlinked"}} = Link.state()
      assert Link.child_feed_token() == nil
    end

    test "null after a held state clears it" do
      {:ok, _} = Link.apply_link(gateway_off(child("linked", token("brf_"))))
      assert {:ok, :cleared} = Link.apply_link(gateway_off(nil))
      assert Link.state() == :none
      assert Link.child_feed_token() == nil
      assert {:ok, :none} = Link.apply_link(gateway_off(nil))
    end
  end

  describe "parent" do
    test "linked is licensed; lapsed is not; the curator token never shows" do
      brl = token("brl_")

      log =
        capture_log([level: :debug], fn ->
          assert {:ok, {:parent, fp}} = Link.apply_link(gateway_off(parent("linked", brl)))
          assert fp == Link.fingerprint(brl)
        end)

      assert {:parent, state} = Link.state()
      assert state["curator"]["base_url"] == @curator
      assert Link.licensed?()
      assert Link.curator_token() == brl
      refute inspect(state) =~ brl
      refute log =~ brl

      assert {:ok, {:parent, nil}} = Link.apply_link(gateway_off(parent("lapsed", nil)))
      assert {:parent, %{"status" => "lapsed"}} = Link.state()
      refute Link.licensed?()
      # Lapsed keeps the token: the curator, not core, refuses it.
      assert Link.curator_token() == brl
    end

    test "an unchanged answer writes nothing new" do
      {:ok, _} = Link.apply_link(gateway_off(parent("linked", nil)))
      {:parent, first} = Link.state()
      {:ok, _} = Link.apply_link(gateway_off(parent("linked", nil)))
      {:parent, second} = Link.state()
      assert first["applied_at"] == second["applied_at"]
    end

    test "a malformed rollup value is refused and changes nothing" do
      assert {:error, :malformed} = Link.apply_link(gateway_off(%{"role" => "sibling"}))
      assert {:error, :malformed} = Link.apply_link(gateway_off("yes"))
      assert Link.state() == :none
      assert vault_rows() == 0
    end
  end

  describe "through CloudLink" do
    defp cloud!(answer) do
      test = self()

      Req.Test.stub(CloudLink, fn conn ->
        case conn.request_path do
          "/api/installs/v1/link" ->
            Req.Test.json(conn, answer)

          "/api/installs/v1/link/ack" ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            send(test, {:ack, body})
            Plug.Conn.send_resp(conn, 204, "")
        end
      end)
    end

    defp start_link! do
      start_supervised!(
        {CloudLink, config: [url: @cloud, token: token("bcl_")], poll_ms: 3_600_000, name: nil}
      )
    end

    defp drain do
      receive do
        {:ack, _} -> drain()
      after
        0 -> :ok
      end
    end

    test "rollup: null polls, acks nothing for the rollup and writes no vault row" do
      cloud!(gateway_off(nil))
      pid = start_link!()
      assert {:ok, :off} = CloudLink.refresh(pid)
      assert {:ok, :off} = CloudLink.refresh(pid)
      refute_received {:ack, _}
      assert vault_rows() == 0
      assert Link.state() == :none
    end

    test "a new rollup token is applied and acked once by its sha256 prefix" do
      brf = token("brf_")
      cloud!(gateway_off(child("linked", brf)))
      pid = start_link!()
      assert {:ok, :off} = CloudLink.refresh(pid)

      assert_received {:ack, ack}

      assert Jason.decode!(ack) == %{
               "status" => "rollup_token_applied",
               "token_sha256_prefix" => Link.fingerprint(brf)
             }

      refute ack =~ brf
      drain()

      # The same token again (e.g. the ack was lost): no second ack.
      assert {:ok, :off} = CloudLink.refresh(pid)
      refute_received {:ack, _}
      assert Link.child_feed_token() == brf
    end

    test "a rollup failure never changes the gateway outcome" do
      cloud!(gateway_off(%{"role" => "sibling"}))
      pid = start_link!()

      log = capture_log(fn -> assert {:ok, :off} = CloudLink.refresh(pid) end)
      assert log =~ "[hosting] cloud_link rollup_malformed"
      assert Link.state() == :none
    end
  end
end
