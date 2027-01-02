defmodule PlatformWeb.SignInSetupControllerTest do
  use PlatformWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]
  require Logger
  alias Platform.{Accounts, Repo}
  alias Platform.SignInAdmin.PocketId
  alias Platform.SignIn.EmailSetup
  alias Platform.Mail.System, as: SystemMail
  @code "AbCd1234EfGh"
  # The one sent-copy every address sees (task 01a1e6c9): no admin sentence,
  # nothing that tells an eligible address from any other.
  @neutral "If this address belongs to an active account with a verified email, a code is on its way."

  setup do
    keys = [
      :sign_in_admin_enabled,
      :sign_in_admin_url,
      :sign_in_admin_api_key,
      :oidc_mock_response,
      :trust_proxy_headers,
      SystemMail
    ]

    saved = for key <- keys, do: {key, Application.fetch_env(:platform, key)}

    on_exit(fn ->
      for {key, old} <- saved do
        case old do
          {:ok, value} -> Application.put_env(:platform, key, value)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    Application.put_env(:platform, :sign_in_admin_enabled, true)
    Application.put_env(:platform, :sign_in_admin_url, "http://pocket-id.test")
    Application.put_env(:platform, :sign_in_admin_api_key, "test-key-not-a-secret")

    Application.put_env(:platform, SystemMail,
      from: "Burrow <noreply@example.test>",
      host: "smtp.example.test"
    )

    :ets.delete_all_objects(:sign_in_email_setup_rate)
    handler = {__MODULE__, self()}

    :ok =
      :telemetry.attach(
        handler,
        [:platform, :sign_in, :setup, :delivery],
        fn _, _, meta, pid ->
          send(pid, {:setup_delivery, meta.challenge_id, meta.result})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    user =
      Repo.insert!(%Accounts.User{
        email: "new@example.test",
        name: "New",
        oidc_sub: Ecto.UUID.generate()
      })

    %{user: user}
  end

  defp provider(user, opts \\ []) do
    pid = self()

    Req.Test.stub(PocketId, fn conn ->
      send(pid, {:provider_request, conn.request_path})

      case conn.request_path do
        "/api/users/" <> rest when rest == user.oidc_sub ->
          Req.Test.json(conn, %{
            id: user.oidc_sub,
            email: opts[:email] || user.email,
            emailVerified: Keyword.get(opts, :email_verified, true),
            disabled: opts[:disabled] || false
          })

        "/api/application-configuration" ->
          # Eligibility must never read this (task 01a1e6c9); answered
          # only so a regression shows up as a sent code, not a crash.
          case opts[:email_login] do
            :error ->
              conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{error: "down"})

            enabled ->
              Req.Test.json(conn, [
                %{key: "appName", type: "string", value: "Pocket ID"},
                %{
                  key: "emailOneTimeAccessAsUnauthenticatedEnabled",
                  type: "bool",
                  value: if(enabled == true, do: "true", else: "false")
                }
              ])
          end

        path ->
          cond do
            not String.ends_with?(path, "/webauthn-credentials") ->
              send(pid, :provider_token_minted)
              Req.Test.json(conn, %{token: @code})

            # An older provider has no such route.
            opts[:passkeys] == :not_found ->
              conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{error: "not found"})

            true ->
              passkeys = opts[:passkeys] || if(opts[:enrolled], do: 1, else: 0)
              Req.Test.json(conn, List.duplicate(%{id: "passkey"}, passkeys))
          end
      end
    end)
  end

  defp delivered(conn) do
    id = get_session(conn, :email_setup).id
    assert_receive {:setup_delivery, ^id, result}, 2_000
    result
  end

  defp mailed_code(mail) do
    [_, code] = Regex.run(~r/\n([A-Z2-7]{8})\n/, mail.text_body)
    code
  end

  test "bundled login offers first-time setup without losing native continuation", %{conn: conn} do
    challenge = String.duplicate("a", 43)
    conn = get(conn, "/auth/login?app_challenge=" <> challenge)
    assert redirected_to(conn) == "/auth/sign-in"
    assert get_session(conn, :app_challenge) == challenge
    page = conn |> recycle() |> get("/auth/sign-in")
    doc = LazyHTML.from_document(html_response(page, 200))
    assert LazyHTML.query(doc, "#email-setup-request") |> LazyHTML.to_tree() != []
    assert LazyHTML.query(doc, "#passkey-sign-in") |> LazyHTML.to_tree() != []

    if dir = System.get_env("SIGN_IN_SETUP_EVIDENCE") do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "sign-in.html"), page.resp_body)
    end
  end

  test "external provider keeps the ordinary redirect", %{conn: conn} do
    Application.put_env(:platform, :sign_in_admin_enabled, false)
    conn = get(conn, "/auth/login")
    assert redirected_to(conn) =~ "https://issuer.example.com/authorize?"
    assert %{id: _, binding: _} = EmailSetup.request("new@example.test", {1, 2, 3, 4})
    refute_received {:mail_test_adapter, _, _}
  end

  test "without SMTP the same-device invitation fallback is explicit", %{conn: conn} do
    Application.delete_env(:platform, SystemMail)
    page = get(conn, "/auth/sign-in")
    doc = LazyHTML.from_document(html_response(page, 200))
    assert LazyHTML.query(doc, "#email-setup-unavailable") |> LazyHTML.to_tree() != []
    assert LazyHTML.query(doc, "#email-setup-request") |> LazyHTML.to_tree() == []
    conn = post(recycle(page), "/auth/email/setup", %{email: "new@example.test"})
    assert conn.status == 503
    refute_received {:mail_test_adapter, _, _}
  end

  test "sends only a code, retains only its digest, and preserves the native PKCE handoff", %{
    conn: conn,
    user: user
  } do
    provider(user)
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

    conn =
      conn
      |> init_test_session(app_challenge: challenge)
      |> post("/auth/email/setup", %{email: " NEW@example.test "})

    assert html_response(conn, 200) =~ @neutral
    refute conn.resp_body =~ @code
    pending = get_session(conn, :email_setup)
    assert Map.keys(pending) |> Enum.sort() == [:binding, :id]
    assert delivered(conn) == :sent

    if dir = System.get_env("SIGN_IN_SETUP_EVIDENCE") do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "code.html"), conn.resp_body)
    end

    assert_receive {:mail_test_adapter, mail, _}, 2_000
    assert mail.to == [{"", user.email}]
    refute_received :provider_token_minted
    refute mail.text_body =~ @code
    code = mailed_code(mail)
    refute conn.resp_body =~ code

    assert {:error, :invalid} =
             EmailSetup.complete(%{pending | binding: "wrong-browser-binding"}, code)

    Req.Test.stub(Platform.OIDC, fn conn ->
      conn
      |> Plug.Conn.put_resp_header(
        "location",
        "/interaction?interaction=e8a7f28d-4e78-4f21-bec0-53dc068d471f"
      )
      |> Plug.Conn.send_resp(302, "")
    end)

    completed = conn |> recycle() |> post("/auth/email/complete", %{code: code})
    assert redirected_to(completed) =~ "https://issuer.example.com/lc/" <> @code
    assert_received :provider_token_minted
    assert get_session(completed, :app_challenge) == challenge
    assert get_session(completed, :email_setup) == nil
    refute get_session(completed, :post_login_path)
    assert Repo.get!(Accounts.User, user.id).sign_in_link_expires_at
    # The same browser repeating the redeemed code is a repeat, never a mint.
    assert {:repeat, _} = EmailSetup.complete(pending, code)
    claims = %{"sub" => user.oidc_sub, "email" => user.email, "name" => user.name}

    Application.put_env(
      :platform,
      :oidc_mock_response,
      {:ok, %{user: claims, userinfo: claims, id_token: claims, token: %{"id_token" => "t"}}}
    )

    state = get_session(completed, :oidc_session_params).state

    callback =
      completed
      |> recycle()
      |> get("/auth/oidc/callback?" <> URI.encode_query(%{code: "provider-code", state: state}))

    location = URI.parse(redirected_to(callback))
    assert location.scheme == "burrow"
    assert location.host == "auth"
    assert location.path == "/callback"
    %{"code" => exchange} = URI.decode_query(location.query)
    assert {:ok, %{session: session}} = Platform.Mobile.exchange_code(exchange, verifier)
    assert session.user_id == user.id
    # Reusing the completion form cannot start another login.
    replay = completed |> recycle() |> post("/auth/email/complete", %{code: code})
    assert replay.status == 400
  end

  test "unknown, archived, disabled, unverified and mismatched-email accounts never get codes", %{
    conn: conn,
    user: user
  } do
    generic = post(conn, "/auth/email/setup", %{email: "unknown@example.test"})
    assert html_response(generic, 200) =~ @neutral
    assert delivered(generic) == :skipped
    refute_received {:provider_request, _}

    for opts <- [[disabled: true], [email_verified: false], [email: "other@example.test"]] do
      :ets.delete_all_objects(:sign_in_email_setup_rate)
      provider(user, opts)
      result = post(build_conn(), "/auth/email/setup", %{email: user.email})
      assert html_response(result, 200) =~ @neutral
      assert delivered(result) == :skipped, "#{inspect(opts)} was mailed a code"
      refute_received {:mail_test_adapter, _, _}
    end

    Repo.update!(Ecto.Changeset.change(user, archived_at: DateTime.utc_now()))
    :ets.delete_all_objects(:sign_in_email_setup_rate)
    provider(user)
    result = post(build_conn(), "/auth/email/setup", %{email: user.email})
    assert html_response(result, 200) =~ @neutral
    assert delivered(result) == :skipped
    refute_received {:mail_test_adapter, _, _}
  end

  test "a code mailed before the account was archived or unverified cannot be redeemed", %{
    user: user
  } do
    for change <- [:archived, :unverified, :disabled] do
      :ets.delete_all_objects(:sign_in_email_setup_rate)
      Repo.update!(Ecto.Changeset.change(Repo.reload!(user), archived_at: nil))
      provider(user)
      sent = post(build_conn(), "/auth/email/setup", %{email: user.email})
      assert delivered(sent) == :sent
      assert_receive {:mail_test_adapter, mail, _}, 2_000

      case change do
        :archived ->
          Repo.update!(Ecto.Changeset.change(Repo.reload!(user), archived_at: DateTime.utc_now()))

        :unverified ->
          provider(user, email_verified: false)

        :disabled ->
          provider(user, disabled: true)
      end

      assert {:error, :invalid} =
               EmailSetup.complete(get_session(sent, :email_setup), mailed_code(mail)),
             "#{change} account redeemed a code"

      refute_received :provider_token_minted
    end
  end

  test "an otherwise eligible account whose passkey count is a 404 is mailed no code", %{
    user: user
  } do
    count_path = "/api/users/#{user.oidc_sub}/webauthn-credentials"

    provider(user, passkeys: :not_found)
    refused = post(build_conn(), "/auth/email/setup", %{email: user.email})
    assert html_response(refused, 200) =~ @neutral
    assert delivered(refused) == :skipped
    # The count was asked for, so the 404 is what refused.
    assert_received {:provider_request, ^count_path}
    refute_received {:mail_test_adapter, _, _}

    # Positive control: the same account with a readable count.
    :ets.delete_all_objects(:sign_in_email_setup_rate)
    provider(user)
    sent = post(build_conn(), "/auth/email/setup", %{email: user.email})
    assert html_response(sent, 200) =~ @neutral
    assert delivered(sent) == :sent
    assert_receive {:mail_test_adapter, _, _}, 2_000
  end

  test "a code mailed before the passkey count became a 404 cannot be redeemed", %{user: user} do
    provider(user)
    sent = post(build_conn(), "/auth/email/setup", %{email: user.email})
    assert delivered(sent) == :sent
    assert_receive {:mail_test_adapter, mail, _}, 2_000

    provider(user, passkeys: :not_found)

    assert {:error, :invalid} =
             EmailSetup.complete(get_session(sent, :email_setup), mailed_code(mail))

    refute_received :provider_token_minted
  end

  test "the sent page is identical for unknown, eligible, archived and unverified addresses" do
    archived =
      Repo.insert!(%Accounts.User{
        email: "gone@example.test",
        name: "Gone",
        oidc_sub: Ecto.UUID.generate(),
        archived_at: DateTime.utc_now()
      })

    unverified =
      Repo.insert!(%Accounts.User{
        email: "unverified@example.test",
        name: "Unverified",
        oidc_sub: Ecto.UUID.generate()
      })

    eligible = Repo.one!(from(u in Accounts.User, where: u.email == "new@example.test"))
    pid = self()

    Req.Test.stub(PocketId, fn conn ->
      send(pid, {:provider_request, conn.request_path})

      found =
        Enum.find([eligible, archived, unverified], fn u ->
          conn.request_path == "/api/users/" <> u.oidc_sub
        end)

      cond do
        found ->
          Req.Test.json(conn, %{
            id: found.oidc_sub,
            email: found.email,
            emailVerified: found.id != unverified.id,
            disabled: false
          })

        String.ends_with?(conn.request_path, "/webauthn-credentials") ->
          Req.Test.json(conn, [])

        true ->
          Req.Test.json(conn, %{token: @code})
      end
    end)

    results =
      for email <- [
            "unknown@example.test",
            eligible.email,
            archived.email,
            unverified.email
          ] do
        :ets.delete_all_objects(:sign_in_email_setup_rate)
        sent = post(build_conn(), "/auth/email/setup", %{email: email})
        result = delivered(sent)

        section =
          sent.resp_body
          |> LazyHTML.from_document()
          |> LazyHTML.query("#email-setup-code")
          |> LazyHTML.to_html()
          |> String.replace(~r/<input name="_csrf_token"[^>]*>/, "")

        {email, sent.status, section, result}
      end

    assert [
             {_, 200, page, :skipped},
             {_, 200, page, :sent},
             {_, 200, page, :skipped},
             {_, 200, page, :skipped}
           ] = results

    assert page =~ @neutral
    refute page =~ "_csrf_token"
    refute page =~ "admin"
  end

  test "email request limits prevent repeated sends and wrong or expired codes are refused", %{
    conn: conn,
    user: user
  } do
    provider(user)

    attempts =
      for _ <- 1..3 do
        sent = post(build_conn(), "/auth/email/setup", %{email: user.email})
        assert delivered(sent) == :sent
        assert_receive {:mail_test_adapter, mail, _}, 2_000
        {get_session(sent, :email_setup), mailed_code(mail)}
      end

    result = post(conn, "/auth/email/setup", %{email: user.email})
    refute_received {:mail_test_adapter, _, _}
    assert html_response(result, 200) =~ @neutral
    {pending, code} = List.first(attempts)
    for _ <- 1..5, do: assert({:error, :invalid} == EmailSetup.complete(pending, "WRONG123"))
    assert {:error, :invalid} = EmailSetup.complete(pending, code)
    {pending, code} = List.last(attempts)
    row = Repo.get!(Platform.SignIn.SetupChallenge, pending.id)

    Repo.update!(
      Ecto.Changeset.change(row, expires_at: DateTime.add(DateTime.utc_now(), -1, :second))
    )

    assert {:error, :invalid} = EmailSetup.complete(pending, code)
  end

  test "pasting the existing provider invitation keeps the native app session even without SMTP",
       %{conn: conn} do
    Application.delete_env(:platform, SystemMail)
    challenge = String.duplicate("a", 43)

    Req.Test.stub(Platform.OIDC, fn conn ->
      conn
      |> Plug.Conn.put_resp_header(
        "location",
        "/interaction?interaction=e8a7f28d-4e78-4f21-bec0-53dc068d471f"
      )
      |> Plug.Conn.send_resp(302, "")
    end)

    result =
      conn
      |> init_test_session(app_challenge: challenge)
      |> post("/auth/invitation", %{
        setup_link: "https://issuer.example.com/lc/" <> @code <> "?redirect=%2Fsettings%2Faccount"
      })

    assert redirected_to(result) =~ "https://issuer.example.com/lc/" <> @code
    assert get_session(result, :app_challenge) == challenge
    refute_received {:mail_test_adapter, _, _}
  end

  test "invitation parser refuses foreign origins, HTTP, credentials, fragments and tampered signed links",
       %{conn: conn} do
    for value <- [
          "https://evil.example/lc/" <> @code,
          "http://issuer.example.com/lc/" <> @code,
          "https://user:password@issuer.example.com/lc/" <> @code,
          "https://issuer.example.com/lc/" <> @code <> "#fragment",
          "https://issuer.example.com/authorize?token=" <> @code,
          "/lc/" <> @code,
          String.duplicate("a", 8193)
        ] do
      result = post(conn, "/auth/invitation", %{setup_link: value})
      assert result.status == 400
      refute result.resp_body =~ @code
      refute get_session(result, :oidc_session_params)
    end

    refute_received {:provider_request, _}
  end

  test "a valid signed invitation is verified for this install and archived users cannot redeem it",
       %{conn: conn, user: user} do
    provider(user)
    link = Platform.SignIn.DurableLink.url(user, :invite)

    assert {:ok, %{token: %PocketId.Token{value: @code}, purpose: :invite}} =
             Platform.SignIn.SetupLink.redeem(link)

    assert {:error, _} = Platform.SignIn.SetupLink.redeem(link <> "tampered")
    Repo.update!(Ecto.Changeset.change(user, archived_at: DateTime.utc_now()))
    result = post(conn, "/auth/invitation", %{setup_link: link})
    assert result.status == 400
    refute get_session(result, :oidc_session_params)
  end

  test "adding a passkey after code delivery does not end eligibility; the notice is sent",
       %{conn: conn, user: user} do
    provider(user)
    sent = post(conn, "/auth/email/setup", %{email: user.email})
    assert delivered(sent) == :sent
    assert_receive {:mail_test_adapter, mail, _}, 2_000
    provider(user, enrolled: true)

    assert {:ok, %PocketId.Token{}} =
             EmailSetup.complete(get_session(sent, :email_setup), mailed_code(mail))

    assert_received :provider_token_minted
    assert_receive {:mail_test_adapter, notice, _}, 2_000
    assert notice.subject == "New sign-in to your Burrow by email code"
  end

  test "a pasted owner link retains owner onboarding and the app continuation", %{
    conn: conn,
    user: user
  } do
    provider(user)

    Req.Test.stub(Platform.OIDC, fn conn ->
      conn
      |> Plug.Conn.put_resp_header(
        "location",
        "/interaction?interaction=e8a7f28d-4e78-4f21-bec0-53dc068d471f"
      )
      |> Plug.Conn.send_resp(302, "")
    end)

    result =
      conn
      |> init_test_session(app_challenge: String.duplicate("a", 43))
      |> post("/auth/invitation", %{setup_link: Platform.SignIn.DurableLink.url(user, :handover)})

    assert redirected_to(result) =~ "/lc/" <> @code
    assert get_session(result, :post_login_path) == "/setup/connect-ai"
    assert get_session(result, :signed_in_with_link) == true
    assert get_session(result, :app_challenge) == String.duplicate("a", 43)
  end

  test "proxy-added final hop, rather than spoofed leftmost XFF, controls request limits" do
    Application.put_env(:platform, :trust_proxy_headers, true)

    for n <- 1..4 do
      conn =
        build_conn()
        |> put_req_header("x-forwarded-for", "203.0.113.#{n}, 198.51.100.9")
        |> post("/auth/email/setup", %{email: "unknown-#{n}@example.test"})

      assert delivered(conn) == :skipped
    end

    ips = for {{{:ip, ip}, _}, count} <- :ets.tab2list(:sign_in_email_setup_rate), do: {ip, count}
    assert ips == [{{198, 51, 100, 9}, 4}]
  end

  test "counter capacity does not disable invitation completion globally" do
    :ets.insert(:sign_in_email_setup_rate, for(n <- 1..20_000, do: {{{:noise, n}, 0}, 1}))
    assert :ok = Platform.SignIn.EmailSetupRateLimit.verify({198, 51, 100, 10})
  end

  test "concurrent redemption of one browser challenge mints only one provider token", %{
    conn: conn,
    user: user
  } do
    provider(user)
    sent = post(conn, "/auth/email/setup", %{email: user.email})
    assert delivered(sent) == :sent
    assert_receive {:mail_test_adapter, mail, _}, 2_000
    pending = get_session(sent, :email_setup)
    code = mailed_code(mail)
    supervisor = start_supervised!(Task.Supervisor)

    tasks =
      Enum.map(1..2, fn _ ->
        Task.Supervisor.async_nolink(supervisor, fn -> EmailSetup.complete(pending, code) end)
      end)

    results = Enum.map(tasks, &Task.await(&1, 5_000))
    assert Enum.count(results, &match?({:ok, %PocketId.Token{}}, &1)) == 1
    assert Enum.count(results, &match?({:repeat, _}, &1)) == 1
    assert_received :provider_token_minted
    refute_received :provider_token_minted
  end

  describe "a passkey-enrolled account on a device with no passkey (tasks 01a1e58b, 01a1e6c9)" do
    defp interaction_stub do
      Req.Test.stub(Platform.OIDC, fn conn ->
        conn
        |> Plug.Conn.put_resp_header(
          "location",
          "/interaction?interaction=e8a7f28d-4e78-4f21-bec0-53dc068d471f"
        )
        |> Plug.Conn.send_resp(302, "")
      end)
    end

    defp request_code(conn, user) do
      sent = post(conn, "/auth/email/setup", %{email: user.email})
      assert html_response(sent, 200) =~ @neutral
      sent
    end

    test "with IdP email login on, the app flow signs in by code and keeps the PKCE challenge",
         %{conn: conn, user: user} do
      provider(user, passkeys: 2, email_login: true)
      interaction_stub()
      verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      {{completed, code, binding}, log} =
        ExUnit.CaptureLog.with_log([level: :debug], fn ->
          login = get(conn, "/auth/login?app_challenge=" <> challenge)
          assert redirected_to(login) == "/auth/sign-in"
          page = login |> recycle() |> get("/auth/sign-in")
          assert html_response(page, 200) =~ "Have a passkey on another device but not this one?"

          sent = page |> recycle() |> request_code(user)
          assert delivered(sent) == :sent
          assert_receive {:mail_test_adapter, mail, _}, 2_000
          assert mail.subject == "Your Burrow sign-in code"
          code = mailed_code(mail)
          binding = get_session(sent, :email_setup).binding

          completed = sent |> recycle() |> post("/auth/email/complete", %{code: code})
          {completed, code, binding}
        end)

      assert %URI{path: "/lc/" <> token, query: query} = URI.parse(redirected_to(completed))
      assert token == @code
      assert URI.decode_query(query)["redirect"]
      assert get_session(completed, :app_challenge) == challenge
      assert get_session(completed, :email_setup) == nil

      # The notice: no link, no code, the time and who to tell.
      assert_receive {:mail_test_adapter, notice, _}, 2_000
      assert notice.subject == "New sign-in to your Burrow by email code"
      assert notice.to == [{"", user.email}]
      assert notice.text_body =~ "Time: "
      assert notice.text_body =~ "tell your Burrow admin"
      refute notice.text_body =~ "http"
      refute notice.text_body =~ code
      refute notice.text_body =~ @code

      claims = %{"sub" => user.oidc_sub, "email" => user.email, "name" => user.name}

      Application.put_env(
        :platform,
        :oidc_mock_response,
        {:ok, %{user: claims, userinfo: claims, id_token: claims, token: %{"id_token" => "t"}}}
      )

      state = get_session(completed, :oidc_session_params).state

      callback =
        completed
        |> recycle()
        |> get("/auth/oidc/callback?" <> URI.encode_query(%{code: "provider-code", state: state}))

      location = URI.parse(redirected_to(callback))
      assert {location.scheme, location.host, location.path} == {"burrow", "auth", "/callback"}
      %{"code" => exchange} = URI.decode_query(location.query)
      assert {:ok, %{session: session}} = Platform.Mobile.exchange_code(exchange, verifier)
      assert session.user_id == user.id

      assert log =~ "/auth/email/complete", "the request log was not captured at all"
      refute log =~ code
      refute log =~ @code
      refute log =~ binding
    end

    test "with IdP email login off, or its config unreadable, the enrolled account still gets a code",
         %{user: user} do
      for email_login <- [false, :error] do
        :ets.delete_all_objects(:sign_in_email_setup_rate)
        provider(user, passkeys: 2, email_login: email_login)
        sent = request_code(build_conn(), user)
        assert delivered(sent) == :sent, "email_login #{inspect(email_login)} sent no code"
        assert_receive {:mail_test_adapter, _, _}, 2_000
        refute_received {:provider_request, "/api/application-configuration"}
      end
    end

    # Security behaviour change (task 01a1e6c9, sponsor ruling 19 Dec): this test used to
    # be "an enrolled root admin is refused even when the IdP allows email
    # codes". Root admins can now sign in by emailed code like every other
    # active, verified account; the no-link notice still goes out.
    test "an enrolled root admin is mailed a code, redeems it, and gets the notice", %{
      user: user
    } do
      {:ok, _} = Platform.Tenancy.promote_to_admin(user)
      assert Platform.Tenancy.root_admin?(user)
      provider(user, passkeys: 1, email_login: false)
      interaction_stub()
      sent = request_code(build_conn(), user)
      assert delivered(sent) == :sent
      assert_receive {:mail_test_adapter, mail, _}, 2_000
      assert mail.subject == "Your Burrow sign-in code"

      completed = sent |> recycle() |> post("/auth/email/complete", %{code: mailed_code(mail)})
      assert redirected_to(completed) =~ "https://issuer.example.com/lc/" <> @code
      assert_received :provider_token_minted

      assert_receive {:mail_test_adapter, notice, _}, 2_000
      assert notice.subject == "New sign-in to your Burrow by email code"
      assert notice.to == [{"", user.email}]
      refute notice.text_body =~ "http"
      refute_received {:provider_request, "/api/application-configuration"}
    end

    test "a root admin with no passkey keeps first-time setup", %{user: user} do
      {:ok, _} = Platform.Tenancy.promote_to_admin(user)
      provider(user)
      sent = request_code(build_conn(), user)
      assert delivered(sent) == :sent
    end

    test "a passkey-less account gets no notice and no IdP config call", %{
      conn: conn,
      user: user
    } do
      provider(user, email_login: false)
      interaction_stub()
      sent = request_code(conn, user)
      assert delivered(sent) == :sent
      assert_receive {:mail_test_adapter, mail, _}, 2_000
      completed = sent |> recycle() |> post("/auth/email/complete", %{code: mailed_code(mail)})
      assert redirected_to(completed) =~ "https://issuer.example.com/lc/" <> @code
      refute_receive {:mail_test_adapter, _, _}, 300
      refute_received {:provider_request, "/api/application-configuration"}
    end

    test "enrolled accounts hit the same per-email and per-IP request limits", %{user: user} do
      provider(user, passkeys: 2, email_login: true)

      for _ <- 1..3 do
        sent = request_code(build_conn(), user)
        assert delivered(sent) == :sent
        assert_receive {:mail_test_adapter, _, _}, 2_000
      end

      request_code(build_conn(), user)
      refute_receive {:mail_test_adapter, _, _}, 300

      # Per IP: a fresh address from an IP already at its 120-request limit.
      :ets.delete_all_objects(:sign_in_email_setup_rate)
      window = div(System.system_time(:second), 1800)
      :ets.insert(:sign_in_email_setup_rate, {{{:ip, {127, 0, 0, 1}}, window}, 120})
      request_code(build_conn(), user)
      refute_receive {:mail_test_adapter, _, _}, 300
      refute_received {:setup_delivery, _, _}
    end
  end

  describe "a repeat submit of the redeemed code from the same browser (task 01a28f90)" do
    defp counting_interaction_stub do
      pid = self()

      Req.Test.stub(Platform.OIDC, fn conn ->
        send(pid, :interaction_begun)

        conn
        |> Plug.Conn.put_resp_header(
          "location",
          "/interaction?interaction=e8a7f28d-4e78-4f21-bec0-53dc068d471f"
        )
        |> Plug.Conn.send_resp(302, "")
      end)
    end

    defp code_requested(conn, user) do
      provider(user)
      counting_interaction_stub()
      sent = post(conn, "/auth/email/setup", %{email: user.email})
      assert delivered(sent) == :sent
      assert_receive {:mail_test_adapter, mail, _}, 2_000
      {sent, mailed_code(mail)}
    end

    defp redeem(sent, code), do: sent |> recycle() |> post("/auth/email/complete", %{code: code})

    defp attempts(sent),
      do: Repo.get!(Platform.SignIn.SetupChallenge, get_session(sent, :email_setup).id).attempts

    test "same cookie jar, same code: both get the byte-identical 302 and nothing is minted twice",
         %{conn: conn, user: user} do
      {sent, code} = code_requested(conn, user)

      {[first, second], log} =
        ExUnit.CaptureLog.with_log(fn -> [redeem(sent, code), redeem(sent, code)] end)

      assert first.status == 302
      assert second.status == 302
      [location] = get_resp_header(first, "location")
      assert location =~ "/lc/" <> @code
      assert get_resp_header(second, "location") == [location]
      assert_received :provider_token_minted
      refute_received :provider_token_minted
      assert_received :interaction_begun
      refute_received :interaction_begun

      for key <- [
            :oidc_session_params,
            :post_login_path,
            :signed_in_with_email_code,
            PlatformWeb.LoginOrigin.session_key()
          ] do
        assert get_session(second, key) == get_session(first, key), "#{key} differs"
      end

      assert get_session(second, :oidc_session_params).state
      assert get_session(second, :email_setup) == nil
      # The remembered redirect is a bearer secret: never logged.
      refute log =~ @code
      refute log =~ "/lc/"
    end

    test "the remembered redirect is kept out of process state and inspect output",
         %{conn: conn, user: user} do
      {sent, code} = code_requested(conn, user)
      assert redeem(sent, code).status == 302
      table = Platform.SignIn.EmailSetupRateLimit.redirects_table()
      assert :ets.info(table, :protection) == :protected
      assert :sys.get_state(Platform.SignIn.EmailSetupRateLimit) == nil
      [{_id, _expires_at, entry}] = :ets.lookup(table, get_session(sent, :email_setup).id)
      assert entry.location =~ @code
      refute inspect(entry) =~ @code
      refute inspect(entry) =~ "state"
      refute inspect(:ets.tab2list(table)) =~ @code
    end

    test "another cookie jar, or another binding, with the redeemed code is refused and mints nothing",
         %{conn: conn, user: user} do
      {sent, code} = code_requested(conn, user)
      pending = get_session(sent, :email_setup)
      assert redeem(sent, code).status == 302
      assert_received :provider_token_minted
      assert_received :interaction_begun

      assert post(build_conn(), "/auth/email/complete", %{code: code}).status == 400

      other_binding = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      foreign =
        build_conn()
        |> init_test_session(email_setup: %{pending | binding: other_binding})
        |> post("/auth/email/complete", %{code: code})

      assert foreign.status == 400
      assert EmailSetup.recall_redirect(%{pending | binding: other_binding}, 0) == :error
      refute_received :provider_token_minted
      refute_received :interaction_begun
    end

    test "a foreign browser holding the redeemed code burns nothing and leaves the owner's repeat open",
         %{conn: conn, user: user} do
      {sent, code} = code_requested(conn, user)
      pending = get_session(sent, :email_setup)
      first = redeem(sent, code)
      assert first.status == 302
      [location] = get_resp_header(first, "location")
      table = Platform.SignIn.EmailSetupRateLimit.redirects_table()
      before = attempts(sent)
      assert [{_, _, %Platform.SignIn.RedeemedRedirect{}}] = :ets.lookup(table, pending.id)

      # No :email_setup session at all.
      assert post(build_conn(), "/auth/email/complete", %{code: code}).status == 400

      # Another challenge's binding, same challenge id, same correct code.
      other_binding = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      foreign =
        build_conn()
        |> init_test_session(email_setup: %{pending | binding: other_binding})
        |> post("/auth/email/complete", %{code: code})

      assert foreign.status == 400
      assert attempts(sent) == before
      assert [{_, _, %Platform.SignIn.RedeemedRedirect{}}] = :ets.lookup(table, pending.id)

      again = redeem(sent, code)
      assert again.status == 302
      assert get_resp_header(again, "location") == [location]
      assert attempts(sent) == before

      assert_received :provider_token_minted
      refute_received :provider_token_minted
    end

    test "after the 120 s window the repeat is refused", %{conn: conn, user: user} do
      {sent, code} = code_requested(conn, user)
      assert redeem(sent, code).status == 302
      assert_received :provider_token_minted
      id = get_session(sent, :email_setup).id
      earlier = DateTime.add(DateTime.utc_now(), -121, :second)

      Repo.update_all(from(c in Platform.SignIn.SetupChallenge, where: c.id == ^id),
        set: [consumed_at: earlier]
      )

      assert redeem(sent, code).status == 400
      refute_received :provider_token_minted
    end

    test "a wrong code on the repeat path counts toward the burn and closes the path",
         %{conn: conn, user: user} do
      {sent, code} = code_requested(conn, user)
      assert redeem(sent, code).status == 302
      assert_received :provider_token_minted
      before = attempts(sent)
      assert redeem(sent, "WRONGCODE").status == 400
      assert attempts(sent) > before
      after_wrong = attempts(sent)
      assert redeem(sent, code).status == 400
      assert attempts(sent) >= after_wrong
      refute_received :provider_token_minted
    end

    test "a repeat that arrives while the first redeem is still minting waits for its redirect",
         %{conn: conn, user: user} do
      {sent, code} = code_requested(conn, user)
      pending = get_session(sent, :email_setup)
      assert {:ok, _token} = EmailSetup.complete(pending, code)
      assert EmailSetup.recall_redirect(pending, 0) == :error
      waiting = Task.async(fn -> EmailSetup.recall_redirect(pending, 2_000) end)
      assert :ok = EmailSetup.remember_redirect(pending, "https://idp.example.test/lc/X", %{})
      assert {:ok, "https://idp.example.test/lc/X", %{}} = Task.await(waiting, 3_000)
    end

    test "the sweep drops redeemed redirects and closed tombstones once their deadline passes" do
      alias Platform.SignIn.{EmailSetupRateLimit, RedeemedRedirect}
      table = EmailSetupRateLimit.redirects_table()
      now_ms = System.system_time(:millisecond)
      [past, live, closed] = for _ <- 1..3, do: Ecto.UUID.generate()

      entry = fn id, expires_at ->
        %RedeemedRedirect{
          challenge_id: id,
          binding_digest: "d",
          expires_at: expires_at,
          location: "/lc/x",
          session: %{}
        }
      end

      # Deadlines stored as the real path stores them: unix milliseconds.
      :ok = EmailSetupRateLimit.store_redirect(entry.(past, now_ms - 1_000))
      :ok = EmailSetupRateLimit.store_redirect(entry.(live, now_ms + 120_000))
      :ok = EmailSetupRateLimit.close_redirect(closed, now_ms - 1_000)

      send(EmailSetupRateLimit, :sweep)
      _ = :sys.get_state(EmailSetupRateLimit)

      assert :ets.lookup(table, past) == []
      assert :ets.lookup(table, closed) == []
      assert [{^live, _, %RedeemedRedirect{}}] = :ets.lookup(table, live)
    end
  end
end
