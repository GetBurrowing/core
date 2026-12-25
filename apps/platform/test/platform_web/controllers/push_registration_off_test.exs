defmodule PlatformWeb.PushRegistrationOffTest do
  @moduledoc """
  `PUSH_REGISTRATION_OFF` (task 01a2ab9f, preview trial): an install that
  shares another install's database must not create, move or delete the
  phone's push row. See `Platform.Mobile.push_registration_off?/0`.

  The shape under test is one app copy (one `app_install_id`, one push
  token) signed in twice on one database: session A is the other install,
  session B is this one. With the setting off the existing tests in
  `app_api_controller_test.exs` and `app_meetings_controller_test.exs` pin
  today's behaviour; the "off" cases here pin the same steps in this shape,
  so the two halves can be read side by side.
  """

  # The setting is application env.
  use PlatformWeb.ConnCase, async: false

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Mobile
  alias Platform.Mobile.AppSession
  alias Platform.Mobile.ApnsDevice
  alias Platform.Mobile.ApnsVoipDevice
  alias Platform.Repo

  @install "install-one-app-copy"
  @token String.duplicate("d1ce", 16)
  @voip_token String.duplicate("f00dbabe", 8)

  setup %{conn: conn} do
    previous = Application.get_env(:platform, :push_registration_off)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:platform, :push_registration_off)
      else
        Application.put_env(:platform, :push_registration_off, previous)
      end
    end)

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "push_off_#{n}@example.com",
        name: "Push Off User",
        oidc_sub: "oidc-push-off-#{n}"
      })

    a = app_session!(user)
    b = app_session!(user)

    # The other install registered the phone: one row, session A.
    off()
    assert json_response(register(conn, a.token), 200) == %{"registered" => true}
    assert json_response(register_voip(conn, a.token), 200) == %{"registered" => true}

    %{conn: conn, user: user, a: a, b: b}
  end

  defp off, do: Application.put_env(:platform, :push_registration_off, false)
  defp on, do: Application.put_env(:platform, :push_registration_off, true)

  defp app_session!(user) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    {:ok, code} = Mobile.issue_exchange_code(user, challenge)
    {:ok, result} = Mobile.exchange_code(code, verifier, %{app_install_id: @install})
    result
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  defp register(conn, token) do
    conn
    |> bearer(token)
    |> post("/api/app/devices", %{
      "token" => @token,
      "environment" => "sandbox",
      "bundle_id" => "com.kobo-ai.burrow",
      "app_install_id" => @install
    })
  end

  defp register_voip(conn, token) do
    conn
    |> bearer(token)
    |> post("/api/app/voip_devices", %{
      "token" => @voip_token,
      "environment" => "sandbox",
      "bundle_id" => "com.kobo-ai.burrow",
      "app_install_id" => @install
    })
  end

  # {number of rows, the session each row names}, for both tables.
  defp rows(user) do
    {Enum.map(Mobile.list_devices(user), & &1.app_session_id),
     Enum.map(Mobile.list_voip_devices(user), & &1.app_session_id)}
  end

  defp revoked?(session), do: Repo.get!(AppSession, session.id).revoked_at != nil

  describe "setting off (today's behaviour, in this shape)" do
    test "registering on B moves both rows to B's session", ctx do
      assert rows(ctx.user) == {[ctx.a.session.id], [ctx.a.session.id]}

      assert json_response(register(ctx.conn, ctx.b.token), 200) == %{"registered" => true}
      assert json_response(register_voip(ctx.conn, ctx.b.token), 200) == %{"registered" => true}

      assert rows(ctx.user) == {[ctx.b.session.id], [ctx.b.session.id]}
    end

    test "removing the install on B deletes the rows", ctx do
      conn = ctx.conn |> bearer(ctx.b.token) |> delete("/api/app/devices/#{@install}")
      assert response(conn, 204)
      assert rows(ctx.user) == {[], []}
    end

    test "signing out on B, after B registered, deletes the rows", ctx do
      register(ctx.conn, ctx.b.token)
      register_voip(ctx.conn, ctx.b.token)
      conn = ctx.conn |> bearer(ctx.b.token) |> delete("/api/app/session")
      assert response(conn, 204)
      assert revoked?(ctx.b.session)
      assert rows(ctx.user) == {[], []}
    end

    test "ending B's session on the server, after B registered, deletes the rows", ctx do
      register(ctx.conn, ctx.b.token)
      register_voip(ctx.conn, ctx.b.token)
      {:ok, _} = Mobile.revoke_session(ctx.b.session)
      assert rows(ctx.user) == {[], []}
    end
  end

  describe "setting on" do
    setup do
      on()
      :ok
    end

    test "registering on B answers as a success and leaves both rows on A's session", ctx do
      before = {Repo.all(ApnsDevice), Repo.all(ApnsVoipDevice)}

      assert json_response(register(ctx.conn, ctx.b.token), 200) == %{"registered" => true}
      assert json_response(register_voip(ctx.conn, ctx.b.token), 200) == %{"registered" => true}

      assert rows(ctx.user) == {[ctx.a.session.id], [ctx.a.session.id]}
      # Not one field of either row changed.
      assert {Repo.all(ApnsDevice), Repo.all(ApnsVoipDevice)} == before
    end

    test "a first registration on B creates no row", ctx do
      Repo.delete_all(ApnsDevice)
      Repo.delete_all(ApnsVoipDevice)

      assert json_response(register(ctx.conn, ctx.b.token), 200) == %{"registered" => true}
      assert json_response(register_voip(ctx.conn, ctx.b.token), 200) == %{"registered" => true}

      assert rows(ctx.user) == {[], []}
    end

    test "removing the install on B answers 204 and deletes nothing", ctx do
      conn = ctx.conn |> bearer(ctx.b.token) |> delete("/api/app/devices/#{@install}")
      assert response(conn, 204)
      assert rows(ctx.user) == {[ctx.a.session.id], [ctx.a.session.id]}
    end

    test "signing out on B revokes B's bearer and keeps the rows", ctx do
      conn = ctx.conn |> bearer(ctx.b.token) |> delete("/api/app/session")
      assert response(conn, 204)
      assert revoked?(ctx.b.session)
      refute revoked?(ctx.a.session)
      assert rows(ctx.user) == {[ctx.a.session.id], [ctx.a.session.id]}
    end

    test "ending a session on the server keeps rows that name it", ctx do
      # Rows that got onto B's session before the setting was switched on.
      off()
      register(ctx.conn, ctx.b.token)
      register_voip(ctx.conn, ctx.b.token)
      on()

      {:ok, _} = Mobile.revoke_session(ctx.b.session)

      assert revoked?(ctx.b.session)
      assert rows(ctx.user) == {[ctx.b.session.id], [ctx.b.session.id]}
    end
  end

  describe "the page" do
    defp page(conn, user) do
      n = System.unique_integer([:positive])
      {:ok, space} = Chat.create_space(%{name: "Push Off Space", slug: "push-off-#{n}"})

      conn
      |> init_test_session(current_user_id: user.id)
      |> get(~p"/chat/#{space.slug}")
      |> html_response(200)
    end

    test "says nothing about registration without the setting", ctx do
      Application.delete_env(:platform, :push_registration_off)
      refute page(ctx.conn, ctx.user) =~ "data-registration"
    end

    test "tells the push hook not to register when the setting is on", ctx do
      on()
      html = page(ctx.conn, ctx.user)
      assert html =~ ~r/id="push-subscribe"[^>]*data-registration="off"/
    end
  end
end
