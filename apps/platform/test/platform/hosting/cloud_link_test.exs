defmodule Platform.Hosting.CloudLinkTest do
  @moduledoc """
  `Platform.Hosting.CloudLink` (task 01a22918 stage 1) against a `Req.Test`
  stub of Burrow Cloud: on -> off -> on cycles, acknowledgements that carry
  a sha256 prefix and never the token, and a cloud that is down or answers
  404 keeping the last applied state, including across a restart.

  `async: false`: the link runs in its own process (shared Req.Test and DB
  sandbox modes), and the route cache is node-wide.
  """

  use Platform.DataCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.GatewayRoute

  @stub CloudLink
  @cloud "https://cloud.link.test"
  @link_token "link-token-cloud-link-test-7a6b5c"
  @token "bgw_cloud-link-test-token-1f2e3d"
  @rotated "bgw_cloud-link-test-token-rotated"
  @gateway "https://cloud.link.test/api/gateway/v1"
  @own "https://own-stt.link.test/v1"
  @own_key "own-stt-key-link-test-4d3c2b"

  setup context do
    Req.Test.set_req_test_to_shared(context)
    saved = Application.fetch_env(:platform, :meetings_stt_customer)
    Application.delete_env(:platform, :meetings_stt_customer)
    GatewayRoute.reset_cache()

    on_exit(fn ->
      case saved do
        {:ok, value} -> Application.put_env(:platform, :meetings_stt_customer, value)
        :error -> Application.delete_env(:platform, :meetings_stt_customer)
      end

      GatewayRoute.reset_cache()
    end)

    :ok
  end

  # The cloud's answer for the next poll, and every ack it receives, as
  # messages to the test process.
  defp cloud!(answer_fun) do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      send(test, {:auth, Plug.Conn.get_req_header(conn, "authorization")})

      case conn.request_path do
        "/api/installs/v1/link" ->
          answer_fun.(conn)

        "/api/installs/v1/link/ack" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:ack, body})
          Req.Test.json(conn, %{ok: true})
      end
    end)
  end

  defp answering(link), do: cloud!(fn conn -> Req.Test.json(conn, link) end)

  defp link(on?, token) do
    %{
      agent_credits: on?,
      support_credits: on?,
      ai_usage_suspended: false,
      gateway: %{base_url: @gateway, token: token}
    }
  end

  defp start_link! do
    # A long poll interval: each test drives polls through refresh/1 (the
    # boot poll runs first and is drained by the caller's first refresh).
    pid =
      start_supervised!(
        {CloudLink, config: [url: @cloud, token: @link_token], poll_ms: 3_600_000, name: nil}
      )

    pid
  end

  defp drain do
    receive do
      {:ack, _} -> drain()
      {:auth, _} -> drain()
    after
      0 -> :ok
    end
  end

  test "unlinked (no url or no token): start_link ignores" do
    assert CloudLink.start_link(config: []) == :ignore
    assert CloudLink.start_link(config: [url: @cloud]) == :ignore
    assert CloudLink.start_link(config: [token: @link_token]) == :ignore
  end

  test "a self-host or team install (no link config) runs no link and makes no HTTP to the cloud" do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      send(test, {:cloud_call, conn.request_path}) && Req.Test.json(conn, %{})
    end)

    assert Application.get_env(:platform, :burrow_cloud_link) == nil
    refute CloudLink.configured?()
    assert Process.whereis(CloudLink) == nil
    assert CloudLink.start_link() == :ignore
    assert CloudLink.refresh() == {:error, :not_linked}
    refute_received {:cloud_call, _}
  end

  test "polls with the link token as bearer" do
    answering(link(false, nil))
    pid = start_link!()
    assert {:ok, :off} = CloudLink.refresh(pid)
    assert_received {:auth, ["Bearer " <> @link_token]}
  end

  test "on -> off -> on: store, drop, store; the ack carries a sha256 prefix, never the token" do
    answering(link(true, @token))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}

    assert_received {:ack, ack}

    assert Jason.decode!(ack) == %{
             "status" => "token_applied",
             "token_sha256_prefix" => GatewayRoute.fingerprint(@token)
           }

    refute ack =~ @token
    drain()

    # The same token again: no second ack.
    assert {:ok, :stored} = CloudLink.refresh(pid)
    refute_received {:ack, _}

    answering(link(false, nil))
    assert {:ok, :off} = CloudLink.refresh(pid)
    assert GatewayRoute.current() == :none

    answering(link(true, @rotated))
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert GatewayRoute.resolve() == {:gateway, @gateway, @rotated}
    assert_received {:ack, ack2}
    assert Jason.decode!(ack2)["token_sha256_prefix"] == GatewayRoute.fingerprint(@rotated)
    refute ack2 =~ @rotated
  end

  test "off drops the token and the route" do
    answering(link(true, @token))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert {:gateway, _} = GatewayRoute.current()

    # Burrow Cloud still echoes a token, but credits are off: it is dropped.
    answering(link(false, @token))
    assert {:ok, :off} = CloudLink.refresh(pid)
    assert GatewayRoute.current() == :none
    refute GatewayRoute.entitlement().token_held

    GatewayRoute.reset_cache()
    assert GatewayRoute.current() == :none
  end

  test "credits on, no token sent and none held: acks token_missing" do
    answering(link(true, nil))
    pid = start_link!()
    assert {:ok, :token_missing} = CloudLink.refresh(pid)
    assert_received {:ack, ack}
    assert Jason.decode!(ack) == %{"status" => "token_missing"}
    assert GatewayRoute.current() == :none
  end

  test "a 404 and a timeout keep the last applied state and log a code" do
    answering(link(true, @token))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)

    cloud!(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    log =
      capture_log(fn -> assert {:error, :link_not_found} = CloudLink.refresh(pid) end)

    assert log =~ "[hosting] cloud_link link_not_found"
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}

    cloud!(fn conn -> Req.Test.transport_error(conn, :timeout) end)

    log =
      capture_log(fn -> assert {:error, :link_unreachable} = CloudLink.refresh(pid) end)

    assert log =~ "[hosting] cloud_link link_unreachable"
    refute log =~ @token
    refute log =~ @link_token
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}
  end

  describe "a restart with Burrow Cloud unreachable" do
    test "a credit install still routes to the gateway from its cached state" do
      answering(link(true, @token))
      pid = start_link!()
      assert {:ok, :stored} = CloudLink.refresh(pid)
      stop_supervised!(CloudLink)

      # The restart: the in-memory copy is gone; the cloud now times out.
      GatewayRoute.reset_cache()
      cloud!(fn conn -> Req.Test.transport_error(conn, :timeout) end)
      pid = start_link!()

      capture_log(fn -> assert {:error, :link_unreachable} = CloudLink.refresh(pid) end)
      assert GatewayRoute.resolve() == {:gateway, @gateway, @token}
    end

    test "a non-credit install still routes to its own key" do
      Application.put_env(:platform, :meetings_stt_customer, %{base_url: @own, api_key: @own_key})
      answering(link(false, nil))
      pid = start_link!()
      assert {:ok, :off} = CloudLink.refresh(pid)
      stop_supervised!(CloudLink)

      GatewayRoute.reset_cache()
      cloud!(fn conn -> Plug.Conn.send_resp(conn, 500, "") end)
      pid = start_link!()

      capture_log(fn -> assert {:error, :link_error} = CloudLink.refresh(pid) end)
      assert GatewayRoute.resolve() == {:customer, @own, @own_key}
    end

    test "a non-credit install that never reached the cloud routes to its own key" do
      Application.put_env(:platform, :meetings_stt_customer, %{base_url: @own, api_key: @own_key})
      cloud!(fn conn -> Req.Test.transport_error(conn, :timeout) end)
      pid = start_link!()

      capture_log(fn -> assert {:error, :link_unreachable} = CloudLink.refresh(pid) end)
      assert GatewayRoute.resolve() == {:customer, @own, @own_key}
    end
  end
end
