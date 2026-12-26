defmodule Platform.Hosting.PushRelayTest do
  @moduledoc """
  The push relay's address and credential over the Burrow Cloud link (task 01a2b0fc):
  `Platform.Hosting.CloudLink` applies them through `Platform.Hosting.PushRelay` into one
  encrypted vault row, and `Platform.Push.Relay` sends with them.

  Faults these name:

    * null, or a missing key, clears the row -> "null, or no such key" goes red;
    * an http address is taken -> "an address that isn't https" goes red;
    * a failure here reaches credits or mail -> "a broken entry" goes red;
    * a credential in a log line or an acknowledgement -> "stored, acknowledged" goes red;
    * a row that can't be read counts as missing -> "can't be read just now" goes red;
    * every poll reports again -> "at most once an hour" and "once, and again only" go red;
    * a refused address drops the credential -> "once, and again only" goes red.
  """
  # async: false: the link is a process of its own (shared stubs and database), the caches
  # are node-wide and app env is swapped.
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
  import Platform.PushRelayFixtures

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.GatewayRoute
  alias Platform.Hosting.PushRelay
  alias Platform.Hosting.SystemMail
  alias Platform.Push.Notification
  alias Platform.Push.Relay
  alias Platform.Push.RelayRegistration
  alias Platform.Vault

  @cloud "https://cloud.push.test"
  @link_token "link-token-push-relay-test-1a2b3c"
  @url "https://push.relay.test"
  @credential "made-up-push-credential-AAAAAAAAAAAAAAAAAAA"
  @second "made-up-push-credential-BBBBBBBBBBBBBBBBBBB"
  @token "bgw_push-relay-test-token-0f1e2d"

  setup context do
    Req.Test.set_req_test_to_shared(context)
    isolate_push_env!()
    Application.put_env(:platform, :burrow_cloud_link, url: @cloud, token: @link_token)
    stt = Application.fetch_env(:platform, :meetings_stt_customer)
    Application.delete_env(:platform, :meetings_stt_customer)
    forget = fn -> Enum.each([GatewayRoute, SystemMail, PushRelay], & &1.reset_cache()) end
    forget.()

    on_exit(fn ->
      with {:ok, value} <- stt, do: Application.put_env(:platform, :meetings_stt_customer, value)
      forget.()
    end)

    :ok
  end

  # Burrow Cloud answers with `push_relay` and sends the test every acknowledgement.
  defp cloud!(push_relay, more \\ %{}) do
    answer =
      Map.merge(
        %{
          "agent_credits" => true,
          "support_credits" => false,
          "ai_usage_suspended" => false,
          "gateway" => %{"base_url" => @cloud <> "/v1", "token" => @token},
          "push_relay" => push_relay
        },
        more
      )

    cloud_answers!(Map.reject(answer, fn {_key, value} -> value == :none end))
  end

  defp cloud_answers!(answer) do
    test = self()

    Req.Test.stub(CloudLink, fn conn ->
      if conn.request_path == "/api/installs/v1/link" do
        Req.Test.json(conn, answer)
      else
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:ack, Jason.decode!(body)})
        Plug.Conn.send_resp(conn, 204, "")
      end
    end)
  end

  defp offer(credential, held \\ nil, url \\ @url) do
    %{
      "url" => url,
      "credential" => credential,
      "credential_sha256_prefix" => PushRelay.fingerprint(held || credential)
    }
  end

  defp start!(poll? \\ true) do
    pid =
      start_supervised!({CloudLink, name: nil, poll_ms: 3_600_000}, id: make_ref())

    if poll?, do: poll!(pid)
    pid
  end

  defp poll!(pid), do: assert({:ok, :stored} = CloudLink.refresh(pid))

  defp acks(found \\ []) do
    receive do
      {:ack, %{"status" => "push_relay" <> _} = ack} -> acks([ack | found])
      {:ack, _other} -> acks(found)
    after
      0 -> Enum.reverse(found)
    end
  end

  defp applied(credential),
    do: %{
      "status" => "push_relay_applied",
      "credential_sha256_prefix" => PushRelay.fingerprint(credential)
    }

  @missing %{"status" => "push_relay_missing"}
  @mismatch %{"status" => "push_relay_host_mismatch"}

  defp held, do: Relay.relay_config()

  defp forget_time(pid, status) do
    :sys.replace_state(
      pid,
      &update_in(&1.push_relay_reported, fn at -> Map.delete(at, status) end)
    )
  end

  # A notification for a person with one phone, and what the relay answers.
  defp notify!(answer) do
    user = person!()
    insert_apns_device!(user, token: Base.encode16(:crypto.strong_rand_bytes(32)))
    stub_relay(self(), fn _raw, _body -> answer end)
    Relay.deliver_to_user(user.id, notification(), :ios)
  end

  defp person! do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Accounts.User{
      name: "Robin",
      email: "push-#{n}@example.com",
      oidc_sub: "push-#{n}"
    })
  end

  defp notification,
    do: Notification.new(%{kind: "chat_mention", title: "ZEBRA", body: "ZEBRA", url: "/chat"})

  test "stored, acknowledged once with the prefix, and used for sending" do
    cloud!(offer(@credential))

    log =
      capture_log(fn ->
        pid = start!()
        assert acks() == [applied(@credential)]
        poll!(pid)
        assert acks() == []
      end)

    assert held() == [url: @url, credential: @credential]
    notify!({200, %{"results" => [%{"status" => "sent"}]}})
    assert_received {:relay_request, %{headers: %{"authorization" => "Bearer " <> @credential}}}

    # One encrypted row, and after a restart it is still there without the cloud.
    PushRelay.reset_cache()
    cloud_answers!(%{})
    assert held() == [url: @url, credential: @credential]

    %{rows: [[raw]]} =
      Repo.query!("SELECT encrypted_data FROM vault_credentials WHERE slug = $1", [
        PushRelay.vault_key()
      ])

    refute String.contains?(raw, @credential)
    refute String.contains?(log, @credential)
  end

  test "null, or no such key, changes nothing and answers nothing" do
    cloud!(offer(@credential))
    pid = start!()
    _ = acks()

    for nothing <- [nil, :none] do
      cloud!(nothing)
      poll!(pid)
      assert held() == [url: @url, credential: @credential]
      assert acks() == []
    end
  end

  test "a server that never had one stays as it is today" do
    cloud!(:none)
    start!()
    assert held() == nil
    assert acks() == []
    assert Vault.get(PushRelay.vault_key()) == {:error, :not_found}
  end

  test "null with the prefix that is held: kept, and the address is taken over" do
    cloud!(offer(@credential))
    pid = start!()
    assert acks() == [applied(@credential)]

    cloud!(offer(nil, @credential, "https://moved.relay.test/"))
    poll!(pid)
    assert held() == [url: "https://moved.relay.test", credential: @credential]
    assert acks() == []

    # After a restart it says so once more: the first acknowledgement may be lost.
    start!()
    assert acks() == [applied(@credential)]
  end

  test "null without a match: missing, at most once an hour, and the new one is taken" do
    cloud!(offer(nil, @credential))
    pid = start!()
    assert acks() == [@missing]
    poll!(pid)
    assert acks() == []
    forget_time(pid, "push_relay_missing")
    poll!(pid)
    assert acks() == [@missing]

    cloud!(offer(@second))
    poll!(pid)
    assert acks() == [applied(@second)]
    assert held()[:credential] == @second

    # Held, but another one than Burrow Cloud knows: kept until the new one comes.
    forget_time(pid, "push_relay_missing")
    cloud!(offer(nil, @credential))
    poll!(pid)
    assert acks() == [@missing]
    assert held()[:credential] == @second
  end

  test "an acknowledgement that didn't arrive is repeated with the next poll" do
    test = self()

    Req.Test.stub(CloudLink, fn conn ->
      if conn.request_path == "/api/installs/v1/link" do
        Req.Test.json(conn, %{"push_relay" => offer(@credential)})
      else
        send(test, :refused)
        conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{"error" => "prefix_mismatch"})
      end
    end)

    capture_log(fn ->
      pid = start!(false)
      for _ <- 1..2, do: CloudLink.refresh(pid)
    end)

    assert_received :refused
    assert_received :refused
  end

  test "an address that isn't https, or an entry that makes no sense, is refused" do
    cloud!(offer(@credential))
    pid = start!()
    _ = acks()

    for bad <- [
          offer(@second, nil, "http://push.relay.test"),
          offer(@second, nil, "https://user:pass@push.relay.test"),
          offer(@second, nil, "https://"),
          offer(@second, nil, "push.relay.test"),
          offer(@second, nil, 5),
          offer(@second, @credential),
          offer("short"),
          offer("with a space and\r\nx-other: header"),
          %{"credential" => @second},
          "text",
          5
        ] do
      cloud!(bad)
      log = capture_log(fn -> poll!(pid) end)
      assert log =~ "[hosting] cloud_link push_relay_invalid"
      refute String.contains?(log, @second)
      assert acks() == []
    end

    assert held() == [url: @url, credential: @credential]
  end

  test "a broken entry leaves credits and mail as they were" do
    mail = %{
      "smtp_host" => "smtp.push.test",
      "from" => "burrow@push.test",
      "username" => "u",
      "password" => "mail-password-push-test"
    }

    cloud!(%{"url" => %{}}, %{"system_mail" => mail})
    capture_log(fn -> start!() end)
    assert GatewayRoute.resolve() == {:gateway, @cloud <> "/v1", @token}
    assert SystemMail.relay_settings()[:host] == "smtp.push.test"
    assert held() == nil
  end

  test "a row that can't be read just now isn't missing: no new credential is asked for" do
    cloud!(offer(@credential))
    pid = start!()
    _ = acks()

    Repo.query!(
      "CREATE FUNCTION away_01a2b0fc() RETURNS trigger LANGUAGE plpgsql AS " <>
        "$$ BEGIN RAISE EXCEPTION 'away' USING ERRCODE = '57P01'; END $$"
    )

    Repo.query!(
      "CREATE TRIGGER away_01a2b0fc BEFORE UPDATE OF last_used_at ON vault_credentials " <>
        "FOR EACH ROW WHEN (NEW.slug = 'hosting.push_relay') EXECUTE FUNCTION away_01a2b0fc()"
    )

    PushRelay.reset_cache()
    # In a savepoint of its own, as the sandbox is one transaction.
    log =
      capture_log(fn ->
        assert Repo.transaction(fn ->
                 result = PushRelay.apply_link(%{"push_relay" => offer(nil, @credential)})
                 Repo.rollback(result)
               end) == {:error, {:error, :load_failed}}
      end)

    refute String.contains?(log, @credential)
    Repo.query!("DROP FUNCTION away_01a2b0fc() CASCADE")
    poll!(pid)
    assert held()[:credential] == @credential
  end

  test "the whole way: registered by Burrow Cloud, handed over, and one notification arrives" do
    server = "01a2b0fc-0000-7000-8000-00000000000a"
    sha256 = :sha256 |> :crypto.hash(@credential) |> Base.encode16(case: :lower)

    register = fn host ->
      body = %{"name" => "b", "host" => host, "credential_sha256" => sha256}
      RelayRegistration.put(server, body)
    end

    :ok = register.("old.example")
    cloud!(offer(@credential))
    pid = start!()
    _ = acks()

    user = person!()
    {public, private} = device_keypair()
    insert_apns_device!(user, push_public_key: public)
    stub_apns(self())
    stub_relay(self(), forward_to_relay(self(), @credential, apns: apns_config()))

    # The relay still knows the old address.
    capture_log(fn -> Relay.deliver_to_user(user.id, notification(), :ios) end)
    assert_received {:relay_response, 409, _}
    refute_received {:apns, _}
    poll!(pid)
    assert acks() == [@mismatch]

    # Registered again with the same hash: the credential it holds works.
    :ok = register.(Notification.install_host())
    Relay.deliver_to_user(user.id, notification(), :ios)
    assert_received {:relay_response, 200, _}
    assert_received {:apns, %{body: body, raw: raw}}
    refute_received {:apns, _}
    assert Relay.refusal() == nil

    refute raw =~ "ZEBRA"
    assert body["aps"]["alert"]["body"] == "New notification"
    {:ok, opened} = Platform.Push.Seal.open(private, body["sealed"], Notification.install_host())
    assert opened =~ "ZEBRA"

    :ok = RelayRegistration.delete(server)
    capture_log(fn -> Relay.deliver_to_user(user.id, notification(), :ios) end)
    assert_received {:relay_response, 401, _}
    refute_received {:apns, _}
  end

  describe "sources" do
    setup do
      cloud!(offer(@credential))
      start!()
      :ok
    end

    defp both(name), do: ["https://#{name}.relay.test", "#{name}-credential-0123456789"]

    test "environment, then app env, then the vault's two entries, then the link; each whole" do
      from = fn name -> Enum.zip([:url, :credential], both(name)) end
      assert held() == [url: @url, credential: @credential]

      for {slug, value} <- Enum.zip(["push-relay-url", "push-relay-credential"], both("vault")),
          do: {:ok, _} = Vault.put_inline(slug, value)

      assert held() == from.("vault")
      Application.put_env(:platform, :push_relay, from.("settings"))
      assert held() == from.("settings")

      for {name, value} <- Enum.zip(["PUSH_RELAY_URL", "PUSH_RELAY_CREDENTIAL"], both("env")),
          do: System.put_env(name, value)

      assert held() == from.("env")
    end

    test "a source with only one of the two is skipped, never mixed with the link's" do
      System.put_env("PUSH_RELAY_URL", "https://half.relay.test")
      Application.put_env(:platform, :push_relay, credential: "half-credential-0123456789")

      log = capture_log(fn -> assert held() == [url: @url, credential: @credential] end)
      assert log =~ "missing credential (environment)"
      assert log =~ "missing url (settings)"
      refute_contains(log, ["half.relay.test", "half-credential"], "log")
    end

    test "a server without a link doesn't use a row it holds, as in a copied database" do
      Application.delete_env(:platform, :burrow_cloud_link)
      assert held() == nil
    end
  end

  describe "what the relay refuses" do
    test "401: reported as missing, and the new credential is used" do
      cloud!(offer(@credential))
      pid = start!()
      cloud!(offer(nil, @credential))
      _ = acks()

      capture_log(fn -> notify!({401, %{"error" => "unauthorized"}}) end)
      assert Relay.refusal() == :credential
      poll!(pid)
      assert acks() == [@missing]
      # Asked for once an hour, also when nothing was sent in between.
      poll!(pid)
      assert acks() == []
      forget_time(pid, "push_relay_missing")
      poll!(pid)
      assert acks() == [@missing]

      cloud!(offer(@second))
      poll!(pid)
      assert acks() == [applied(@second)]
      # It was about the old one.
      assert Relay.refusal() == nil
    end

    test "another address: reported once, and again only when refused again; the credential stays" do
      cloud!(offer(@credential))
      pid = start!()
      cloud!(offer(nil, @credential))
      _ = acks()

      log = capture_log(fn -> notify!({409, %{"error" => "host_mismatch"}}) end)
      refute String.contains?(log, @credential)
      assert Relay.refusal() == :address
      for _ <- 1..2, do: poll!(pid)
      assert acks() == [@mismatch]
      # Still to be seen by the admin.
      assert Relay.refusal() == :address
      assert held() == [url: @url, credential: @credential]

      # Refused again within five minutes: later.
      notify!({409, %{"error" => "host_mismatch"}})
      poll!(pid)
      assert acks() == []
      forget_time(pid, "push_relay_host_mismatch")
      poll!(pid)
      assert acks() == [@mismatch]

      notify!({200, %{"results" => [%{"status" => "sent"}]}})
      assert Relay.refusal() == nil
    end
  end
end
