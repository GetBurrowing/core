defmodule PlatformWeb.CreditsBuying do
  @moduledoc """
  What a page with a buy or add button keeps about buying Burrow credits (task
  01a29583 stage 4), for `PlatformWeb.Components.CreditsCard`.

  `init/3` in the page's `mount/3` assigns `:buying` and handles the card's
  events and the news from `Platform.Hosting.GatewayRoute.subscribe/0`. The news
  goes on to the page's own `handle_info/2`, which may want to read its figures
  again; the page needs a clause for `:hosting_entitlement`.

  `:buying` is nil for anyone but an install admin on an install linked to
  Burrow Cloud: they see neither a button nor how a payment is going.

  `?credits=` in the address is either a refusal, shown in the card until there
  is news, or `returned`, which starts a few early looks and is never itself
  shown as a payment: anyone can type it.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias Platform.Hosting.{AgentUsage, CloudLink, CreditPurchases, GatewayRoute}
  alias Platform.Tenancy

  @returned_path "/hosting/credits/returned"
  @look_again_ms 5_000

  @errors %{
    "sales_off" => :sales_off,
    "not_linked" => :not_linked,
    "install_needs_update" => :install_needs_update,
    "install_cannot_be_checked" => :install_cannot_be_checked,
    "unreachable" => :unreachable
  }

  @doc "Where Burrow Cloud leads a buyer back to; it leads on to the page."
  def returned_path, do: @returned_path

  @doc "The address of the buy link on `page`, a path on this install."
  @spec buy_href(String.t()) :: String.t()
  def buy_href(page) do
    return_to = @returned_path <> "?" <> URI.encode_query(to: page)
    "/hosting/credits/buy?" <> URI.encode_query(return_to: return_to)
  end

  @doc "Assign `:buying` for `page` (its path, with a fragment if it has one)."
  def init(socket, params, page) do
    if AgentUsage.hosting_state() != :self_hosted and
         Tenancy.root_admin?(socket.assigns[:current_user_record]) do
      if connected?(socket) do
        GatewayRoute.subscribe()

        # Something may have been paid with nobody saying so.
        if params["credits"] == "returned",
          do: CloudLink.refresh_after_purchase(),
          else: CloudLink.refresh_async()
      end

      socket
      |> assign(:buying, %{href: buy_href(page), error: @errors[params["credits"]], looked: nil})
      |> attach_hook(:credits_buying_events, :handle_event, &handle_event/3)
      |> attach_hook(:credits_buying_news, :handle_info, &handle_info/2)
      |> look()
    else
      assign(socket, :buying, nil)
    end
  end

  defp handle_event("credits_check_again", _params, socket) do
    CloudLink.refresh_after_purchase(check: true)
    {:halt, socket}
  end

  # The page became visible again, perhaps after a purchase in another window.
  defp handle_event("credits_visible", _params, socket) do
    now = System.monotonic_time(:millisecond)

    case socket.assigns.buying.looked do
      at when is_integer(at) and now - at < @look_again_ms ->
        {:halt, socket}

      _ ->
        CloudLink.refresh_async()
        {:halt, assign(socket, :buying, %{socket.assigns.buying | looked: now})}
    end
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_info(:hosting_entitlement, socket) do
    # Another node may have written it.
    GatewayRoute.reset_cache()
    {:cont, socket |> assign(:buying, %{socket.assigns.buying | error: nil}) |> look()}
  end

  defp handle_info(:credits_waited, socket), do: {:halt, look(socket)}
  defp handle_info(_message, socket), do: {:cont, socket}

  defp look(socket) do
    view = CreditPurchases.view()

    if view.changes_in_ms && connected?(socket),
      do: Process.send_after(self(), :credits_waited, view.changes_in_ms + 50)

    offer? =
      CreditPurchases.offer_unless_refused?(
        socket.assigns.current_user_record,
        socket.assigns[:store_app]
      )

    assign(socket, :buying, socket.assigns.buying |> Map.merge(view) |> Map.put(:offer?, offer?))
  end
end
