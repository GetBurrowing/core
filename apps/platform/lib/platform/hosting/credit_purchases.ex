defmodule Platform.Hosting.CreditPurchases do
  @moduledoc """
  Buying Burrow credits from the app (task 01a29583 stage 4): who may, where it
  is offered, and how far the latest purchase has come.

  ## Who may

  `may_buy?/1` is an install admin (`Platform.Tenancy.root_admin?/1`) who is not
  the vendor's support user: that one is an admin while a support session runs,
  and must not spend the customer's money. The route asks the session as well
  (`PlatformWeb.HostingCreditsController`).

  ## Where it is offered

  `offer_buy?/2` is the ONE question every buy or add link asks, on every
  surface. It is false while the install is stopped over an unpaid invoice; while a
  payment is under way; in
  the iPhone and Android apps, whose stores have rules about buying, unless
  `config :platform, :credits_buy_in_phone_apps` is true; and until the page has
  connected, because only then is it known where the page runs. This decides what
  is shown, not what is allowed.

  It knows of the invoice what the last check said and whether a call was refused
  over it. A page that has just read a balance knows more
  (`PlatformWeb.AgentUsageCopy.invoice_unpaid?/3`); for it `offer_unless_refused?/2`
  leaves the refusal out.

  ## How far it has come

  `view/0` reads what Burrow Cloud last told (`Platform.Hosting.GatewayRoute`):

    * `:waiting`: the payment is being confirmed;
    * `:still_waiting`: for 30 seconds or more;
    * `:no_answer`: the payment provider gave no answer, so nobody knows;
    * `:failed`: it didn't go through;
    * `:buy`: nothing is under way, whether credits are on or off.

  That credits are on says nothing about a payment: for a second purchase they
  were on already. Only this purchase's own state ends the first three.
  """

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Hosting.AgentUsage.Gateway
  alias Platform.Tenancy

  @still_waiting_seconds 30

  @type state :: :buy | :waiting | :still_waiting | :no_answer | :failed
  @type view :: %{
          state: state(),
          credits_on?: boolean(),
          suspended?: boolean(),
          refused?: boolean(),
          support_contact: String.t() | nil,
          changes_in_ms: non_neg_integer() | nil
        }

  @doc "Whether `user` (or the user with this id) may buy credits for the install."
  @spec may_buy?(term()) :: boolean()
  def may_buy?(%User{support_vendor: true}), do: false
  def may_buy?(%User{} = user), do: Tenancy.root_admin?(user)
  def may_buy?(id) when is_binary(id), do: id |> Accounts.get_user() |> may_buy?()
  def may_buy?(_nobody), do: false

  @doc """
  Whether to show `user` a link to buy or add credits: the one rule, for every place that
  has such a link. `store_app` is true in the iPhone and Android apps, false in a browser
  and the Mac app, nil until the page has connected. Never while the install is stopped
  over an unpaid invoice, which is settled first, nor while a payment is under way.
  """
  @spec offer_buy?(term(), boolean() | nil) :: boolean()
  def offer_buy?(user, store_app),
    do: offer_unless_refused?(user, store_app) and not refused_over_invoice?()

  @doc "`offer_buy?/2` for a page that weighs a refusal over the invoice itself."
  @spec offer_unless_refused?(term(), boolean() | nil) :: boolean()
  def offer_unless_refused?(user, store_app),
    do: buyer?(user, store_app) and not settling?(view().state)

  @doc """
  Whether `user` buys credits here at all: `offer_buy?/2`, or a payment is under way.
  Only for a place that says how that payment is going.
  """
  @spec buys_here?(term(), boolean() | nil) :: boolean()
  def buys_here?(user, store_app),
    do: buyer?(user, store_app) and not refused_over_invoice?()

  defp buyer?(user, store_app),
    do: not view().suspended? and ever_offered?(user, store_app)

  @doc """
  Whether `offer_buy?/2` can become true for `user` on this page while it is open. The
  rest of that rule changes with Burrow Cloud's news.
  """
  @spec ever_offered?(term(), boolean() | nil) :: boolean()
  def ever_offered?(user, store_app), do: place?(store_app) and may_buy?(user)

  @doc "Whether the standing refusal is one over an unpaid invoice."
  @spec refused_over_invoice?() :: boolean()
  def refused_over_invoice?,
    do: match?(%{code: :ai_usage_suspended}, Gateway.impl().last_refusal())

  defp place?(false), do: true

  defp place?(true),
    do: Application.get_env(:platform, :credits_buy_in_phone_apps, false) == true

  defp place?(_unknown), do: false

  @doc """
  The latest purchase as a card shows it. `changes_in_ms`: when `:waiting`
  becomes `:still_waiting` without any news, else nil.
  """
  @spec view(DateTime.t()) :: view()
  def view(now \\ DateTime.utc_now()) do
    entitlement = Gateway.impl().entitlement()
    {state, changes_in_ms} = state(entitlement[:credit_purchase], now)

    %{
      state: state,
      credits_on?: entitlement.agent_credits == true,
      suspended?: entitlement[:ai_usage_suspended] == true,
      refused?: refused_over_invoice?(),
      support_contact: entitlement[:support_contact],
      changes_in_ms: changes_in_ms
    }
  end

  defp state(%{state: :confirming, since: since}, now) do
    left = @still_waiting_seconds * 1000 - DateTime.diff(now, since, :millisecond)
    if left > 0, do: {:waiting, left}, else: {:still_waiting, nil}
  end

  defp state(%{state: :unresolved}, _now), do: {:no_answer, nil}
  defp state(%{state: :failed}, _now), do: {:failed, nil}
  defp state(_open_credited_closed_or_none, _now), do: {:buy, nil}

  @doc "Whether a payment is under way: nothing may be bought until it ends."
  @spec settling?(state()) :: boolean()
  def settling?(state), do: state in [:waiting, :still_waiting, :no_answer]
end
