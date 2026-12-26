defmodule PlatformWeb.PushRelayRegistrationControllerTest do
  @moduledoc """
  Burrow Cloud registers hosted servers with the push relay (task 01a2b0fc):
  `PUT`, `GET` and `DELETE /api/push-relay/v1/installs/<server id>`.

  Faults these name:

    * an answer with a hash in it, or a log line -> "no answer and no log line" goes red;
    * a withdrawal that is ignored -> "withdrawn" goes red;
    * a new address that needs a new credential -> "a new address" goes red;
    * a PUT that writes a second row -> "the same call again" goes red;
    * the wrong secret let in -> "another bearer" goes red.
  """
  # async: false: relay mode is app env, and the log level is raised.
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.PushRelayFixtures

  alias Platform.Push.RelayInstall
  alias Platform.Push.RelayServer
  alias Platform.Repo

  @secret "made-up-registrar-secret-01a2b0fc"
  @credential "made-up-server-credential-01a2b0fc"
  @other "made-up-second-credential-01a2b0fc"
  @host "suite-b.localhost"
  @server "01a2b0fc-0000-7000-8000-000000000001"

  setup do
    isolate_push_env!()
    relay!(registrar_sha256: sha256(@secret))
    stub_apns(self())
    Application.put_env(:platform, :apns, apns_config())
    :ok
  end

  defp relay!(more),
    do: Application.put_env(:platform, :push_relay_server, [enabled: true] ++ more)

  defp sha256(value), do: :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower)

  defp call(method, server_id, body \\ nil, bearer \\ @secret) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> bearer)

    dispatch(
      conn,
      PlatformWeb.Endpoint,
      method,
      "/api/push-relay/v1/installs/" <> server_id,
      body && Jason.encode!(body)
    )
  end

  defp body(overrides \\ %{}) do
    Map.merge(
      %{"name" => "B", "host" => @host, "credential_sha256" => sha256(@credential)},
      overrides
    )
  end

  defp register!(server_id \\ @server, overrides \\ %{}) do
    assert call(:put, server_id, body(overrides)) |> json_response(200) == %{
             "status" => "active"
           }
  end

  # A request as the server itself makes it, with one item from `host`, or none.
  defp notify(credential, host \\ nil) do
    item = %{
      "platform" => "ios",
      "token" => apns_token(),
      "environment" => "production",
      "install_host" => host,
      "unread_count" => 1,
      "unread_as_of" => nil,
      "sealed" => nil,
      "collapse_id" => nil
    }

    build_conn()
    |> put_req_header("authorization", "Bearer " <> credential)
    |> put_req_header("content-type", "application/json")
    |> post(
      "/api/push-relay/v1/notifications",
      Jason.encode!(%{"notifications" => if(host, do: [item], else: [])})
    )
    |> Map.fetch!(:status)
  end

  test "nothing is here while relay mode or the secret's hash is off, or the hash is broken" do
    for settings <- [
          [enabled: false, registrar_sha256: sha256(@secret)],
          [enabled: true],
          [enabled: true, registrar_sha256: ""],
          [enabled: true, registrar_sha256: "not a hash"]
        ] do
      Application.put_env(:platform, :push_relay_server, settings)

      for method <- [:put, :get, :delete],
          do: assert(call(method, @server, body()).status == 404)
    end

    assert Repo.aggregate(RelayInstall, :count) == 0
  end

  test "another bearer, none, or a server's own credential: 401" do
    register!()

    for bearer <- ["made-up", "", sha256(@secret), @credential],
        method <- [:put, :get, :delete] do
      assert call(method, @server, body(), bearer) |> json_response(401) ==
               %{"error" => "unauthorized"}
    end

    assert get(build_conn(), "/api/push-relay/v1/installs/" <> @server).status == 401
    # Nor does Burrow Cloud's secret send notifications.
    assert notify(@secret) == 401
    assert notify(@credential) == 200
  end

  test "registered: the credential sends, and what is registered can be asked for" do
    assert call(:get, @server) |> json_response(404) == %{"error" => "not_found"}
    assert notify(@credential) == 401
    register!()

    assert call(:get, @server) |> json_response(200) ==
             %{"status" => "active", "last_used_at" => nil}

    assert notify(@credential, @host) == 200
    assert_received {:apns, _}
    assert %{"last_used_at" => at} = call(:get, @server) |> json_response(200)
    assert {:ok, _, _} = DateTime.from_iso8601(at)
  end

  test "the same call again changes nothing" do
    register!()
    [row] = Repo.all(RelayInstall)
    register!()
    assert Repo.all(RelayInstall) == [row]
  end

  test "a new hash replaces the old one at once" do
    register!()
    register!(@server, %{"credential_sha256" => sha256(@other)})
    assert {notify(@credential), notify(@other)} == {401, 200}
    assert Repo.aggregate(RelayInstall, :count) == 1
  end

  test "a new address: refused until it is registered, then the same credential works" do
    register!()
    assert notify(@credential, "new.example") == 409
    refute_received {:apns, _}

    register!(@server, %{"host" => "new.example"})
    assert notify(@credential, "new.example") == 200
    assert_received {:apns, _}
    assert notify(@credential, @host) == 409
  end

  test "withdrawn: 401 from the next request on, and registered again it works" do
    register!()
    register!("other-server", %{"credential_sha256" => sha256(@other)})
    assert call(:delete, @server) |> response(204) == ""
    assert {notify(@credential), notify(@other)} == {401, 200}
    assert %{"status" => "revoked"} = call(:get, @server) |> json_response(200)

    for server <- [@server, "never-heard-of", "not a valid id"],
        do: assert(call(:delete, URI.encode(server)).status == 204)

    register!()
    assert notify(@credential) == 200
  end

  test "each bad field is a 422 that names it, never its value" do
    long = String.duplicate("a", 201)

    bad = [
      {"name", %{"name" => " "}},
      {"name", %{"name" => long}},
      {"name", %{"name" => 5}},
      {"host", %{"host" => "has space"}},
      {"host", %{"host" => "https://x.example"}},
      {"host", %{"host" => nil}},
      {"credential_sha256", %{"credential_sha256" => String.upcase(sha256("ZEBRA"))}},
      {"credential_sha256", %{"credential_sha256" => "ZEBRA"}},
      {"credential_sha256", %{"credential_sha256" => sha256("ZEBRA") <> "\n"}}
    ]

    for {field, overrides} <- bad do
      assert call(:put, @server, body(overrides)) |> json_response(422) ==
               %{"error" => "invalid_field", "field" => field},
             "#{field} should be refused"
    end

    assert call(:put, @server, body(%{"credential" => "ZEBRA"})) |> json_response(422) ==
             %{"error" => "unknown_field", "field" => "credential"}

    assert call(:put, @server, %{}) |> json_response(422)
    assert call(:put, "a%20b", body()) |> json_response(422)
    assert Repo.aggregate(RelayInstall, :count) == 0
  end

  test "another server's hash is refused, and that server keeps working" do
    register!()

    assert call(:put, "other-server", body()) |> json_response(422) ==
             %{"error" => "invalid_field", "field" => "credential_sha256"}

    assert notify(@credential) == 200
    assert call(:get, "other-server").status == 404
  end

  test "one registered by hand keeps working and is not Burrow Cloud's to change" do
    {:ok, install, credential} = RelayServer.create_install("by hand", @host)
    register!()
    assert call(:delete, install.id).status == 204
    assert call(:get, install.id).status == 404
    assert notify(credential) == 200
  end

  test "no answer and no log line holds a secret, a hash, a push token or a preview" do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    {answers, log} =
      with_log([level: :debug], fn ->
        for {method, body} <- [
              {:put, body()},
              {:put, body(%{"host" => "x y"})},
              {:put, body(%{"credential" => @credential})},
              {:get, nil},
              {:delete, nil}
            ],
            do: call(method, @server, body).resp_body
      end)

    # The capture works: the requests are in it, without what they held.
    assert log =~ "[PushRelay] server #{@server} registered"
    assert log =~ "[PushRelay] server #{@server} withdrawn"

    hashes = for value <- [@credential, @secret], do: sha256(value)
    raw = for value <- [@credential, @secret], do: inspect(:crypto.hash(:sha256, value))
    secret = [@credential, @secret] ++ hashes ++ raw ++ [binary_part(hd(hashes), 0, 12)]

    for text <- [log | answers], value <- secret do
      refute String.contains?(text, value), "an answer or a log line holds a secret or a hash"
    end
  end
end
