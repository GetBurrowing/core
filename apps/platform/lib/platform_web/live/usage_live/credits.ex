defmodule PlatformWeb.UsageLive.Credits do
  @moduledoc """
  `/control/usage` on an install that runs on Burrow credits (task 01a29583
  stage 2; canvas 01a29f47 rev 3): what is left, and what each agent and
  meeting transcription used this month. Everything comes from the usage
  gateway (`AgentUsage.usage/0`). Nothing here reads `Platform.Analytics`, so
  what a call cost at the provider cannot reach this page.

  The page is open to anyone with `agents.manage_own`. Only an install admin
  (`Platform.Tenancy.root_admin?/1`) sees a figure; for anyone else the
  gateway is not even asked.

  `Total` is shown only when the rows above it add up to what the gateway
  counted (`by_kind`): its lines without an agent are in no row. When there is
  no row at all, `Total` is the only one.
  """
  use Phoenix.Component

  import PlatformWeb.AgentPortrait, only: [agent_portrait: 1]
  import PlatformWeb.Components.ChatMessage, only: [local_time: 1]

  alias Platform.Hosting.{AgentUsage, UsageNotices}
  alias Platform.Tenancy
  alias PlatformWeb.AgentUsageCopy, as: Copy
  alias PlatformWeb.Components.{AgentUsagePanel, CreditsCard}

  @doc "What `user` sees before anything is read: `loading/0` for an install admin."
  @spec start(map() | nil) :: map()
  def start(user), do: if(Tenancy.root_admin?(user), do: loading(), else: %{status: :member})

  @doc "Shown while `load/1` runs: no figure, and nothing that reads like one."
  @spec loading() :: map()
  def loading, do: %{status: :loading}

  @doc "Shown when the gateway can't be read, with Retry."
  @spec unavailable() :: map()
  def unavailable,
    do: %{status: :unavailable, line: Copy.unavailable_line(AgentUsage.billing_mode())}

  @doc """
  What `user` may see now. Reads the gateway for an install admin only, which
  may take its time limit: for `start_async`, never in the page's own process.
  """
  @spec load(map() | nil) :: map()
  def load(user) do
    if Tenancy.root_admin?(user), do: load_admin(), else: %{status: :member}
  end

  defp load_admin do
    with {:ok, %{usage: usage, balance: balance}} <- AgentUsage.usage(),
         {:ok, figure, caption} <- figure(balance),
         {:ok, transcription, messages} <- by_kind(usage) do
      {removed, agents} =
        usage |> AgentUsagePanel.by_agent_rows() |> Enum.split_with(&is_nil(&1.agent))

      used = Enum.sum_by(removed ++ agents, & &1.millicredits)
      # Use that names no agent has no row; with no other row either, the
      # total stands alone.
      only_total? = removed ++ agents == [] and transcription == 0 and messages != 0

      %{
        status: :ok,
        balance: balance,
        figure: figure,
        caption: caption,
        at: DateTime.utc_now(),
        agents: agents,
        transcription: transcription,
        removed: List.first(removed),
        total: if(used == messages or only_total?, do: messages + transcription),
        rows?: used != 0 or transcription != 0 or only_total?,
        nothing?: used == 0 and transcription == 0 and messages == 0
      }
    else
      _ -> unavailable()
    end
  end

  # The admin panel's figure: what is left when prepaid, what was used of the
  # monthly limit when postpaid. An answer without it is a failed read.
  defp figure(balance) do
    case {Copy.mode(balance), balance} do
      {:prepaid, %{"balance_millicredits" => left}} when is_integer(left) ->
        {:ok, "#{Copy.credits(max(left, 0))} left", nil}

      {:postpaid, %{"spent_millicredits" => spent, "monthly_limit_millicredits" => limit}}
      when is_integer(spent) and is_integer(limit) ->
        {:ok, Copy.credits(spent), Copy.monthly_limit_caption(limit)}

      _ ->
        :error
    end
  end

  defp by_kind(%{"by_kind" => %{"transcription" => transcription, "messages" => messages}})
       when is_integer(transcription) and is_integer(messages),
       do: {:ok, transcription, messages}

  defp by_kind(_usage), do: :error

  attr :credits, :map, required: true
  attr :buying, :map, default: nil, doc: "the :buying assign of PlatformWeb.CreditsBuying"

  def page(assigns) do
    usage = Map.get(assigns.credits, :balance, :unavailable)
    refused? = match?(%{refused?: true}, assigns.buying)

    suspended? =
      Copy.invoice_unpaid?(usage, refused?, match?(%{suspended?: true}, assigns.buying))

    assigns =
      assigns
      |> assign(:suspended?, suspended?)
      |> assign(:invoice, suspended? && Copy.panel_stop(:unavailable, nil, true))

    ~H"""
    <div
      id="credits-usage"
      data-status={@credits.status}
      class="flex h-full flex-col space-y-6 overflow-y-auto p-4 text-base-content clears-tab-bar md:p-6"
    >
      <h1 id="usage-heading" tabindex="-1" class="text-xl font-bold">Usage</h1>

      <p :if={@credits.status == :member} class="text-sm">Ask an admin about credits.</p>

      <p :if={@credits.status == :loading} data-role="credits-loading" class="text-sm">
        Loading credits…
      </p>

      <p
        :if={@credits.status == :unavailable}
        data-role="credits-unavailable"
        class="flex flex-wrap items-center gap-2 text-sm"
      >
        {@credits.line}
        <button type="button" phx-click="credits_retry" class="btn btn-ghost btn-sm min-h-11">
          Retry
        </button>
      </p>

      <%!-- Beside the balance; under it on a phone. --%>
      <div
        :if={@credits.status != :member}
        class="flex max-w-2xl flex-col gap-4 sm:flex-row sm:items-start sm:justify-between"
      >
        <div :if={@credits.status == :ok}>
          <p data-role="credits-figure" class="text-4xl font-semibold tabular-nums">
            {@credits.figure}
          </p>
          <p :if={@credits.caption} data-role="credits-caption" class="text-sm text-secondary">
            {@credits.caption}
          </p>
          <p class="text-sm text-secondary">
            Updated <.local_time id="credits-updated" timestamp={@credits.at} />
          </p>
        </div>
        <CreditsCard.card
          buying={@buying}
          invoice_unpaid?={@suspended?}
          focus="usage-heading"
          class="sm:max-w-xs"
        />
      </div>

      <AgentUsagePanel.stop_line
        :if={@invoice && @credits.status != :member}
        text={elem(@invoice, 0)}
        action={elem(@invoice, 1)}
        class="max-w-2xl"
      />

      <%= if @credits.status == :ok do %>
        <p :if={@credits.nothing?} data-role="credits-nothing" class="text-sm">
          No credits used this month.
        </p>

        <table :if={@credits.rows?} id="credits-used" class="w-full max-w-2xl text-sm">
          <thead>
            <tr class="h-11 border-b border-edge">
              <th scope="col" class="text-left font-semibold">Used this month</th>
              <th scope="col" class="pl-4 text-right font-normal text-secondary">Credits</th>
              <th scope="col" class="hidden pl-4 text-right font-normal text-secondary sm:table-cell">
                Calls
              </th>
            </tr>
          </thead>
          <tbody>
            <.row
              :for={row <- @credits.agents}
              name={row.name}
              agent={row.agent}
              millicredits={row.millicredits}
              calls={row.calls}
            />
            <.row
              :if={@credits.transcription != 0}
              name="Meeting transcription"
              millicredits={@credits.transcription}
            />
            <.row
              :if={@credits.removed}
              name={@credits.removed.name}
              millicredits={@credits.removed.millicredits}
              calls={@credits.removed.calls}
            />
          </tbody>
          <tfoot :if={@credits.total} class="border-t border-edge">
            <.row name="Total" millicredits={@credits.total} />
          </tfoot>
        </table>
      <% end %>

      <p data-role="credits-only" class="text-sm text-secondary">
        This page shows Burrow credits only.
      </p>
    </div>
    """
  end

  attr :name, :string, required: true
  attr :agent, :any, default: nil
  attr :millicredits, :integer, required: true
  attr :calls, :integer, default: nil

  defp row(assigns) do
    ~H"""
    <tr class="h-11">
      <th scope="row" class="py-1 text-left font-medium">
        <span class="flex items-center gap-3">
          <.agent_portrait :if={@agent} agent={@agent} name="" size={28} class="shrink-0" />
          <span class="min-w-0 wrap-anywhere">{@name}</span>
        </span>
      </th>
      <td class="whitespace-nowrap pl-4 text-right tabular-nums">
        {UsageNotices.two_decimals(@millicredits)}
      </td>
      <td class="hidden whitespace-nowrap pl-4 text-right tabular-nums sm:table-cell">
        {@calls && UsageNotices.thousands(@calls)}
      </td>
    </tr>
    """
  end
end
