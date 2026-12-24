defmodule PlatformWeb.Components.AgentUsagePanel do
  @moduledoc """
  The "Agent usage" panel in install admin (task 01a22e24 stage 4), shown
  ONLY while `Platform.Hosting.AgentUsage.metered_available?/0`. Copy and
  states follow canvas 01a22e21 rev 11 ("INSTALL ADMIN › Agent usage") and
  01a22e27 rev 9; every line comes from `PlatformWeb.AgentUsageCopy`.

  The page it sits on (`/admin`) is root-admin only, so every viewer here
  may see amounts.

    * one figure (spend this month when postpaid, the balance when prepaid),
      never coloured by amount, no meter bar;
    * the 90% warning strap and the stopped line when they apply;
    * "When usage stops, these stop: Agents and transcription";
    * Raise limit below the owner's ceiling (a field whose maximum is the
      ceiling), or the ceiling line at it;
    * a by-agent list for this month (NOT in the canvas; flagged for
      approval);
    * paused agents with Resume;
    * a failed read: "Your balance can't be loaded right now." (prepaid, or
      the mode unknown) or "This month's usage can't be loaded right now."
      (postpaid), by the link's `billing_mode`, and Retry, with NO figure
      (never a stale number);
    * the quiet lines (the figure's caption, the reset date, the contact
      lines) use the `secondary` slot (canvas 01a22e21 rev 11; task 01a22918
      stage 5).

  Task 01a22918 stage 4 extends this panel rather than adding a second one,
  so agent usage has one place and one figure (`spent_millicredits` from
  `/balance`):

    * the stop line also reads the standing TRANSCRIPTION refusal the meeting
      relay recorded (`AgentUsage.last_refusal/0`) and suspension (an unpaid
      invoice), through `PlatformWeb.AgentUsageCopy.panel_stop/3`; a
      suspended install keeps its figures (Burrow Cloud keeps them readable)
      and hides Raise limit;
    * Update card and Pay invoice read as their contact line;
    * a HOSTED install with agent credits off shows two lines (not in
      canvas, proposed): transcription runs on each person's device, and
      Burrow credits turn on server transcription. A self-hosted install shows
      nothing;
    * buying credits, or adding more whatever the balance, and what became of a
      payment (`PlatformWeb.Components.CreditsCard`, task 01a29583 stage 4);
    * Raise limit and Save limit are outline buttons: orange is spent once,
      on Create agent (canvas 01a22e27 rev 9).
  """
  use Phoenix.Component

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.Agent
  alias Platform.Hosting.{AgentGuard, AgentUsage, UsageNotices}
  alias Platform.Repo
  alias PlatformWeb.AgentUsageCopy, as: Copy
  alias PlatformWeb.Components.CreditsCard

  @doc """
  The panel's state: `nil` when metered usage is off (no panel), else
  `%{status: :ok | :unavailable, balance, usage, by_agent, paused, at}`.
  """
  @spec load() :: map() | nil
  def load do
    case AgentUsage.hosting_state() do
      :credits_off -> %{status: :credits_off}
      state when state in [:on, :suspended] -> load_usage(state == :suspended)
      _ -> nil
    end
  end

  defp load_usage(suspended?) do
    paused = paused_agents()
    # Before the balance is asked for: `Copy.panel_stop/3` takes the balance as
    # the newer of the two.
    refusal = AgentUsage.last_refusal()

    case AgentUsage.usage() do
      {:ok, %{usage: usage, balance: balance}} ->
        %{
          status: :ok,
          balance: balance,
          by_agent: by_agent_rows(usage),
          paused: paused,
          at: DateTime.utc_now(),
          limit_open?: false,
          limit_error: nil,
          suspended?: suspended?,
          refusal: refusal
        }

      {:error, _} ->
        %{
          status: :unavailable,
          balance: nil,
          by_agent: [],
          paused: paused,
          at: nil,
          limit_open?: false,
          limit_error: nil,
          suspended?: suspended?,
          refusal: refusal,
          billing_mode: AgentUsage.billing_mode()
        }
    end
  end

  # Metered agents paused by the guard (`Platform.Hosting.AgentGuard`).
  defp paused_agents do
    Repo.all(
      from(a in Agent,
        where: not is_nil(fragment("?->'usage'->>'paused_at'", a.metadata)),
        order_by: [asc: a.name]
      )
    )
  end

  @doc """
  `/usage`'s `by_agent` rows with this install's agents, highest first:
  `%{agent, name, millicredits, calls}`. The ref is a label the relay sent (an
  agent id). Refs of no agent here become ONE last row, "Removed agents", with
  `agent: nil`; the raw value is never shown.
  """
  @spec by_agent_rows(map()) :: [map()]
  def by_agent_rows(%{"by_agent" => rows}) when is_list(rows) do
    rows = Enum.filter(rows, &is_integer(&1["millicredits"]))
    ids = rows |> Enum.map(& &1["agent_ref"]) |> Enum.filter(&Platform.UUID.valid?/1)
    agents = Repo.all(from(a in Agent, where: a.id in ^ids)) |> Map.new(&{&1.id, &1})
    {known, unknown} = Enum.split_with(rows, &Map.has_key?(agents, &1["agent_ref"]))

    known =
      for row <- known, agent = agents[row["agent_ref"]] do
        row(agent, agent.name, [row])
      end

    removed = if unknown == [], do: [], else: [row(nil, "Removed agents", unknown)]
    Enum.sort_by(known, & &1.millicredits, :desc) ++ removed
  end

  def by_agent_rows(_usage), do: []

  defp row(agent, name, rows) do
    %{
      agent: agent,
      name: name,
      millicredits: Enum.sum_by(rows, & &1["millicredits"]),
      calls: Enum.sum_by(rows, &(&1["calls"] || 0))
    }
  end

  defp paused_line(agent) do
    reason = %{"reason" => AgentGuard.paused_reason(agent)}
    Copy.refusal(:agent_paused, agent.name, :admin, reason).text
  end

  attr :panel, :map, required: true
  attr :buying, :map, default: nil, doc: "the :buying assign of PlatformWeb.CreditsBuying"

  def panel(%{panel: %{status: :credits_off}} = assigns) do
    offered? = match?(%{offer?: true}, assigns.buying)
    assigns = assign(assigns, :lines, Copy.credits_off_lines(offered?))

    ~H"""
    <section
      id="agent-usage"
      data-role="agent-usage-panel"
      data-state="credits-off"
      class="rounded-box border border-edge bg-base-200 p-4"
    >
      <h3
        id="agent-usage-heading"
        tabindex="-1"
        class="text-base font-semibold text-base-content"
      >
        Agent usage
      </h3>
      <p
        :for={line <- @lines}
        class="mt-2 text-sm text-base-content"
        data-role="agent-usage-credits-off"
      >
        {line}
      </p>
      <CreditsCard.card buying={@buying} heading="h4" focus="agent-usage-heading" class="mt-4" />
    </section>
    """
  end

  def panel(assigns) do
    balance = assigns.panel.balance
    last_check? = Map.get(assigns.panel, :suspended?, false)
    stop = Copy.panel_stop(balance || :unavailable, Map.get(assigns.panel, :refusal), last_check?)

    assigns =
      assigns
      |> assign(:balance, balance)
      |> assign(:mode, balance && Copy.mode(balance))
      |> assign(:stopped, stop && elem(stop, 0))
      |> assign(:stop_action, stop && elem(stop, 1))
      |> assign(:suspended?, match?({_line, :pay_invoice}, stop))
      # One action per stop: a dictation cap is the owner's to raise, so the
      # agent limit's Raise limit does not sit under it.
      |> assign(:owner_stop?, match?(%{limit: "dictation"}, Map.get(assigns.panel, :refusal)))
      |> assign(:strap, Copy.strap(balance || :unavailable))
      |> assign(:at_ceiling?, Copy.at_ceiling?(balance || :unavailable))

    ~H"""
    <section
      id="agent-usage"
      data-role="agent-usage-panel"
      class="rounded-box border border-edge bg-base-200 p-4"
    >
      <h3
        id="agent-usage-heading"
        tabindex="-1"
        class="text-base font-semibold text-base-content"
      >
        Agent usage
      </h3>

      <%= if @panel.status == :unavailable or (@mode == :postpaid and is_nil(Copy.spent(@balance))) do %>
        <p class="mt-2 text-sm text-base-content" data-role="agent-usage-unavailable">
          {Copy.unavailable_line(@mode || Map.get(@panel, :billing_mode, :unknown))}
          <button type="button" phx-click="agent_usage_retry" class="btn btn-ghost btn-xs min-h-11">
            Retry
          </button>
        </p>
        <.stop_line :if={@suspended?} text={@stopped} action={@stop_action} class="mt-3" />
        <CreditsCard.card
          buying={@buying}
          invoice_unpaid?={@suspended?}
          focus="agent-usage-heading"
          class="mt-3"
        />
      <% else %>
        <div :if={@mode == :postpaid} data-role="agent-usage-figure">
          <p class="mt-2 text-3xl font-semibold tabular-nums text-base-content">
            {Copy.credits(Copy.spent(@balance))}
          </p>
          <p class="text-sm text-secondary" data-role="agent-usage-quiet">
            {Copy.monthly_limit_caption(@balance["monthly_limit_millicredits"])}
          </p>
          <p class="text-sm text-secondary" data-role="agent-usage-quiet">
            Resets on {Copy.reset_date(@balance)} · updated {Calendar.strftime(@panel.at, "%H:%M")}
          </p>
        </div>
        <div :if={@mode == :prepaid} data-role="agent-usage-figure">
          <p class="mt-2 text-3xl font-semibold tabular-nums text-base-content">
            {Copy.credits(max(@balance["balance_millicredits"] || 0, 0))} left
          </p>
          <p class="text-sm text-secondary" data-role="agent-usage-quiet">
            Updated {Calendar.strftime(@panel.at, "%H:%M")}
          </p>
          <p class="text-sm text-base-content">Agents and transcription stop when credits run out.</p>
        </div>
        <CreditsCard.card
          buying={@buying}
          invoice_unpaid?={@suspended?}
          focus="agent-usage-heading"
          class="mt-3"
        />

        <.stop_line :if={@stopped} text={@stopped} action={@stop_action} class="mt-3" />

        <p
          :if={@strap && !@stopped}
          data-role="agent-usage-strap"
          class="mt-3 flex items-start gap-2 text-sm font-medium text-base-content"
        >
          <span
            class="hero-exclamation-triangle mt-0.5 size-5 shrink-0 text-warning"
            aria-hidden="true"
          />
          <span>{@strap}</span>
        </p>

        <p class="mt-3 text-sm text-base-content">
          When usage stops, these stop: Agents and transcription
        </p>

        <div :if={@mode == :postpaid and !@suspended? and !@owner_stop?} class="mt-3">
          <p :if={@at_ceiling?} data-role="agent-usage-ceiling-line" class="text-sm text-subtle">
            {Copy.ceiling_line(@balance)}
          </p>
          <button
            :if={!@at_ceiling? && !@panel.limit_open?}
            type="button"
            phx-click="agent_usage_open_limit"
            data-role="agent-usage-raise-limit"
            class="btn btn-outline btn-sm min-h-11"
          >
            Raise limit
          </button>
          <form
            :if={!@at_ceiling? && @panel.limit_open?}
            id="agent-usage-limit-form"
            phx-submit="agent_usage_set_limit"
            class="space-y-2"
          >
            <label class="form-control block">
              <span class="mb-1 text-sm font-semibold text-base-content">Monthly limit</span>
              <span class="flex items-center gap-2">
                <input
                  type="number"
                  name="limit"
                  min="1"
                  step="1"
                  max={div(@balance["ceiling_millicredits"] || 0, 1000)}
                  value={div(@balance["monthly_limit_millicredits"] || 0, 1000)}
                  class="input input-bordered input-sm min-h-11 w-32 tabular-nums"
                />
                <span class="text-sm text-base-content">credits</span>
              </span>
            </label>
            <p class="text-xs text-subtle">
              You can set up to {Copy.credits(@balance["ceiling_millicredits"] || 0)}, the ceiling set by the install's owner.
            </p>
            <p class="text-xs text-subtle">
              Agents stop at this amount each month.
            </p>
            <p
              :if={@panel.limit_error}
              data-role="agent-usage-limit-error"
              class="text-sm text-base-content"
            >
              {@panel.limit_error}
            </p>
            <button type="submit" class="btn btn-outline btn-sm min-h-11">Save limit</button>
          </form>
        </div>

        <div :if={@panel.by_agent != []} class="mt-4" data-role="agent-usage-by-agent">
          <h4 class="text-sm font-semibold text-base-content">This month by agent</h4>
          <ul class="mt-1 space-y-1">
            <li
              :for={row <- @panel.by_agent}
              class="flex flex-wrap justify-between gap-x-4 text-sm text-base-content"
            >
              <span class="min-w-0 break-words">{row.name}</span>
              <span class="ml-auto whitespace-nowrap tabular-nums">
                {Copy.credits(row.millicredits)} · {calls(row.calls)}
              </span>
            </li>
          </ul>
        </div>
      <% end %>

      <div :if={@panel.paused != []} class="mt-4" data-role="agent-usage-paused">
        <h4 class="text-sm font-semibold text-base-content">Paused agents</h4>
        <ul class="mt-1 space-y-1">
          <li
            :for={agent <- @panel.paused}
            class="flex items-center justify-between gap-4 text-sm text-base-content"
          >
            <span>{paused_line(agent)}</span>
            <button
              type="button"
              phx-click="agent_usage_resume"
              phx-value-agent_id={agent.id}
              class="btn btn-outline btn-xs min-h-11"
            >
              Resume
            </button>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  attr :text, :string, required: true
  attr :action, :atom, default: nil, doc: "of `PlatformWeb.AgentUsageCopy.panel_stop/3`"
  attr :class, :any, default: nil

  @doc "Why usage stopped, and whom to ask when only the hosting provider can help."
  def stop_line(assigns) do
    ~H"""
    <div class={@class}>
      <p
        data-role="agent-usage-stopped"
        class="flex items-start gap-2 text-sm font-semibold text-base-content"
      >
        <span class="hero-x-circle mt-0.5 size-5 shrink-0 text-error" aria-hidden="true" />
        <span>{@text}</span>
      </p>
      <p
        :if={@action in [:update_card, :pay_invoice]}
        data-role="agent-usage-stop-contact"
        class="mt-1 text-sm text-secondary"
      >
        {Copy.contact_line(@action)}
      </p>
    </div>
    """
  end

  defp calls(1), do: "1 call"
  defp calls(n), do: "#{UsageNotices.thousands(n)} calls"
end
