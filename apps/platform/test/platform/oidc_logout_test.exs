defmodule Platform.OIDCLogoutTest do
  use ExUnit.Case, async: false

  alias Platform.OIDC

  @endpoint "https://issuer.example.com/api/oidc/end-session"

  defp stub_discovery(fun), do: Req.Test.stub(Platform.OIDC.Discovery, fun)

  defp stub_discovery_json(status, body) do
    stub_discovery(fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp discovery(extra) do
    Map.merge(
      %{
        "issuer" => "https://issuer.example.com",
        "authorization_endpoint" => "https://issuer.example.com/authorize",
        "token_endpoint" => "https://issuer.example.com/api/oidc/token",
        "jwks_uri" => "https://issuer.example.com/.well-known/jwks.json"
      },
      extra
    )
  end

  describe "end_session_endpoint/0" do
    test "returns the published endpoint and requests the discovery path" do
      test_pid = self()

      stub_discovery(fn conn ->
        send(test_pid, {:discovery_path, conn.request_path})
        Req.Test.json(conn, discovery(%{"end_session_endpoint" => @endpoint}))
      end)

      assert OIDC.end_session_endpoint() == {:ok, @endpoint}
      assert_received {:discovery_path, "/.well-known/openid-configuration"}
    end

    test "is :none when discovery publishes no end_session_endpoint" do
      stub_discovery_json(200, discovery(%{}))
      assert OIDC.end_session_endpoint() == :none
    end

    test "is :none when end_session_endpoint is nil" do
      stub_discovery_json(200, discovery(%{"end_session_endpoint" => nil}))
      assert OIDC.end_session_endpoint() == :none
    end

    test "is :none when end_session_endpoint is an empty string" do
      stub_discovery_json(200, discovery(%{"end_session_endpoint" => ""}))
      assert OIDC.end_session_endpoint() == :none
    end

    test "is :none when discovery answers 404" do
      stub_discovery_json(404, %{"error" => "not_found"})
      assert OIDC.end_session_endpoint() == :none
    end

    test "is :none on a transport error" do
      stub_discovery(fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
      assert OIDC.end_session_endpoint() == :none
    end
  end

  describe "logout_url/2" do
    test "targets the given endpoint with id_token_hint and post_logout_redirect_uri" do
      url = OIDC.logout_url("tok", @endpoint)

      assert String.starts_with?(url, @endpoint <> "?")
      assert url =~ "id_token_hint=tok"
      assert url =~ "post_logout_redirect_uri=http%3A%2F%2Fwww.example.com"
    end

    test "without an id token carries only post_logout_redirect_uri" do
      url = OIDC.logout_url(nil, @endpoint)

      assert String.starts_with?(url, @endpoint <> "?")
      refute url =~ "id_token_hint"

      assert URI.decode_query(URI.parse(url).query) == %{
               "post_logout_redirect_uri" => "http://www.example.com"
             }
    end
  end
end
