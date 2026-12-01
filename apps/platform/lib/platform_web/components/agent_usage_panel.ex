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
    * a failed read: "This month's usage can't be loaded right now." and
      Retry, with NO figure (never a stale number).
  """
  use Phoenix.Component

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.Agent
  alias Platform.Hosting.AgentUsage
  alias Platform.Repo
  alias PlatformWeb.AgentUsageCopy, as: Copy

  @doc """
  The panel's state: `nil` when metered usage is off (no panel), else
  `%{status: :ok | :unavailable, balance, usage, by_agent, paused, at}`.
  """
  @spec load() :: map() | nil
  def load do
    if AgentUsage.metered_available?() do
      paused = paused_agents()

      case AgentUsage.usage() do
        {:ok, %{usage: usage, balance: balance}} ->
          %{
            status: :ok,
            balance: balance,
            by_agent: by_agent(usage),
            paused: paused,
            at: DateTime.utc_now(),
            limit_open?: false,
            limit_error: nil
          }

        {:error, _} ->
          %{
            status: :unavailable,
            balance: nil,
            by_agent: [],
            paused: paused,
            at: nil,
            limit_open?: false,
            limit_error: nil
          }
      end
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

  # `/usage`'s by_agent rows, named from this install's agents. The ref is
  # a label the relay sent (an agent id); an unknown ref keeps a neutral
  # name and never the raw value.
  defp by_agent(%{"by_agent" => rows}) when is_list(rows) do
    ids = rows |> Enum.map(& &1["agent_ref"]) |> Enum.filter(&Platform.UUID.valid?/1)

    names =
      Repo.all(from(a in Agent, where: a.id in ^ids, select: {a.id, a.name})) |> Map.new()

    rows
    |> Enum.filter(&is_integer(&1["millicredits"]))
    |> Enum.map(fn row ->
      %{
        name: Map.get(names, row["agent_ref"], "Removed agent"),
        millicredits: row["millicredits"],
        calls: row["calls"] || 0
      }
    end)
    |> Enum.sort_by(& &1.millicredits, :desc)
  end

  defp by_agent(_), do: []

  attr :panel, :map, required: true

  def panel(assigns) do
    balance = assigns.panel.balance

    assigns =
      assigns
      |> assign(:balance, balance)
      |> assign(:mode, balance && Copy.mode(balance))
      |> assign(:stopped, Copy.stopped(balance || :unavailable))
      |> assign(:strap, Copy.strap(balance || :unavailable))
      |> assign(:at_ceiling?, Copy.at_ceiling?(balance || :unavailable))

    ~H"""
    <section
      id="agent-usage"
      data-role="agent-usage-panel"
      class="rounded-box border border-edge bg-base-200 p-4"
    >
      <h3 class="text-base font-semibold text-base-content">Agent usage</h3>

      <%= if @panel.status == :unavailable or (@mode == :postpaid and is_nil(Copy.spent(@balance))) do %>
        <p class="mt-2 text-sm text-base-content" data-role="agent-usage-unavailable">
          This month's usage can't be loaded right now.
          <button type="button" phx-click="agent_usage_retry" class="btn btn-ghost btn-xs">
            Retry
          </button>
        </p>
      <% else %>
        <div :if={@mode == :postpaid} data-role="agent-usage-figure">
          <p class="mt-2 text-3xl font-semibold tabular-nums text-base-content">
            {Copy.money(Copy.spent(@balance))}
          </p>
          <p class="text-sm text-subtle">
            used this month, of your {Copy.money(@balance["monthly_limit_millicredits"])} monthly limit
          </p>
          <p class="text-sm text-subtle">
            Resets on {Copy.reset_date(@balance)} · updated {Calendar.strftime(@panel.at, "%H:%M")}
          </p>
        </div>
        <div :if={@mode == :prepaid} data-role="agent-usage-figure">
          <p class="mt-2 text-3xl font-semibold tabular-nums text-base-content">
            {Copy.money(max(@balance["balance_millicredits"] || 0, 0))}
          </p>
          <p class="text-sm text-subtle">
            in agent credits · updated {Calendar.strftime(@panel.at, "%H:%M")}
          </p>
          <p class="text-sm text-base-content">Agents and transcription stop when credits run out.</p>
        </div>

        <p
          :if={@stopped}
          data-role="agent-usage-stopped"
          class="mt-3 flex items-start gap-2 text-sm font-semibold text-base-content"
        >
          <span class="hero-x-circle mt-0.5 size-5 shrink-0 text-error" aria-hidden="true" />
          <span>{Copy.stopped_line(@stopped, @balance, :admin)}</span>
        </p>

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

        <div :if={@mode == :postpaid} class="mt-3">
          <p :if={@at_ceiling?} data-role="agent-usage-ceiling-line" class="text-sm text-subtle">
            {Copy.ceiling_line(@balance)}
          </p>
          <button
            :if={!@at_ceiling? && !@panel.limit_open?}
            type="button"
            phx-click="agent_usage_open_limit"
            data-role="agent-usage-raise-limit"
            class="btn btn-primary btn-sm"
          >
            Raise limit
          </button>
          <form
            :if={!@at_ceiling? && @panel.limit_open?}
            id="agent-usage-limit-form"
            phx-submit="agent_usage_set_limit"
            class="space-y-2"
          >
            <label class="form-control">
              <span class="mb-1 text-sm font-semibold text-base-content">Monthly limit</span>
              <span class="flex items-center gap-2">
                <span class="text-sm text-base-content">{Copy.currency()}</span>
                <input
                  type="number"
                  name="limit"
                  min="1"
                  step="1"
                  max={div(@balance["ceiling_millicredits"] || 0, 1000)}
                  value={div(@balance["monthly_limit_millicredits"] || 0, 1000)}
                  class="input input-bordered input-sm w-32 tabular-nums"
                />
              </span>
            </label>
            <p class="text-xs text-subtle">
              You can set up to {Copy.money(@balance["ceiling_millicredits"] || 0)}, the ceiling set by the install's owner.
            </p>
            <p class="text-xs text-subtle">
              Agents and transcription stop at this amount each month.
            </p>
            <p
              :if={@panel.limit_error}
              data-role="agent-usage-limit-error"
              class="text-sm text-base-content"
            >
              {@panel.limit_error}
            </p>
            <button type="submit" class="btn btn-primary btn-sm">Save limit</button>
          </form>
        </div>

        <p :if={@mode == :prepaid} class="mt-3 text-sm text-subtle" data-role="agent-usage-contact">
          {Copy.add_credits_line()}
        </p>

        <div :if={@panel.by_agent != []} class="mt-4" data-role="agent-usage-by-agent">
          <h4 class="text-sm font-semibold text-base-content">This month by agent</h4>
          <ul class="mt-1 space-y-1">
            <li
              :for={row <- @panel.by_agent}
              class="flex justify-between gap-4 text-sm text-base-content"
            >
              <span class="truncate">{row.name}</span>
              <span class="tabular-nums">
                {Copy.money(row.millicredits)} · {row.calls} {if row.calls == 1,
                  do: "call",
                  else: "calls"}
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
            <span>{Copy.refusal(:agent_paused, agent.name, :admin).text}</span>
            <button
              type="button"
              phx-click="agent_usage_resume"
              phx-value-agent_id={agent.id}
              class="btn btn-outline btn-xs"
            >
              Resume
            </button>
          </li>
        </ul>
      </div>
    </section>
    """
  end
end
