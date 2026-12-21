defmodule PlatformWeb.AgentUsageCopy do
  @moduledoc """
  Every customer-facing line about metered agent usage (task 01a22e24 stage
  4), in one place: the New agent picker's limit sentence, the chat refusal
  lines, the admin panel, and the 50%/90% notices.

  Copy is VERBATIM from the design canvases: 01a22e27 rev 9 (the picker and
  the chat lines) and 01a22e21 rev 11 (the billing words, placeholders,
  ceiling line and warnings), with two declared deviations (task 01a22e24,
  posted in its execution space):

    * The monthly limit covers AGENTS only (the gateway tags usage by pool;
      transcription is bounded by the balance alone), so the postpaid lines
      say "Agents stop", not "Agents and transcription stop". The prepaid
      lines keep "Agents and transcription stop": both stop at an empty
      balance.
    * Metered calls reserve an upper bound on their charge (task 01a22fa2).
      Agents can stop before the monthly limit when the next reply's hold
      does not fit. If a reply unexpectedly costs more than reserved, the
      full cost is charged and the model is paused.

  ## Roles

  `role` is `:admin` (a root-org admin, `Platform.Tenancy.root_admin?/1`) or
  `:member`. Only admins see amounts. A member line never contains the
  currency symbol or a figure.

  ## Money

  1 credit = 1 unit of the configured currency; amounts arrive in
  millicredits. The symbol comes from `config :platform,
  :agent_usage_currency` (default: the dollar sign), never from a template.

  ## Usage map

  The functions take the gateway's `/balance` answer (string keys):
  `mode` ("prepaid" | "postpaid", default "postpaid" when a monthly limit is
  present), `monthly_limit_millicredits`, `ceiling_millicredits`,
  `used_pct`, `spent_millicredits` or `balance_millicredits`. A failed read
  is `:unavailable`, and no figure is ever shown for it.
  """

  @stop_phrase "Agents and transcription stop"
  @limit_stop_phrase "Agents stop"
  @ceiling_ask "Ask the install's owner to raise the ceiling."

  @doc """
  The hosting provider's display name for "Contact <provider>" lines, from
  `config :platform, :agent_usage_provider` (the canvases name the hosting
  company there). Install and company identity live in config, never in the
  tree, so the default is generic.
  """
  @spec provider() :: String.t()
  def provider do
    case Application.get_env(:platform, :agent_usage_provider) do
      name when is_binary(name) and name != "" -> name
      _ -> "your hosting provider"
    end
  end

  @doc "The currency symbol, from config."
  @spec currency() :: String.t()
  def currency, do: Application.get_env(:platform, :agent_usage_currency, "$")

  @doc "Millicredits as money: `<cur>50`, `<cur>12.40`."
  @spec money(integer()) :: String.t()
  def money(millicredits) when is_integer(millicredits) do
    if rem(millicredits, 1000) == 0 do
      currency() <> Integer.to_string(div(millicredits, 1000))
    else
      currency() <> :erlang.float_to_binary(millicredits / 1000, decimals: 2)
    end
  end

  @doc "Micros (the gateway's price unit, 1_000_000 = one currency unit) as money."
  @spec micros(number() | String.t()) :: String.t()
  def micros(value) do
    n = to_number(value)

    decimals =
      cond do
        n >= 100_000 -> 2
        n >= 1_000 -> 3
        true -> 4
      end

    currency() <> :erlang.float_to_binary(n / 1_000_000, decimals: decimals)
  end

  defp to_number(n) when is_number(n), do: n

  defp to_number(s) when is_binary(s) do
    case Float.parse(s) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp to_number(_), do: 0

  @doc """
  The panel's line when the figure can't be loaded (canvas 01a22e21 rev 11,
  "figure can't be loaded"), by the install's billing mode: the balance when
  prepaid, this month's usage when postpaid. Both sit with Retry and NO
  figure. An unknown mode reads as prepaid, the mode every install starts in
  and `Platform.Hosting.GatewayRoute`'s own default (task 01a22918 stage 5).
  """
  @spec unavailable_line(:prepaid | :postpaid | :unknown) :: String.t()
  def unavailable_line(:postpaid), do: "This month's usage can't be loaded right now."
  def unavailable_line(_mode), do: "Your balance can't be loaded right now."

  @doc "The usage mode of a balance answer."
  @spec mode(map()) :: :prepaid | :postpaid
  def mode(%{"mode" => "prepaid"}), do: :prepaid
  def mode(%{"mode" => "postpaid"}), do: :postpaid
  def mode(%{"monthly_limit_millicredits" => limit}) when is_integer(limit), do: :postpaid
  def mode(_), do: :prepaid

  @doc """
  This month's spend in millicredits, from the gateway's
  `spent_millicredits` (its ledger) and nothing else. Nil when the answer
  does not carry it: the caller then shows NO figure. Never derived from
  `used_pct`, which is floored and would understate the spend (stage 5).
  """
  @spec spent(map()) :: integer() | nil
  def spent(%{"spent_millicredits" => spent}) when is_integer(spent), do: spent
  def spent(_), do: nil

  @doc """
  True when the monthly limit is already at the owner's ceiling, so Raise
  limit is replaced by the ceiling line.
  """
  @spec at_ceiling?(map() | :unavailable) :: boolean()
  def at_ceiling?(%{"monthly_limit_millicredits" => limit, "ceiling_millicredits" => ceiling})
      when is_integer(limit) and is_integer(ceiling),
      do: limit >= ceiling

  def at_ceiling?(_), do: false

  @doc """
  True when usage has stopped for the whole install: postpaid at or past the
  limit, or prepaid with nothing left.
  """
  @spec stopped(map() | :unavailable) :: nil | :monthly_cap_reached | :out_of_credits
  def stopped(%{} = usage) do
    case mode(usage) do
      :postpaid ->
        if is_integer(usage["used_pct"]) and usage["used_pct"] >= 100, do: :monthly_cap_reached

      :prepaid ->
        case usage["balance_millicredits"] do
          n when is_integer(n) and n <= 0 -> :out_of_credits
          _ -> nil
        end
    end
  end

  def stopped(_), do: nil

  # ── The limit sentence (the picker's promise) ──────────────────────────

  @doc """
  The limit sentence under the model list, by role, as
  `%{text: String.t(), action: :raise_limit | :ceiling | :add_credits | nil}`.
  Members never see an amount. On a failed read the admin sentence drops
  its figure (never a stale number).
  """
  @spec limit_sentence(map() | :unavailable, :admin | :member) :: %{
          text: String.t(),
          action: atom() | nil
        }
  def limit_sentence(:unavailable, :admin),
    do: %{text: "This month's usage is unavailable right now.", action: nil}

  def limit_sentence(usage, :member) do
    case usage do
      %{} = u ->
        case mode(u) do
          :postpaid ->
            %{
              text: "Agents stop replying when this install reaches its monthly limit.",
              action: nil
            }

          :prepaid ->
            %{
              text: "Agents stop replying if this install runs out of agent credits.",
              action: nil
            }
        end

      _ ->
        %{text: "Agents stop replying when this install reaches its monthly limit.", action: nil}
    end
  end

  def limit_sentence(%{} = usage, :admin) do
    case mode(usage) do
      :postpaid ->
        limit = usage["monthly_limit_millicredits"]

        case spent(usage) do
          spent when is_integer(spent) and is_integer(limit) ->
            %{
              text:
                "#{money(spent)} used this month. #{@limit_stop_phrase} at your #{money(limit)} monthly limit. " <>
                  "Agents can stop before this limit if there isn't enough left to cover the next reply. " <>
                  "If a reply costs more than reserved, the full cost is charged and that model is paused.",
              action: raise_or_ceiling(usage)
            }

          _ when is_integer(limit) ->
            %{text: "#{@limit_stop_phrase} at your #{money(limit)} monthly limit.", action: nil}

          _ ->
            %{text: "This month's usage is unavailable right now.", action: nil}
        end

      :prepaid ->
        case usage["balance_millicredits"] do
          balance when is_integer(balance) ->
            %{
              text:
                "#{money(max(balance, 0))} in agent credits. #{@stop_phrase} when they run out, " <>
                  "so you're never charged more than you've added.",
              action: :add_credits
            }

          _ ->
            %{text: "#{@stop_phrase} when credits run out.", action: nil}
        end
    end
  end

  @doc "`:raise_limit` below the ceiling, `:ceiling` at it."
  @spec raise_or_ceiling(map()) :: :raise_limit | :ceiling
  def raise_or_ceiling(usage), do: if(at_ceiling?(usage), do: :ceiling, else: :raise_limit)

  @doc "The panel's ceiling line (canvas 01a22e21 rev 11, verbatim)."
  @spec ceiling_line(map()) :: String.t()
  def ceiling_line(%{"ceiling_millicredits" => ceiling}) when is_integer(ceiling) do
    "Your limit is at the #{money(ceiling)} ceiling set by the install's owner. Ask the owner " <>
      "to raise it on the install-status page; the link is in the email they got when the " <>
      "install was set up."
  end

  def ceiling_line(_), do: "Your limit is at the ceiling set by the install's owner."

  @doc "The short ceiling clause used in place of Raise limit in chat and straps."
  def ceiling_ask, do: @ceiling_ask

  @doc """
  Add credits reads this. The install's owner buys credits on the
  install-status page, so the line points there the way `ceiling_line/1`
  does; a configured `:agent_credits_contact` is added for questions.
  """
  @spec add_credits_line() :: String.t()
  def add_credits_line do
    line =
      "The install's owner adds credits on the install-status page; the link is in the " <>
        "email they got when the install was set up."

    case Application.get_env(:platform, :agent_credits_contact) do
      contact when is_binary(contact) and contact != "" -> "#{line} Questions: #{contact}."
      _ -> line
    end
  end

  # ── The picker's stopped state ─────────────────────────────────────────

  @doc """
  The line a stopped install shows in the picker (Create agent is then
  aria-disabled with this as its description).
  """
  @spec stopped_line(atom(), map(), :admin | :member) :: String.t()
  def stopped_line(_reason, _usage, :member),
    do: "New agents can't reply right now. Ask an admin."

  # At the owner's ceiling the admin cannot raise the limit: the line drops
  # "or until you raise the limit" and ends with the ceiling ask instead
  # (step 3 review, fixed in task 01a22918 stage 4).
  def stopped_line(:monthly_cap_reached, usage, :admin),
    do: cap_line(usage, at_ceiling?(usage))

  def stopped_line(:out_of_credits, _usage, :admin),
    do: "Out of agent credits. Agents and transcription are stopped until credits are added."

  # ── The panel's stop line (task 01a22918 stage 4) ──────────────────────

  @doc """
  The Agent usage panel's stop line for admins, from (in order) suspension,
  the standing transcription refusal (`Platform.Hosting.GatewayRoute.
  last_refusal/0`) and the balance, as `{text, action}` or nil. Canvas
  01a22e21 rev 11 ("Why it stopped, and the fix", Panel column) verbatim
  with the step-3 `<stopped phrase>`, except the dictation cap line, which
  is `not in canvas, proposed`. `gateway_provider_unavailable` and
  `price_not_configured` change nothing on the panel.
  """
  @spec panel_stop(map() | :unavailable, map() | nil, boolean()) ::
          {String.t(), atom() | nil} | nil
  def panel_stop(usage, refusal, suspended?)

  def panel_stop(_usage, refusal, suspended?)
      when suspended? == true or
             (is_map(refusal) and :erlang.map_get(:code, refusal) == :ai_usage_suspended) do
    {"Agent usage is off for this install because an invoice is unpaid. " <>
       "Agents and transcription are stopped.", :pay_invoice}
  end

  def panel_stop(_usage, %{code: :out_of_credits, notice: "reload_card_declined"}, _s),
    do:
      {"Out of agent credits: auto-reload couldn't charge your card. " <>
         "Agents and transcription are stopped until the card is updated.", :update_card}

  def panel_stop(usage, %{code: :out_of_credits}, _s),
    do: {stopped_line(:out_of_credits, usage, :admin), :add_credits}

  def panel_stop(_usage, %{code: :insufficient_credits_for_estimate}, _s),
    do:
      {"Not enough agent credits to continue. " <>
         "Agents and transcription are stopped until credits are added.", :add_credits}

  # not in canvas, proposed: the postpaid dictation cap, owner-raised only.
  def panel_stop(usage, %{code: :monthly_cap_reached, limit: "dictation"} = r, _s) do
    {"Monthly transcription limit#{limit_amount(r)} reached. Transcription is stopped until " <>
       "#{reset_date(usage_map(usage))}. Ask the install's owner to raise it on the " <>
       "install-status page; the link is in the email they got when the install was set up.", nil}
  end

  def panel_stop(usage, %{code: :monthly_cap_reached, limit: "auto_reload"} = r, _s) do
    base =
      "Auto-reload has reached your#{limit_amount(r)} monthly limit. " <>
        "Agents and transcription are stopped until #{reset_date(usage_map(usage))}"

    if Map.get(r, :raised_by) == "install_admin",
      do: {base <> ", or until you raise the limit.", :raise_limit},
      else: {base <> ". " <> @ceiling_ask, nil}
  end

  # The agent limit: the gateway's `raised_by` decides (the owner past the
  # ceiling), else the balance's own ceiling figures.
  def panel_stop(usage, %{code: :monthly_cap_reached} = r, _s) do
    usage = usage_map(usage)
    owner? = Map.get(r, :raised_by) == "owner" or at_ceiling?(usage)
    {cap_line(usage, owner?), if(owner?, do: nil, else: :raise_limit)}
  end

  def panel_stop(usage, _refusal, _s) do
    case stopped(usage) do
      nil -> nil
      :out_of_credits = reason -> {stopped_line(reason, usage, :admin), :add_credits}
      reason -> {stopped_line(reason, usage, :admin), nil}
    end
  end

  defp usage_map(%{} = usage), do: usage
  defp usage_map(_), do: %{}

  defp cap_line(usage, true),
    do: "Monthly limit reached. Agents are stopped until #{reset_date(usage)}. #{@ceiling_ask}"

  defp cap_line(usage, false),
    do:
      "Monthly limit reached. Agents are stopped until #{reset_date(usage)}, " <>
        "or until you raise the limit."

  defp limit_amount(%{cap_millicredits: cap}) when is_integer(cap), do: " " <> money(cap)
  defp limit_amount(_), do: ""

  @doc """
  The contact line under a stop whose fix is a purchase (before purchases
  exist nothing can charge a card). `:add_credits` is canvas 01a22e21 rev
  11; `:pay_invoice` and `:update_card` are `not in canvas, proposed`.
  """
  @spec contact_line(atom()) :: String.t()
  def contact_line(:pay_invoice), do: contact("To pay the invoice")
  def contact_line(:update_card), do: contact("To update the card")
  def contact_line(_), do: add_credits_line()

  defp contact(lead) do
    case Application.get_env(:platform, :agent_credits_contact) do
      contact when is_binary(contact) and contact != "" ->
        "#{lead}, contact #{provider()}: #{contact}"

      _ ->
        "#{lead}, contact #{provider()}."
    end
  end

  @doc """
  A hosted install with agent credits OFF (Dalton's ruling, 1 Dec:
  transcription then runs on each person's device). `not in canvas,
  proposed`. No amount, no vendor name; the contact comes from config and
  the sentence naming it is dropped when none is set.
  """
  @spec credits_off_lines() :: [String.t()]
  def credits_off_lines do
    contact =
      case Application.get_env(:platform, :agent_credits_contact) do
        c when is_binary(c) and c != "" -> " To turn them on, contact #{c}."
        _ -> ""
      end

    [
      "Transcription runs on each person's device.",
      "Agent credits turn on server transcription." <> contact
    ]
  end

  @doc "When this month's limit resets: the first of next month, as \"1 December\"."
  @spec reset_date(map()) :: String.t()
  def reset_date(%{"period_start" => iso}) when is_binary(iso) do
    case Date.from_iso8601(iso) do
      {:ok, date} -> format_date(Date.shift(date, month: 1))
      _ -> next_month()
    end
  end

  def reset_date(_), do: next_month()

  defp next_month do
    Date.utc_today() |> Date.beginning_of_month() |> Date.shift(month: 1) |> format_date()
  end

  defp format_date(date), do: Calendar.strftime(date, "%-d %B")

  # ── Chat refusals (canvas 01a22e27 rev 9, "Refusals in chat") ──────────

  @doc """
  The chat refusal line for `cause`, agent `name`, by role:
  `%{text: String.t(), action: atom() | nil}`. `ctx` carries what the
  notice recorded when it was posted: `limit_millicredits` and
  `at_ceiling` (for `monthly_cap_reached`), and the guard's numbers for
  `agent_paused`. Members never see an amount.
  """
  @spec refusal(atom(), String.t(), :admin | :member, map()) :: %{
          text: String.t(),
          action: atom() | nil,
          note: String.t() | nil
        }
  def refusal(cause, name, role, ctx \\ %{})

  def refusal(:monthly_cap_reached, name, :admin, ctx) do
    base =
      case ctx["limit_millicredits"] do
        limit when is_integer(limit) ->
          "#{name} can't reply: this install reached its #{money(limit)} monthly limit."

        _ ->
          "#{name} can't reply: this install reached its monthly limit."
      end

    if ctx["at_ceiling"] == true,
      do: line(base <> " " <> @ceiling_ask, nil),
      else: line(base, :raise_limit)
  end

  def refusal(:monthly_cap_reached, name, :member, _ctx),
    do: line("#{name} can't reply. Ask an admin about the monthly limit.", nil)

  def refusal(:out_of_credits, name, :admin, _ctx),
    do: line("#{name} can't reply: this install is out of agent credits.", :add_credits)

  def refusal(:out_of_credits, name, :member, _ctx),
    do: line("#{name} can't reply. Ask an admin about agent credits.", nil)

  # Invoice unpaid is only what `ai_usage_suspended` means; usage switched
  # off (credits off, no link) has the plan's own line.
  def refusal(:agent_usage_off, name, :admin, %{"code" => "ai_usage_suspended"}) do
    line(
      "#{name} can't reply: agent usage is off for this install because an invoice is unpaid.",
      :pay_invoice
    )
  end

  def refusal(:agent_usage_off, name, :admin, _ctx),
    do: line("Agent usage is off for this install. #{name} can't reply until it's back on.", nil)

  def refusal(:agent_usage_off, name, :member, %{"code" => "ai_usage_suspended"}),
    do: line("#{name} can't reply. Ask an admin.", nil)

  def refusal(:agent_usage_off, _name, :member, _ctx),
    do: line("Agent usage is off for this install. Ask an admin.", nil)

  # Canvas 01a22e47: name the provider when the gateway's refusal did
  # (`provider_label`; "OpenRouter" for its models). No Retry: a retry
  # cannot be shown to succeed.
  def refusal(:gateway_provider_unavailable, name, _role, %{"provider_label" => label})
      when is_binary(label) and label != "",
      do: line("#{name} can't reply right now: #{label}'s model service is down.", nil)

  def refusal(:gateway_provider_unavailable, name, _role, _ctx),
    do: line("#{name} can't reply right now: the model service is down.", nil)

  def refusal(:price_not_configured, name, :admin, _ctx),
    do:
      line(
        "#{name} can't reply: its model isn't available on this install. Contact #{provider()}.",
        nil
      )

  def refusal(:price_not_configured, name, :member, _ctx),
    do: line("#{name} can't reply: its model isn't available right now.", nil)

  def refusal(:agent_paused, name, :admin, ctx) do
    max = ctx["max_millicredits"] || guard(:max_millicredits)
    minutes = div(ctx["window_s"] || guard(:window_s), 60)

    %{
      text: "#{name} is paused: it spent more than #{money(max)} in #{minutes} minutes.",
      action: :resume,
      note: "If it keeps happening, check what #{name} is doing."
    }
  end

  def refusal(:agent_paused, name, :member, _ctx),
    do: line("#{name} is paused for spending too fast. Ask an admin to resume it.", nil)

  def refusal(_cause, name, _role, _ctx),
    do: line("Something went wrong before #{name} could reply.", nil)

  defp line(text, action), do: %{text: text, action: action, note: nil}

  defp guard(key), do: Platform.Hosting.AgentGuard.config()[key]

  @doc "An action's button label."
  @spec action_label(atom()) :: String.t() | nil
  def action_label(:raise_limit), do: "Raise limit"
  def action_label(:add_credits), do: "Add credits"
  def action_label(:pay_invoice), do: "Pay invoice"
  def action_label(:update_card), do: "Update card"
  def action_label(:resume), do: "Resume"
  def action_label(_), do: nil

  # ── Notices (canvas 01a22e21 rev 11, "Warnings before a stop") ─────────

  @doc "The 50% / 90% notice text (`Platform.Hosting.UsageNotices.line/2`)."
  @spec notice(50 | 90, map()) :: String.t()
  defdelegate notice(threshold, usage), to: Platform.Hosting.UsageNotices, as: :line

  @doc "The 90% strap on the panel (warning), or nil."
  @spec strap(map() | :unavailable) :: String.t() | nil
  def strap(%{"used_pct" => pct} = usage) when is_integer(pct) and pct >= 90 and pct < 100 do
    if mode(usage) == :postpaid, do: notice(90, usage)
  end

  def strap(_), do: nil
end
