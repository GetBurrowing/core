defmodule PlatformWeb.Components.CreditsCard do
  @moduledoc """
  Buying Burrow credits, on every surface that offers it (task 01a29583 stage
  4; canvas 01a29f47 rev 3, "Card states"): what became of the latest payment, or
  why the last press led nowhere, and the one or two things to do about it.
  `buying` is the `:buying` assign of `PlatformWeb.CreditsBuying`.

  A payment under way outranks everything, and while it lasts there is no
  button that buys. No line holds an amount.

  The `role=status` region is there from the first render, empty or not, so that
  a screen reader hears each change once. The `CreditsCard` hook moves the focus
  only when the element that had it went away, to the first of `focus` on the page.
  """
  use Phoenix.Component

  alias Platform.Hosting.CreditPurchases

  @lines %{
    waiting: "Confirming your payment. This page updates by itself.",
    still_waiting: "Your payment is taking longer than usual. Don't pay again.",
    no_answer: "We can't confirm this payment. Contact support before you pay again.",
    failed: "Your payment didn't go through.",
    unreachable: "Couldn't open the purchase page. Try again in a minute.",
    sales_off: "Burrow credits can't be bought right now.",
    not_linked: "This install isn't linked to Burrow Cloud, so it can't buy credits.",
    install_needs_update: "This install needs an update before you can buy credits.",
    install_cannot_be_checked: "We can't check this install right now. Please try again later."
  }

  @sells [:buy, :failed, :unreachable]
  @checks [:still_waiting, :no_answer]
  @supports [:no_answer, :not_linked]

  attr :id, :string, default: "credits-card"
  attr :buying, :map, default: nil
  attr :heading?, :boolean, default: false, doc: "a card of its own, titled Burrow credits"
  attr :focus, :string, required: true, doc: "ids to focus when the focused element went away"
  attr :class, :any, default: nil

  attr :invoice_unpaid?, :boolean,
    default: nil,
    doc: "what a page that reads the balance found; else `buying` says whether a call was refused"

  def card(%{buying: nil} = assigns), do: ~H""

  def card(assigns) do
    unpaid? =
      if is_nil(assigns.invoice_unpaid?),
        do: assigns.buying.refused?,
        else: assigns.invoice_unpaid?

    buying = %{assigns.buying | offer?: assigns.buying.offer? and not unpaid?}
    state = state(buying)

    assigns =
      assigns
      |> assign(:buying, buying)
      |> assign(:state, state)
      |> assign(:line, line(state, buying))
      |> assign(:buy, (state in @sells and buying.offer?) && buy_label(buying))
      |> assign(:check?, state in @checks)
      |> assign(:contact, state in @supports && buying.support_contact)

    ~H"""
    <div
      id={@id}
      phx-hook="CreditsCard"
      data-role="credits-card"
      data-state={@state}
      data-focus={"#{@id}-heading #{@focus}"}
      class={(@line || @buy) && ["space-y-3", @class]}
    >
      <h4
        :if={@heading? && (@line || @buy)}
        id={"#{@id}-heading"}
        tabindex="-1"
        class="text-base font-semibold text-base-content"
      >
        Burrow credits
      </h4>
      <div role="status" data-role="credits-card-status">
        <p :if={@line} class="flex items-start gap-2 text-sm text-base-content">
          <span
            :if={@state == :failed}
            class="hero-x-circle mt-0.5 size-5 shrink-0 text-error"
            aria-hidden="true"
          />
          <span>{@line}</span>
        </p>
      </div>
      <div :if={@buy || @check? || @contact} class="flex flex-wrap gap-2">
        <a
          :if={@buy}
          id={"#{@id}-buy"}
          href={@buying.href}
          data-role="credits-buy"
          class={["btn min-h-11", if(@buying.credits_on?, do: "btn-outline", else: "btn-primary")]}
        >
          {@buy}
        </a>
        <a
          :if={@contact}
          id={"#{@id}-contact"}
          href={@contact}
          data-role="credits-contact"
          class="btn btn-outline min-h-11"
        >
          Contact support
        </a>
        <button
          :if={@check?}
          type="button"
          id={"#{@id}-check"}
          phx-click="credits_check_again"
          data-role="credits-check"
          class="btn btn-outline min-h-11"
        >
          Check again
        </button>
      </div>
    </div>
    """
  end

  @doc "What the card shows: a payment under way first, then why a press led nowhere."
  @spec state(map()) :: atom()
  def state(%{state: state, error: error}) do
    if CreditPurchases.settling?(state), do: state, else: error || state
  end

  # Before the first purchase, the line says what the button is for. With credits
  # on the button stands alone, and without a button there is nothing to say.
  defp line(:buy, %{offer?: true, credits_on?: false}), do: "Buy credits, then pick a model."
  defp line(state, _buying), do: @lines[state]

  defp buy_label(%{credits_on?: true}), do: "Add credits"
  defp buy_label(_buying), do: "Buy Burrow credits"
end
