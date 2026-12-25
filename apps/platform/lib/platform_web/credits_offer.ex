defmodule PlatformWeb.CreditsOffer do
  @moduledoc """
  Whether a chat or meeting page may offer its viewer to add credits right now, as one
  value that follows Burrow Cloud's news (task 01a29583 stage 7). Lines and notices read
  it; none asks `Platform.Hosting.CreditPurchases` for itself. Both kinds of page get it
  from `PlatformWeb.ChatLive.MeetingServiceHooks.attach/1`.

  `:offer_credits`:

    * `true` or `false`: `CreditPurchases.offer_buy?/2`, asked when the page opens and
      again at every `Platform.Hosting.GatewayRoute.subscribe/0` message;
    * `nil`, or not assigned (the chat inside a meeting): never on this page. The viewer isn't an install admin, the page runs in a
      phone app or doesn't say where, or the install isn't linked to Burrow Cloud. Then
      nothing is subscribed to.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Platform.Hosting.{AgentUsage, CreditPurchases, GatewayRoute}

  @doc "Assigns `:offer_credits` and follows the news. Safe to call twice."
  def attach(%{assigns: %{offer_credits: _}} = socket), do: socket

  def attach(socket) do
    if here?(socket) do
      if connected?(socket), do: GatewayRoute.subscribe()

      socket
      |> put_offer()
      |> attach_hook(:credits_offer_news, :handle_info, &handle_info/2)
    else
      assign(socket, :offer_credits, nil)
    end
  end

  # Goes on, for a notice that reads the value, and to the page's own clause.
  defp handle_info(:hosting_entitlement, socket) do
    # Another node may have written it.
    GatewayRoute.reset_cache()
    {:cont, put_offer(socket)}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp here?(socket) do
    socket.assigns[:root_admin?] == true and
      AgentUsage.hosting_state() != :self_hosted and
      CreditPurchases.ever_offered?(viewer(socket), socket.assigns[:store_app])
  end

  defp put_offer(socket) do
    offer? = CreditPurchases.offer_buy?(viewer(socket), socket.assigns[:store_app])
    assign(socket, :offer_credits, offer?)
  end

  defp viewer(socket), do: socket.assigns[:current_user_record] || socket.assigns[:current_user]
end
