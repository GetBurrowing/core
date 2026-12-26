defmodule PlatformWeb.AccountDeletionControllerTest do
  @moduledoc """
  Task 01a1934d stage 2: `POST /account/delete`, a person deleting their own
  account from the Settings sheet.
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.ExternalUserFixtures

  alias Platform.Accounts
  alias Platform.Repo

  # A member beside an unrelated admin, so the sole-admin rule never fires
  # unless a test asks for it.
  defp member! do
    org = Platform.Tenancy.get_root_org()

    admin = create_user!()
    plain_member!(admin, org, "admin")
    user = create_user!()
    plain_member!(user, org)
    {user, admin}
  end

  defp signed_in(conn, user), do: init_test_session(conn, current_user_id: user.id)

  test "deletes the signed-in user, drops the session and goes to /auth/logout", %{conn: conn} do
    {user, _admin} = member!()

    conn = conn |> signed_in(user) |> post(~p"/account/delete", %{"confirm" => "DELETE"})

    assert redirected_to(conn) == "/auth/logout"
    assert conn.private[:plug_session_info] == :drop
    assert %DateTime{} = Repo.reload!(user).deleted_at
  end

  # Task 01a2b09a. Signs in through the callback, so the rows are the real ones.
  describe "the audit trail after signing in, being refused, invited and deleting" do
    @address {203, 0, 113, 7}
    @email "dana@example.test"

    setup do
      on_exit(fn -> Application.delete_env(:platform, :oidc_mock_response) end)
    end

    defp sign_in!(sub, email) do
      claims = %{"sub" => sub, "email" => email, "name" => "Dana Delete"}

      Application.put_env(
        :platform,
        :oidc_mock_response,
        {:ok, %{user: claims, userinfo: claims, id_token: claims, token: %{"id_token" => "t"}}}
      )

      build_conn() |> from_address() |> get(~p"/auth/login")

      from_address(build_conn())
      |> init_test_session(oidc_session_params: %{state: "s", nonce: "n"})
      |> get(~p"/auth/oidc/callback?code=c&state=s")
    end

    defp from_address(conn), do: %{conn | remote_ip: @address}

    defp holding(value) do
      Repo.query!(
        "SELECT event_type FROM audit_events e WHERE strpos(lower(row_to_json(e)::text), lower($1)) > 0",
        [value]
      ).rows
    end

    test "a sign-in's start and a request without a session store no address; a refusal does" do
      build_conn() |> from_address() |> get(~p"/auth/login")
      build_conn() |> from_address() |> get(~p"/settings")

      assert [%{action: "redirect"}] = Platform.Audit.list(event_type: "platform.auth.login")

      assert [%{metadata: %{"reason" => "no_session"}}] =
               Platform.Audit.list(event_type: "platform.auth.access_blocked")

      assert holding("203.0.113.7") == []

      refused =
        build_conn()
        |> from_address()
        |> init_test_session(oidc_session_params: %{state: "s", nonce: "n"})
        |> get(~p"/auth/oidc/callback?code=c&state=forged")

      assert refused.status == 401
      {user, _admin} = member!()
      {:ok, _} = Accounts.archive_user(user, reason: "test")
      build_conn() |> from_address() |> signed_in(user) |> get(~p"/settings")

      assert Enum.sort(holding("203.0.113.7")) ==
               [["platform.auth.access_blocked"], ["platform.auth.callback"]]
    end

    # A guest link of a meeting whose slug is "meetings" ends up behind the
    # sign-in check, with its token in the path.
    test "a refused request stores the route's pattern when the path holds a token" do
      token = String.duplicate("Tok3n", 20)
      {user, _admin} = member!()
      {:ok, _} = Accounts.archive_user(user, reason: "test")

      build_conn() |> get("/meetings/" <> token)
      build_conn() |> signed_in(user) |> get("/meetings/" <> token)
      build_conn() |> get("/meetings/weekly")

      assert ["/meetings/:slug", "/meetings/:slug", "/meetings/weekly"] =
               [event_type: "platform.auth.access_blocked"]
               |> Platform.Audit.list()
               |> Enum.map(& &1.resource_id)

      assert holding(token) == []
    end

    test "holds neither the email nor the address, and still holds the rows" do
      {_user, admin} = member!()

      signed_in = sign_in!("sub-dana", @email)
      person = Platform.Accounts.get_user(get_session(signed_in, :current_user_id))
      assert person.email == @email

      # Refused twice: a second identity with the same address, and while archived.
      assert sign_in!("sub-dana-2", @email).status == 401
      {:ok, archived} = Accounts.archive_user(person, reason: "test")
      assert sign_in!("sub-dana", @email).status == 403
      {:ok, _} = Accounts.unarchive_user(archived)

      {:ok, _} =
        Platform.Audit.record(%{
          event_type: "platform.people.invited",
          action: "invited",
          actor_type: "user",
          actor_id: admin.id,
          metadata: %{email: "Dana@Example.test", name: "Dana Delete"}
        })

      assert length(holding(@email)) >= 4
      assert length(holding("203.0.113.7")) >= 3

      facts = fn ->
        Repo.query!(
          "SELECT id, inserted_at, event_type, action, actor_id FROM audit_events ORDER BY id"
        ).rows
      end

      before = facts.()

      # A browser that follows the redirect ends on /auth/logout, signed out.
      deleted =
        build_conn()
        |> from_address()
        |> signed_in(person)
        |> post(~p"/account/delete", %{"confirm" => "DELETE"})

      assert redirected_to(deleted) == "/auth/logout"
      build_conn() |> from_address() |> get(~p"/auth/logout")

      # A second browser that is still signed in.
      build_conn() |> from_address() |> signed_in(person) |> get(~p"/settings")
      build_conn() |> from_address() |> signed_in(person) |> get(~p"/auth/logout")

      assert holding(@email) == []
      assert holding("Dana Delete") == []
      assert holding("203.0.113.7") == []
      assert Enum.take(facts.(), length(before)) == before
    end
  end

  test "an unauthenticated request is sent to login and deletes nothing", %{conn: conn} do
    {user, _admin} = member!()

    conn = post(conn, ~p"/account/delete", %{"confirm" => "DELETE"})

    assert redirected_to(conn) == "/auth/login"
    assert is_nil(Repo.reload!(user).deleted_at)
  end

  test "a request without a CSRF token is refused and deletes nothing" do
    {user, _admin} = member!()

    # `Phoenix.ConnTest.post/3` skips CSRF protection; call the endpoint
    # directly so `:protect_from_forgery` runs as it does for a browser.
    assert_error_sent(403, fn ->
      Plug.Test.conn(:post, "/account/delete", %{"confirm" => "DELETE"})
      |> Plug.Test.init_test_session(%{current_user_id: user.id})
      |> PlatformWeb.Endpoint.call(PlatformWeb.Endpoint.init([]))
    end)

    assert is_nil(Repo.reload!(user).deleted_at)
  end

  test "a replayed POST after the deletion gets a 302 to login, not a second delete",
       %{conn: conn} do
    {user, _admin} = member!()

    first = conn |> signed_in(user) |> post(~p"/account/delete", %{"confirm" => "DELETE"})
    assert redirected_to(first) == "/auth/logout"
    stamped = Repo.reload!(user).deleted_at

    # The same cookie session replayed: the row is archived, so RequireAuth
    # drops the session and bounces before the controller runs.
    replay =
      build_conn() |> signed_in(user) |> post(~p"/account/delete", %{"confirm" => "DELETE"})

    assert redirected_to(replay) == "/auth/login"
    assert Repo.reload!(user).deleted_at == stamped
  end

  test "without the typed word it reopens the sheet and deletes nothing", %{conn: conn} do
    {user, _admin} = member!()

    conn = conn |> signed_in(user) |> post(~p"/account/delete", %{"confirm" => "delete"})

    assert redirected_to(conn) == "/settings?sheet=delete_account"
    assert is_nil(Repo.reload!(user).deleted_at)
  end

  test "the sole admin is sent back to the sheet with the refusal", %{conn: conn} do
    org = Platform.Tenancy.get_root_org()

    user = create_user!()
    plain_member!(user, org, "admin")
    assert Accounts.sole_admin?(user)

    conn = conn |> signed_in(user) |> post(~p"/account/delete", %{"confirm" => "DELETE"})

    assert redirected_to(conn) == "/settings?sheet=delete_account&error=sole_admin"
    assert is_nil(Repo.reload!(user).deleted_at)
  end
end
