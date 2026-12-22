defmodule PlatformWeb.ControlCenter.MeteredPicker do
  @moduledoc """
  The New agent dialog's Model picker for metered agent usage (task
  01a22e24 stage 4; canvas 01a22e27 rev 9). Rendered by
  `PlatformWeb.ControlCenter.Onboarding` in place of the Harness fieldset
  ONLY while `Platform.Hosting.AgentUsage.metered_available?/0`; otherwise
  the native flow is today's form, untouched.

  The view map (`load/1`) carries:

    * `status` - `:loading`, `:ready`, `:failed` (couldn't load models),
      `:none` (no model offered) or `:own_login` (the person chose "Use your
      own model subscription instead": today's harness form);
    * `models`, `selected` (the default from the gateway), `usage` (the
      `/balance` answer, or `:unavailable`), `admin?`, `name`, `name_error`.

  Members never see an amount: every amount comes through
  `PlatformWeb.AgentUsageCopy`, by role.

  ## Provider groups (task 01a22e45 stage 4; canvas 01a22e47)

  When two or more providers have listed models, the one set of radios
  (all named `native[model]`) sits in an outer fieldset with the legend
  "Model" and one nested fieldset per provider, its legend the group
  heading, in the fixed order Anthropic, OpenAI, Google, "Other labs, via
  OpenRouter" (by `provider`; any other provider after, under its
  `provider_label`). Each group shows at most
  `config :platform, :agent_picker_models_per_group` models (default 3, in
  `position` order, the default model always shown); an over-cap group is
  followed by its own "Show all" button, outside the radio set, which
  expands it and moves focus to its first newly shown model. With one
  provider the picker is step 3's, unchanged: no heading and no cap.
  OpenRouter cards read "<Lab> <Model>", their price hint ends ", typical"
  and they are described by a visually hidden "via OpenRouter". A model
  is listed once, and only when a harness exists for its wire
  (`AgentUsage.harness_for/1`); the harness is never named.
  """
  use Phoenix.Component

  alias Platform.Hosting.AgentUsage
  alias PlatformWeb.AgentUsageCopy, as: Copy

  @doc "The state while models load (before `load/1` answers)."
  @spec loading(boolean()) :: map()
  def loading(admin?) do
    %{
      status: :loading,
      models: [],
      selected: nil,
      usage: :unavailable,
      admin?: admin?,
      name: "",
      name_error: nil,
      default: nil,
      expanded: [],
      focus_model: nil
    }
  end

  @doc "Read the offer and this month's usage, server-side. For `start_async`."
  @spec load(boolean()) :: map()
  def load(admin?) do
    base = loading(admin?)

    usage =
      case AgentUsage.balance() do
        {:ok, balance} -> balance
        _ -> :unavailable
      end

    case AgentUsage.models() do
      {:ok, models} when is_list(models) ->
        case listable(models) do
          [] ->
            %{base | status: :none, usage: usage}

          models ->
            default = Enum.find(models, & &1["is_default"]) || hd(models)

            %{
              base
              | status: :ready,
                models: models,
                selected: default["model"],
                default: default["model"],
                usage: usage
            }
        end

      {:error, _} ->
        %{base | status: :failed, usage: usage}
    end
  end

  @doc "Why Create agent is aria-disabled, or nil when it is enabled."
  @spec blocked_reason(map()) :: String.t() | nil
  def blocked_reason(%{status: :loading}), do: "Loading models…"
  def blocked_reason(%{status: :failed}), do: "Couldn't load models."

  def blocked_reason(%{status: :none, admin?: true}),
    do:
      "No models are available on this install yet. Contact #{PlatformWeb.AgentUsageCopy.provider()}."

  def blocked_reason(%{status: :none}), do: "No models are available yet."

  def blocked_reason(%{usage: usage, admin?: admin?}) do
    case Copy.stopped(usage) do
      nil -> nil
      reason -> Copy.stopped_line(reason, usage, if(admin?, do: :admin, else: :member))
    end
  end

  # The stopped line's one action for an admin: Raise limit below the
  # owner's ceiling; at it the line itself carries the ceiling ask.
  defp stop_action(usage) do
    case Copy.stopped(usage) do
      :monthly_cap_reached -> Copy.raise_or_ceiling(usage)
      _ -> nil
    end
  end

  # Google's models show no price anywhere in the app (task 01a29ad3).
  @unpriced_providers ["google"]

  @doc """
  The price hint for one model: \"about <cur>X a short reply\", or nil when
  there is none to show (always, for Google's models).
  """
  @spec price_hint(map()) :: String.t() | nil
  def price_hint(%{"provider" => provider}) when provider in @unpriced_providers, do: nil

  def price_hint(%{"short_reply_charged_micros" => micros}) when not is_nil(micros),
    do: "about #{Copy.micros(micros)} a short reply"

  def price_hint(_), do: nil

  # Each model once, and only on a wire a harness exists for.
  defp listable(models) do
    models
    |> Enum.filter(&match?({:ok, _}, AgentUsage.harness_for(&1)))
    |> Enum.uniq_by(& &1["model"])
  end

  @doc """
  The name on a model's card: \"<Lab> <Model>\" for a model served through
  OpenRouter, else the gateway's label.
  """
  @spec display_name(map()) :: String.t()
  def display_name(%{"provider" => "openrouter", "lab" => lab} = model)
      when is_binary(lab) and lab != "",
      do: "#{lab} #{model["label"] || model["model"]}"

  def display_name(model), do: model["label"] || model["model"]

  @doc "The card's price hint, with \", typical\" when the gateway says so (OpenRouter)."
  @spec card_price_hint(map()) :: String.t() | nil
  def card_price_hint(model) do
    case price_hint(model) do
      nil -> nil
      hint -> if model["typical"] == true, do: hint <> ", typical", else: hint
    end
  end

  @group_order ["anthropic", "openai", "google", "openrouter"]

  @doc "Models shown per provider group before its Show all button."
  @spec per_group() :: pos_integer()
  def per_group do
    case Application.get_env(:platform, :agent_picker_models_per_group, 3) do
      n when is_integer(n) and n > 0 -> n
      _ -> 3
    end
  end

  @doc """
  The provider groups, in the fixed order, each `%{provider, heading,
  show_all, models, visible, over_cap?}`.
  """
  @spec groups(map()) :: [map()]
  def groups(%{models: models} = picker) do
    cap = per_group()
    expanded = Map.get(picker, :expanded, [])
    default = Map.get(picker, :default)

    models
    |> Enum.group_by(&(&1["provider"] || "anthropic"))
    |> Enum.sort_by(fn {provider, [first | _]} ->
      {group_rank(provider), Enum.find_index(models, &(&1 == first))}
    end)
    |> Enum.map(fn {provider, group} ->
      group = Enum.sort_by(group, &position/1)

      visible =
        if provider in expanded,
          do: group,
          else:
            group
            |> Enum.with_index()
            |> Enum.filter(fn {m, i} -> i < cap or m["model"] == default end)
            |> Enum.map(&elem(&1, 0))

      %{
        provider: provider,
        heading: heading(provider, group),
        show_all: show_all_label(provider, group),
        models: group,
        visible: visible,
        over_cap?: length(visible) < length(group)
      }
    end)
  end

  @doc "True when two or more providers have listed models: then groups render."
  @spec grouped?(map()) :: boolean()
  def grouped?(%{status: :ready, models: models}),
    do: models |> Enum.map(&(&1["provider"] || "anthropic")) |> Enum.uniq() |> length() >= 2

  def grouped?(_picker), do: false

  @doc "Expand `provider`'s group; focus moves to its first newly shown model."
  @spec show_all(map(), String.t()) :: map()
  def show_all(picker, provider) do
    case Enum.find(groups(picker), &(&1.provider == provider)) do
      %{over_cap?: true, models: models, visible: visible} ->
        first_new = Enum.find(models, &(&1 not in visible))

        %{
          picker
          | expanded: [provider | Map.get(picker, :expanded, [])],
            focus_model: first_new && first_new["model"]
        }

      _ ->
        picker
    end
  end

  @doc "Keep the chosen model and typed name (`phx-change`)."
  @spec change(map(), map()) :: map()
  def change(picker, params) do
    selected =
      case params["model"] do
        model when is_binary(model) ->
          if Enum.any?(picker.models, &(&1["model"] == model)), do: model, else: picker.selected

        _ ->
          picker.selected
      end

    name = if is_binary(params["name"]), do: params["name"], else: picker.name
    %{picker | selected: selected, name: name}
  end

  defp group_rank(provider) do
    Enum.find_index(@group_order, &(&1 == provider)) || length(@group_order)
  end

  defp position(%{"position" => n}) when is_integer(n), do: n
  defp position(_model), do: nil

  defp heading("openrouter", _group), do: "Other labs, via OpenRouter"

  defp heading(provider, [first | _]) do
    case first["provider_label"] do
      label when is_binary(label) and label != "" -> label
      _ -> default_label(provider)
    end
  end

  defp default_label("anthropic"), do: "Anthropic"
  defp default_label("openai"), do: "OpenAI"
  defp default_label("google"), do: "Google"
  defp default_label(provider), do: provider

  defp show_all_label("openrouter", group), do: "Show all #{length(group)} models from other labs"

  defp show_all_label(provider, group),
    do: "Show all #{length(group)} #{heading(provider, group)} models"

  # A stable DOM id per model (its place in the offer), so a Show all
  # insert patches by id and only the new cards mount.
  defp radio_id(picker, model) do
    "metered-model-#{Enum.find_index(picker.models, &(&1["model"] == model["model"]))}"
  end

  defp priced_groups(%{status: :ready} = picker),
    do: Enum.reject(groups(picker), &(&1.provider in @unpriced_providers))

  defp priced_groups(_picker), do: []

  defp openrouter_listed?(picker), do: Enum.any?(picker.models, &(&1["provider"] == "openrouter"))

  attr :picker, :map, required: true

  def form(assigns) do
    picker = assigns.picker
    role = if picker.admin?, do: :admin, else: :member

    assigns =
      assigns
      |> assign(:blocked, blocked_reason(picker))
      |> assign(:sentence, Copy.limit_sentence(picker.usage, role))
      |> assign(:stopped?, Copy.stopped(picker.usage) != nil)
      |> assign(:stop_action, stop_action(picker.usage))
      |> assign(:grouped?, grouped?(picker))
      |> assign(:priced_groups, priced_groups(picker))

    ~H"""
    <form
      id="native-agent-form"
      phx-submit="submit_native"
      phx-change={@grouped? && "metered_change"}
      class="mt-6 space-y-4"
      data-role="metered-picker"
    >
      <input type="hidden" name="native[usage]" value="metered" />
      <label class="form-control">
        <span class="mb-1 text-sm font-semibold text-base-content">Name</span>
        <input
          type="text"
          id="native-agent-name"
          name="native[name]"
          value={@picker.name}
          class="input input-bordered w-full"
          autocomplete="off"
          autofocus
          aria-invalid={@picker.name_error && "true"}
          aria-describedby={@picker.name_error && "native-agent-name-error"}
          phx-mounted={@picker.name_error && Phoenix.LiveView.JS.focus()}
        />
        <span
          :if={@picker.name_error}
          id="native-agent-name-error"
          data-role="name-error"
          class="mt-1 text-sm text-base-content"
        >
          {@picker.name_error}
        </span>
      </label>

      <fieldset :if={@grouped?} data-role="model-groups">
        <legend id="metered-model-label" class="mb-1 text-sm font-semibold text-base-content">
          Model
        </legend>
        <div class="space-y-4">
          <div :for={group <- groups(@picker)} class="space-y-2">
            <fieldset data-role="model-group" data-provider={group.provider} class="space-y-2">
              <legend data-role="group-heading" class="mb-1 text-xs font-semibold text-subtle">
                {group.heading}
              </legend>
              <span
                :if={group.provider == "openrouter"}
                id="metered-via-openrouter"
                class="sr-only"
              >
                via OpenRouter
              </span>
              <.model_card
                :for={model <- group.visible}
                model={model}
                picker={@picker}
                id={radio_id(@picker, model)}
              />
            </fieldset>
            <button
              :if={group.over_cap?}
              type="button"
              phx-click="metered_show_all"
              phx-value-provider={group.provider}
              data-role="show-all"
              data-provider={group.provider}
              class="link text-xs text-subtle"
            >
              {group.show_all}
            </button>
          </div>
        </div>
      </fieldset>

      <fieldset :if={!@grouped?} role="radiogroup" aria-labelledby="metered-model-label">
        <legend id="metered-model-label" class="mb-1 text-sm font-semibold text-base-content">
          Model
        </legend>
        <p
          :if={@picker.status == :loading}
          data-role="models-loading"
          class="text-sm text-base-content"
        >
          Loading models…
        </p>
        <p :if={@picker.status == :failed} data-role="models-failed" class="text-sm text-base-content">
          Couldn't load models.
          <button type="button" phx-click="metered_retry" class="btn btn-ghost btn-xs">Retry</button>
        </p>
        <p :if={@picker.status == :none} data-role="models-none" class="text-sm text-base-content">
          {blocked_reason(@picker)}
        </p>
        <div :if={@picker.status == :ready} class="space-y-2">
          <span :if={openrouter_listed?(@picker)} id="metered-via-openrouter" class="sr-only">
            via OpenRouter
          </span>
          <.model_card :for={model <- @picker.models} model={model} picker={@picker} />
        </div>
      </fieldset>

      <p :if={@picker.status == :ready} class="text-xs text-subtle">
        Long conversations and tool use cost more per reply.
      </p>
      <details :if={@priced_groups != []} data-role="price-disclosure" class="text-xs text-subtle">
        <summary class="cursor-pointer">How prices work</summary>
        <div :for={group <- @priced_groups}>
          <div :for={model <- group.models} class="mt-2">
            <p class="font-medium">{display_name(model)}, per million tokens:</p>
            <p :for={{unit, price} <- unit_prices(model)} class="tabular-nums">
              {unit}: {Copy.micros(price)}
            </p>
          </div>
          <p :if={group.provider == "openrouter"} data-role="openrouter-prices" class="mt-2">
            Prices for these models vary with how each call is routed. These are typical. You're charged what each call actually costs.
          </p>
        </div>
      </details>

      <p
        :if={!@stopped? && @picker.status != :loading}
        data-role="limit-sentence"
        class="text-sm font-medium text-base-content"
      >
        {@sentence.text}
        <a
          :if={@picker.admin? && @sentence.action == :raise_limit}
          href="/admin#agent-usage"
          class="link"
        >
          Raise limit
        </a>
        <span
          :if={@picker.admin? && @sentence.action == :add_credits}
          class="block text-xs text-subtle"
        >
          {Copy.add_credits_line()}
        </span>
      </p>
      <p
        :if={@picker.admin? && @sentence.action == :ceiling && !@stopped?}
        data-role="ceiling-line"
        class="text-xs text-subtle"
      >
        {Copy.ceiling_line(@picker.usage)}
      </p>

      <p
        :if={@stopped?}
        id="metered-blocked"
        data-role="limit-reached"
        class="flex items-start gap-2 text-sm font-semibold text-base-content"
      >
        <span class="hero-x-circle mt-0.5 size-5 shrink-0 text-error" aria-hidden="true" />
        <span>
          {@blocked}
          <a
            :if={@picker.admin? && @stop_action == :raise_limit}
            href="/admin#agent-usage"
            data-role="limit-reached-raise"
            class="link font-medium"
          >
            Raise limit
          </a>
        </span>
      </p>
      <p :if={!@stopped? && @blocked} id="metered-blocked" class="sr-only">{@blocked}</p>

      <button
        type="button"
        phx-click="metered_own_login"
        data-role="own-login-link"
        class="link text-xs text-subtle"
      >
        Use your own model subscription instead
      </button>

      <div class="flex justify-end gap-2">
        <button type="button" phx-click="close_onboarding" class="btn btn-ghost">Cancel</button>
        <button
          type="submit"
          class="btn btn-primary"
          data-role="create-agent"
          aria-disabled={@blocked && "true"}
          aria-describedby={@blocked && "metered-blocked"}
        >
          Create agent
        </button>
      </div>
    </form>
    """
  end

  attr :model, :map, required: true
  attr :picker, :map, required: true
  # Set in the grouped picker only: a stable id so a Show all insert
  # mounts only the new cards (and focuses the first of them).
  attr :id, :string, default: nil

  defp model_card(assigns) do
    model = assigns.model
    openrouter? = model["provider"] == "openrouter"

    assigns =
      assigns
      |> assign(:name, display_name(model))
      |> assign(:hint, card_price_hint(model))
      |> assign(:describedby, openrouter? && "metered-via-openrouter")
      |> assign(
        :focus,
        assigns.id && assigns.picker[:focus_model] == model["model"] &&
          Phoenix.LiveView.JS.focus()
      )

    ~H"""
    <label
      data-role="model-card"
      data-model={@model["model"]}
      class="flex cursor-pointer items-start gap-3 rounded-box border border-edge px-3 py-3 has-[:checked]:ring-2 has-[:checked]:ring-inset has-[:checked]:ring-base-content has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-dashed has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-base-content"
    >
      <input
        type="radio"
        id={@id}
        name="native[model]"
        value={@model["model"]}
        checked={@model["model"] == @picker.selected}
        aria-label={Enum.join(Enum.reject([@name, @hint], &is_nil/1), ", ")}
        aria-describedby={@describedby}
        phx-mounted={@focus}
        class="peer sr-only"
      />
      <span class="min-w-0 flex-1">
        <span class="flex items-baseline justify-between gap-3">
          <span data-role="model-name" class="text-sm font-medium text-base-content">
            {@name}
          </span>
          <span
            :if={@hint}
            class="text-sm font-medium tabular-nums text-base-content"
          >
            {@hint}
          </span>
        </span>
        <span :if={@model["good_for"]} class="block text-xs text-subtle">
          {@model["good_for"]}
        </span>
      </span>
      <span
        class="hero-check mt-0.5 size-4 shrink-0 text-base-content invisible peer-checked:visible"
        aria-hidden="true"
      />
    </label>
    """
  end

  @unit_names [
    {"input_token", "Input"},
    {"output_token", "Output"},
    {"cache_write_token", "Cache write"},
    {"cache_read_token", "Cache read"}
  ]

  defp unit_prices(model) do
    prices = model["price_per_million_micros"] || %{}

    for {unit, label} <- @unit_names, price = prices[unit], not is_nil(price), do: {label, price}
  end
end
