defmodule PlatformWeb.AccountDeletionController do
  @moduledoc """
  `POST /account/delete`: a signed-in person deletes their own account (task
  01a1934d stage 2, App Store guideline 5.1.1(v)).

  Behind `:browser` (CSRF protected) and `:require_auth`, so only a browser
  session of a human user reaches it: agents authenticate with bearers on
  other pipelines and never hold a `:current_user_id` session. A request with
  no session, or a replay after the deletion (the session is dropped and the
  row archived), is redirected to `/auth/login` by `RequireAuth` before this
  module runs, so nothing is deleted twice.

  The Settings sheet sends `confirm=DELETE`; anything else is refused and
  the sheet reopens. On success the session is dropped and the browser goes
  to `/auth/logout`, which the iOS shell's `NavigationPolicy` reads as a
  sign-out and returns to the install picker. The sole-admin refusal reopens
  the sheet, which renders it inline.
  """
  use PlatformWeb, :controller

  alias Platform.Accounts
  alias Platform.Accounts.User

  @confirm_word "DELETE"

  @doc "The word the person types to confirm."
  def confirm_word, do: @confirm_word

  def delete(%{assigns: %{current_user: %User{} = user}} = conn, %{"confirm" => @confirm_word}) do
    case Accounts.delete_own_account(user) do
      {:ok, _deleted} ->
        conn
        |> configure_session(drop: true)
        |> redirect(to: ~p"/auth/logout")

      {:error, :sole_admin} ->
        redirect(conn, to: ~p"/settings?sheet=delete_account&error=sole_admin")

      {:error, _reason} ->
        redirect(conn, to: ~p"/settings?sheet=delete_account&error=failed")
    end
  end

  def delete(conn, _params),
    do: redirect(conn, to: ~p"/settings?sheet=delete_account")
end
