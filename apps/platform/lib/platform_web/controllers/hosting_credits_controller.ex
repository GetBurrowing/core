defmodule PlatformWeb.HostingCreditsController do
  @moduledoc """
  Out to Burrow Cloud's purchase page and back (task 01a29583 stage 4).

  `GET /hosting/credits/buy?return_to=`: asks Burrow Cloud for a purchase link
  and redirects to it. Only for someone who may buy
  (`Platform.Hosting.CreditPurchases.may_buy?/1`), and never in a support session:
  the session is asked too, because the support user passes for an admin while
  it runs. A refusal goes back to the page with `credits=<code>`, which its card
  shows (`PlatformWeb.CreditsBuying`). The link itself is never logged.

  `GET /hosting/credits/returned?to=`: where Burrow Cloud sends the browser
  afterwards. It asks for no sign-in, because the phone and Mac apps open the
  purchase in the system browser, where the person is usually signed out: they
  read that they can go back, and nothing about this install. Signed in, it
  leads on to `to` with `credits=returned`, which proves nothing and only makes
  the page look again.
  """
  use PlatformWeb, :controller

  alias Platform.Accounts
  alias Platform.Hosting.{CloudLink, CreditPurchases, ReturnTo}
  alias PlatformWeb.CreditsBuying

  @fallback "/admin"

  def buy(conn, params) do
    if CreditPurchases.may_buy?(conn.assigns.current_user) and
         is_nil(get_session(conn, :support_session_id)) do
      open_purchase(conn, params["return_to"])
    else
      redirect(conn, to: "/access-denied?module=admin")
    end
  end

  defp open_purchase(conn, return_to) do
    case CloudLink.purchase_url(return_to) do
      {:ok, url} ->
        conn |> put_resp_header("referrer-policy", "no-referrer") |> redirect(external: url)

      # A payment is under way: the card says so once the state is here.
      {:error, :purchase_pending} ->
        CloudLink.refresh_async()
        redirect(conn, to: page(return_to))

      {:error, code} ->
        redirect(conn, to: ReturnTo.with_credits(page(return_to), Atom.to_string(code)))
    end
  end

  # The page the buyer was on: `return_to` leads there by way of `returned/2`.
  defp page(return_to) do
    with {:ok, path} <- ReturnTo.safe(return_to),
         %URI{path: path_only, query: query} <- URI.parse(path) do
      if path_only == CreditsBuying.returned_path(),
        do: to(URI.decode_query(query || "")),
        else: path
    else
      :error -> @fallback
    end
  end

  def returned(conn, params) do
    if signed_in?(conn) do
      redirect(conn, to: ReturnTo.with_credits(to(params), "returned"))
    else
      conn
      |> put_root_layout(false)
      |> put_layout(false)
      |> render(:returned, to: to(params))
    end
  end

  defp to(params) do
    case ReturnTo.safe(params["to"]) do
      {:ok, path} -> path
      :error -> @fallback
    end
  end

  # As `PlatformWeb.Plugs.RequireAuth` sees it; the page itself checks again.
  defp signed_in?(conn) do
    case get_session(conn, :current_user_id) do
      id when is_binary(id) -> match?(%{archived_at: nil}, Accounts.get_user(id))
      _ -> false
    end
  end
end
