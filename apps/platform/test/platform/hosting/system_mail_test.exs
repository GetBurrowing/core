defmodule Platform.Hosting.SystemMailTest do
  @moduledoc """
  The install-wide sender a hosted install receives over its Burrow Cloud
  link (task 01a284fb stage 3): `Platform.Hosting.CloudLink` applies the
  answer's `system_mail` through `Platform.Hosting.SystemMail` into one
  encrypted vault row, acks it by a sha256 prefix, and
  `Platform.Mail.System` sends through it.

  Guards, each with the mutation that turns it red:

    * a self-hosted install ignores a stored row (drop the
      `CloudLink.configured?/0` check in `Mail.System`);
    * the password is never logged (log it in apply);
    * delivery works with the link down (read the sender from the network
      instead of the vault);
    * `system_mail: null` never wipes a held sender (delete on null).

  `async: false`: the link runs in its own process (shared Req.Test and DB
  sandbox), the caches are node-wide and the tests flip application env.
  """

  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.GatewayRoute
  alias Platform.Hosting.SystemMail
  alias Platform.Mail.System, as: SystemMailer
  alias Platform.Vault

  @stub CloudLink
  @cloud "https://cloud.link.example.test"
  @link_token "link-token-system-mail-test-5e4d3c"
  @password "ses-smtp-password-system-mail-test-9a8b7c6d"
  @rotated "ses-smtp-password-system-mail-test-rotated-11"
  @host "email-smtp.region.example.test"
  @from "Burrow <noreply@install.example.test>"
  @gateway "https://cloud.link.example.test/api/gateway/v1"
  @token "bgw_system-mail-test-token-0f1e2d"
  @config_set "burrow-install-0000test"

  setup context do
    Req.Test.set_req_test_to_shared(context)

    saved =
      for key <- [Platform.Mail.System, :burrow_cloud_link, :meetings_stt_customer],
          into: %{},
          do: {key, Application.fetch_env(:platform, key)}

    Application.delete_env(:platform, Platform.Mail.System)
    Application.delete_env(:platform, :burrow_cloud_link)
    Application.delete_env(:platform, :meetings_stt_customer)
    SystemMail.reset_cache()
    GatewayRoute.reset_cache()

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end

      SystemMail.reset_cache()
      GatewayRoute.reset_cache()
    end)

    :ok
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  # The install is linked as far as `CloudLink.configured?/0` is concerned
  # (the boot-time link process stays ignored; tests start their own).
  defp linked_env! do
    Application.put_env(:platform, :burrow_cloud_link, url: @cloud, token: @link_token)
  end

  defp cloud!(answer_fun) do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      case conn.request_path do
        "/api/installs/v1/link" ->
          send(test, :link_polled)
          answer_fun.(conn)

        "/api/installs/v1/link/ack" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:ack, body})
          Req.Test.json(conn, %{ok: true})
      end
    end)
  end

  defp answering(link), do: cloud!(fn conn -> Req.Test.json(conn, link) end)

  defp sender(password, extra \\ %{}) do
    Map.merge(
      %{
        smtp_host: @host,
        smtp_port: 587,
        smtp_tls: "starttls",
        from: @from,
        username: "AKIAEXAMPLESMTPUSER",
        password: password,
        password_sha256_prefix: SystemMail.fingerprint(password || @password)
      },
      extra
    )
  end

  defp link(system_mail, credits? \\ true) do
    %{
      agent_credits: credits?,
      support_credits: credits?,
      ai_usage_suspended: false,
      gateway: %{base_url: @gateway, token: if(credits?, do: @token)},
      system_mail: system_mail
    }
  end

  defp start_link! do
    start_supervised!(
      {CloudLink, config: [url: @cloud, token: @link_token], poll_ms: 3_600_000, name: nil}
    )
  end

  defp acks do
    receive do
      {:ack, body} -> [Jason.decode!(body) | acks()]
      :link_polled -> acks()
    after
      0 -> []
    end
  end

  defp mail_acks, do: Enum.filter(acks(), &(&1["status"] == "system_mail_applied"))

  defp held_row do
    case Vault.get(SystemMail.vault_key()) do
      {:ok, json} -> Jason.decode!(json)
      {:error, _} -> nil
    end
  end

  # ── Applying the link answer ──────────────────────────────────────────

  test "a password stores every field in one vault row and acks a sha256 prefix, never the password" do
    linked_env!()
    answering(link(sender(@password)))
    pid = start_link!()

    assert {:ok, :stored} = CloudLink.refresh(pid)

    assert held_row() == %{
             "smtp_host" => @host,
             "smtp_port" => 587,
             "smtp_tls" => "starttls",
             "from" => @from,
             "username" => "AKIAEXAMPLESMTPUSER",
             "password" => @password
           }

    [ack] = mail_acks()

    assert ack == %{
             "status" => "system_mail_applied",
             "password_sha256_prefix" => SystemMail.fingerprint(@password)
           }

    # The same password again: no second ack.
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert mail_acks() == []

    # A rotated password: stored and acked by its own prefix.
    answering(link(sender(@rotated)))
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert held_row()["password"] == @rotated
    assert [%{"password_sha256_prefix" => fp}] = mail_acks()
    assert fp == SystemMail.fingerprint(@rotated)
  end

  test "password: null with the held prefix keeps the held password" do
    linked_env!()
    answering(link(sender(@password)))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)
    _ = acks()

    answering(link(sender(nil, %{from: "Burrow <hello@install.example.test>"})))
    assert {:ok, :stored} = CloudLink.refresh(pid)

    assert held_row()["password"] == @password
    assert held_row()["from"] == "Burrow <hello@install.example.test>"
    # Already acked by this prefix: nothing more.
    assert mail_acks() == []
  end

  # ── The SES configuration set (task 01a28769) ───────────────────────

  describe "configuration_set from the link answer" do
    test "a valid name is held in the row and reaches relay_settings after a restart" do
      linked_env!()
      answering(link(sender(@password, %{configuration_set: @config_set})))
      pid = start_link!()

      assert {:ok, :stored} = CloudLink.refresh(pid)
      assert held_row()["configuration_set"] == @config_set

      SystemMail.reset_cache()
      assert SystemMail.relay_settings()[:configuration_set] == @config_set
    end

    test "an answer without the key holds no such key and relays nil" do
      linked_env!()
      answering(link(sender(@password)))
      pid = start_link!()

      assert {:ok, :stored} = CloudLink.refresh(pid)
      refute Map.has_key?(held_row(), "configuration_set")

      SystemMail.reset_cache()
      assert Keyword.has_key?(SystemMail.relay_settings(), :configuration_set)
      assert SystemMail.relay_settings()[:configuration_set] == nil
    end

    test "password: null with the held prefix adds the name and sends no new ack" do
      linked_env!()
      answering(link(sender(@password)))
      pid = start_link!()
      assert {:ok, :stored} = CloudLink.refresh(pid)
      refute Map.has_key?(held_row(), "configuration_set")
      _ = acks()

      answering(link(sender(nil, %{configuration_set: @config_set})))
      assert {:ok, :stored} = CloudLink.refresh(pid)

      assert held_row()["configuration_set"] == @config_set
      assert held_row()["password"] == @password
      assert mail_acks() == []
    end

    test "an invalid name is omitted, never stored" do
      linked_env!()
      pid = start_link!()

      for bad <- ["bad\r\nBcc: x@example.test", String.duplicate("a", 65), "", "  ", 42] do
        answering(link(sender(@password, %{configuration_set: bad})))
        assert {:ok, :stored} = CloudLink.refresh(pid)
        refute Map.has_key?(held_row(), "configuration_set"), "held #{inspect(bad)}"
      end
    end

    test "a linked install whose answer names a set delivers with the header" do
      linked_env!()
      answering(link(sender(@password, %{configuration_set: @config_set})))
      pid = start_link!()
      assert {:ok, :stored} = CloudLink.refresh(pid)

      SystemMail.reset_cache()
      assert {:ok, _} = SystemMailer.deliver("maria@example.test", "Code", "123456", nil)

      assert_received {:mail_test_adapter, email, config}
      assert email.headers == %{"X-SES-CONFIGURATION-SET" => @config_set}
      assert config[:relay] == @host
    end

    test "a linked install whose answer names no set delivers with no header" do
      linked_env!()
      answering(link(sender(@password)))
      pid = start_link!()
      assert {:ok, :stored} = CloudLink.refresh(pid)

      SystemMail.reset_cache()
      assert {:ok, _} = SystemMailer.deliver("maria@example.test", "Code", "123456", nil)

      assert_received {:mail_test_adapter, email, _config}
      assert email.headers == %{}
      refute Platform.Mail.Mime.render(email) =~ ~r/x-ses-configuration-set/i
    end
  end

  test "password: null with a prefix that does not match changes nothing and acks nothing" do
    linked_env!()
    answering(link(sender(@password)))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)
    _ = acks()
    before = held_row()

    answering(
      link(
        sender(nil, %{smtp_host: "other.example.test", password_sha256_prefix: "000000000000"})
      )
    )

    log = capture_log(fn -> assert {:ok, :stored} = CloudLink.refresh(pid) end)
    assert log =~ "[hosting] cloud_link system_mail_password_missing"
    assert held_row() == before
    assert mail_acks() == []
  end

  test "password: null with nothing held stores nothing" do
    linked_env!()
    answering(link(sender(nil)))
    pid = start_link!()

    capture_log(fn -> assert {:ok, :stored} = CloudLink.refresh(pid) end)
    assert held_row() == nil
    assert mail_acks() == []
    refute SystemMailer.configured?()
  end

  test "system_mail: null, or an older cloud that sends no key, never removes a held sender" do
    linked_env!()
    answering(link(sender(@password)))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)
    _ = acks()

    answering(link(nil))
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert held_row()["password"] == @password
    assert mail_acks() == []

    answering(Map.delete(link(nil), :system_mail))
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert held_row()["password"] == @password

    SystemMail.reset_cache()
    assert SystemMailer.configured?()
    assert {:ok, _} = SystemMailer.deliver("ada@example.test", "Hi", "text", nil)
    assert_received {:mail_test_adapter, _email, config}
    assert config[:relay] == @host
  end

  test "a bad or failing system_mail never changes the gateway or rollup outcome" do
    linked_env!()
    answering(link(sender(@password, %{smtp_host: ""})))
    pid = start_link!()

    log = capture_log(fn -> assert {:ok, :stored} = CloudLink.refresh(pid) end)
    assert log =~ "[hosting] cloud_link system_mail_system_mail_invalid"
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}
    assert held_row() == nil

    # A system_mail that is not even a map.
    answering(link("garbage"))
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}

    # Credits off: the gateway outcome is still its own, and the sender is held.
    answering(link(sender(@password), false))
    assert {:ok, :off} = CloudLink.refresh(pid)
    assert held_row()["password"] == @password
  end

  # ── Precedence and self-hosted ────────────────────────────────────────

  test "self-hosted (no link env): a stored row is never used" do
    {:ok, _} =
      Vault.put_inline(
        SystemMail.vault_key(),
        Jason.encode!(%{"smtp_host" => @host, "from" => @from, "password" => @password})
      )

    SystemMail.reset_cache()
    refute CloudLink.configured?()
    refute SystemMailer.configured?()
    assert {:error, :not_configured} = SystemMailer.deliver("a@example.test", "Hi", "text", nil)
    refute_received {:mail_test_adapter, _, _}
  end

  test "env first: SYSTEM_SMTP_HOST wins over a held link sender, whole" do
    linked_env!()

    {:ok, _} =
      Vault.put_inline(
        SystemMail.vault_key(),
        Jason.encode!(%{"smtp_host" => @host, "from" => @from, "password" => @password})
      )

    SystemMail.reset_cache()

    Application.put_env(:platform, Platform.Mail.System,
      from: "env@example.test",
      host: "smtp.env.example.test",
      port: 2525,
      username: nil,
      password: nil,
      tls: "none"
    )

    assert {:ok, _} = SystemMailer.deliver("a@example.test", "Hi", "text", nil)
    assert_received {:mail_test_adapter, email, config}
    assert config[:relay] == "smtp.env.example.test"
    assert config[:port] == 2525
    assert config[:auth] == :never
    assert email.from == {"", "env@example.test"}
  end

  # ── Sending with the link down ────────────────────────────────────────

  describe "delivery goes install-to-relay and needs no Burrow Cloud" do
    setup do
      linked_env!()
      answering(link(sender(@password)))
      pid = start_link!()
      assert {:ok, :stored} = CloudLink.refresh(pid)
      _ = acks()
      %{pid: pid}
    end

    test "the link answering 503 still delivers through the stored relay", %{pid: pid} do
      cloud!(fn conn -> Plug.Conn.send_resp(conn, 503, "") end)
      capture_log(fn -> assert {:error, :link_error} = CloudLink.refresh(pid) end)
      _ = acks()

      # A restart's empty cache: the sender comes from the vault row.
      SystemMail.reset_cache()
      assert SystemMailer.configured?()
      assert {:ok, _} = SystemMailer.deliver("maria@example.test", "Code", "123456", nil)

      assert_received {:mail_test_adapter, email, config}
      assert email.from == {"Burrow", "noreply@install.example.test"}
      assert config[:relay] == @host
      assert config[:port] == 587
      assert config[:tls] == :always
      assert config[:username] == "AKIAEXAMPLESMTPUSER"
      assert config[:password] == @password
      refute_received :link_polled
    end

    test "the link process stopped still delivers through the stored relay" do
      stop_supervised!(CloudLink)
      cloud!(fn _conn -> raise "Burrow Cloud must not be called on send" end)
      SystemMail.reset_cache()

      assert SystemMailer.configured?()
      assert {:ok, _} = SystemMailer.deliver("maria@example.test", "Code", "123456", nil)
      assert_received {:mail_test_adapter, _email, config}
      assert config[:relay] == @host
      refute_received :link_polled
    end
  end

  # ── The password stays sealed ─────────────────────────────────────────

  describe "the password is never logged or shown" do
    test "apply, ack and deliver log neither the password nor the link token" do
      # Every level, query logs included, for this test only.
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)
      linked_env!()

      log =
        capture_log([level: :debug], fn ->
          answering(link(sender(@password)))
          pid = start_link!()
          assert {:ok, :stored} = CloudLink.refresh(pid)
          assert [_] = mail_acks()

          # password: null with the held prefix, and a failing relay.
          answering(link(sender(nil)))
          assert {:ok, :stored} = CloudLink.refresh(pid)

          SystemMail.reset_cache()
          assert {:ok, _} = SystemMailer.deliver("a@example.test", "Hi", "text", nil)

          Process.put(:mail_test_adapter_hook, fn _ -> raise "relay refused auth" end)
          assert {:error, _} = SystemMailer.deliver("a@example.test", "Hi", "text", nil)
          Process.delete(:mail_test_adapter_hook)
        end)

      assert log =~ "mail.system.deliver_failed"
      refute log =~ @password
      refute log =~ @link_token
    end

    test "the password is in the vault row only: not in /health, not in the admin page", %{
      conn: conn
    } do
      linked_env!()
      answering(link(sender(@password)))
      pid = start_link!()
      assert {:ok, :stored} = CloudLink.refresh(pid)

      health = conn |> get("/health") |> response(200)
      refute health =~ @password

      admin = Platform.TenancyFixtures.root_admin!()
      Platform.AgentUsageFixtures.link!(%{}, %{"used_pct" => 0})

      {:ok, _view, html} =
        build_conn() |> init_test_session(current_user_id: admin.id) |> live("/admin")

      refute html =~ @password

      # The vault row's metadata carries a fingerprint, never the value.
      credential = Platform.Repo.get_by!(Platform.Vault.Credential, slug: SystemMail.vault_key())
      refute inspect(credential.metadata) =~ @password
    end
  end
end
