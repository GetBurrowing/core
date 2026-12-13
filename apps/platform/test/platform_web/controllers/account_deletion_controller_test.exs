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
