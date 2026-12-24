defmodule PlatformWeb.Components.ConnectCredits do
  @moduledoc """
  The Burrow credits card at the top of Connect your AI (task 01a29583 stage 5;
  canvas 01a29f47 rev 3): one card that keeps its place and only changes its
  contents. Around the payment it is `PlatformWeb.Components.CreditsCard`, as on the
  Agent usage panel; with credits on it goes on to the model and the agent.

  `step/1` says what it holds, in this order:

    * `:payment`: a payment is under way, or credits are off;
    * `{:stopped, line, action}`: agents can't use credits now
      (`PlatformWeb.AgentUsageCopy.panel_stop/3`), so there is no model to pick. A
      limit on transcription alone stops no agent and isn't one of these;
    * `:done`: the agent is set to use credits. Whether it runs is not said here;
    * `:pick`: the models, or why there are none.

  What went wrong with a payment, or with the last press on Add credits, stays
  above all but the first.
  """
  use Phoenix.Component

  alias Platform.Agents.NativeLogin
  alias Platform.Hosting.CreditPurchases
  alias PlatformWeb.AgentUsageCopy, as: Copy
  alias PlatformWeb.Components.CreditsCard
  alias PlatformWeb.ControlCenter.MeteredPicker

  @type step :: :payment | {:stopped, String.t(), atom() | nil} | :done | :pick

  @doc """
  Whether the page has the card: not on an install without Burrow Cloud, and in a
  phone app only once there is something to do or to say besides buying.
  """
  @spec shown?(map() | nil) :: boolean()
  def shown?(nil), do: false

  def shown?(%{offer?: offer?, credits_on?: credits_on?, state: state}),
    do: offer? or credits_on? or state != :buy

  @doc "What the card holds, from `PlatformWeb.CreditsBuying`'s assign, the agent and the picker."
  @spec step(map(), Platform.Agents.Agent.t() | nil, map() | nil) :: step()
  def step(buying, agent, picker) do
    if CreditPurchases.settling?(buying.state) or not buying.credits_on? or is_nil(picker) do
      :payment
    else
      case stop(buying, picker) do
        {line, action} -> {:stopped, line, action}
        nil -> if NativeLogin.metered?(agent), do: :done, else: :pick
      end
    end
  end

  defp stop(buying, picker) do
    refusal =
      case Map.get(picker, :refusal) do
        %{limit: "dictation"} -> nil
        refusal -> refusal
      end

    case Copy.panel_stop(picker.usage, refusal, suspended?(buying, picker)) do
      {line, nil} -> {line, raise_limit(picker.usage)}
      stop -> stop
    end
  end

  # The balance read just now, or the last check: either is enough.
  defp suspended?(buying, picker),
    do: buying.suspended? or Copy.suspended?(picker && picker.usage)

  # The panel has Raise limit in its own place, so its line names no action.
  defp raise_limit(usage) do
    if Copy.stopped(usage) == :monthly_cap_reached and
         Copy.raise_or_ceiling(usage) == :raise_limit,
       do: :raise_limit
  end

  attr :buying, :map, required: true
  attr :agent, :any, required: true

  attr :picker, :map,
    default: nil,
    doc: "`MeteredPicker` state plus the `refusal` read before it, nil while credits are off"

  attr :connecting, :atom, default: nil, values: [nil, :connecting, :failed]
  attr :space, :any, default: nil, doc: "the Getting started space, once the agent has opened it"

  def card(assigns) do
    step = step(assigns.buying, assigns.agent, assigns.picker)

    assigns =
      assigns
      |> assign(:step, step)
      |> assign(:stopped, stopped_line(step))
      |> assign(:suspended?, suspended?(assigns.buying, assigns.picker))
      |> assign(:add?, match?({:stopped, _line, :add_credits}, step))
      |> assign(:model, model_name(assigns.agent, assigns.picker))
      |> assign(:connecting?, assigns.connecting == :connecting)

    ~H"""
    <CreditsCard.card
      buying={@buying}
      heading="h2"
      add?={@add?}
      stopped={@stopped}
      suspended?={@suspended?}
      focus="credits-card-heading"
      class="rounded-box border border-edge bg-base-100 p-4"
    >
      <div role="status" data-role="connect-credits-status" class="space-y-1">
        <%= case @step do %>
          <% {:stopped, _line, action} -> %>
            <p :if={action in [:update_card, :pay_invoice]} class="text-sm text-base-content">
              {Copy.contact_line(action)}
            </p>
          <% :done -> %>
            <p class="flex items-center gap-2 text-base font-medium text-base-content">
              <span class="hero-check-circle size-5 shrink-0" aria-hidden="true" />
              Connected to Burrow credits
            </p>
            <p :if={@model} data-role="connect-credits-model" class="text-base text-base-content">
              {@model}
            </p>
          <% :pick -> %>
            <.failed :if={@connecting == :failed} line="Couldn't connect." />
            <p :if={@picker.status == :failed} class="text-sm text-base-content">
              Couldn't load models.
            </p>
            <p :if={@picker.status == :none} class="text-sm text-base-content">
              {MeteredPicker.blocked_reason(@picker)}
            </p>
          <% :payment -> %>
        <% end %>
      </div>

      <.link
        :if={match?({:stopped, _line, :raise_limit}, @step)}
        navigate="/admin#agent-usage"
        data-role="connect-credits-raise-limit"
        class="btn btn-outline min-h-11"
      >
        {Copy.action_label(:raise_limit)}
      </.link>

      <.link
        :if={@step == :done && @space}
        id="connect-credits-continue"
        navigate={"/chat/#{@space.slug}"}
        class="btn btn-primary min-h-11"
      >
        Continue
      </.link>

      <button
        :if={@step == :pick && @picker.status == :failed}
        id="connect-credits-retry"
        type="button"
        phx-click="credits_models_retry"
        class="btn btn-outline min-h-11"
      >
        Retry
      </button>

      <form
        :if={@step == :pick && @picker.status in [:loading, :ready]}
        id="connect-credits-form"
        phx-change="credits_model"
        phx-submit="credits_connect"
        class="space-y-4"
      >
        <fieldset disabled={@connecting?} class="min-w-0">
          <MeteredPicker.model_list
            id="connect-credits-models"
            name="model"
            picker={@picker}
            on_show_all="credits_show_all"
          >
            <p :if={@picker.status == :loading} class="text-sm text-base-content">
              Loading models…
            </p>
          </MeteredPicker.model_list>
        </fieldset>
        <%!-- Never `disabled`: it would lose the focus while it connects. --%>
        <button
          :if={@picker.status == :ready}
          id="connect-credits-connect"
          type="submit"
          aria-disabled={to_string(@connecting?)}
          class="btn btn-primary min-h-11"
        >
          {connect_label(@connecting)}
        </button>
      </form>
    </CreditsCard.card>
    """
  end

  attr :line, :string, required: true

  defp failed(assigns) do
    ~H"""
    <p class="flex items-start gap-2 text-sm text-base-content">
      <span class="hero-x-circle mt-0.5 size-5 shrink-0 text-error" aria-hidden="true" />
      <span>{@line}</span>
    </p>
    """
  end

  defp stopped_line({:stopped, line, _action}), do: line
  defp stopped_line(_step), do: nil

  defp connect_label(:connecting), do: "Connecting…"
  defp connect_label(:failed), do: "Try again"
  defp connect_label(nil), do: "Connect"

  # Only from the offer: an id is no name.
  defp model_name(%{metadata: %{"usage" => %{"model" => id}}}, %{models: models}) do
    case Enum.find(models, &(&1["model"] == id)) do
      nil -> nil
      model -> MeteredPicker.display_name(model)
    end
  end

  defp model_name(_agent, _picker), do: nil
end
