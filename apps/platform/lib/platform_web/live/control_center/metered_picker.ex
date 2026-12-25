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

  A model shows its name and nothing else: no price, hint or description
  (task 01a29583; canvas 01a29f47 rev 3).

  ## The list (`model_list/1`)

  One radio set, used by this form and by
  `PlatformWeb.ControlCenter.CharacterWays.model_choices/1`. Models are
  grouped by maker (`provider`): the default model's maker first, then the
  fixed order Anthropic, OpenAI, "Other labs, via OpenRouter", then any
  other maker under its `provider_label`. The default model is first in its
  group; the rest follow by `position`. Maker headings show only when two or
  more makers are listed.

  Every model of a maker is listed. Only the OpenRouter group is cut, to
  `config :platform, :agent_picker_models_per_group` models (default 3), and
  only beside another maker and where the caller can expand it: its "Show
  all" button follows the group and moves focus to its first newly shown
  model. OpenRouter rows read "<Lab> <Model>" and are described by a visually
  hidden "via OpenRouter". A model is listed once, and only when a harness
  exists for its wire (`AgentUsage.harness_for/1`); the harness is never
  named.
  """
  use Phoenix.Component

  alias Platform.Hosting.{AgentUsage, CreditPurchases}
  alias PlatformWeb.AgentUsageCopy, as: Copy

  @doc """
  The state while models load (before `load/2` answers). `offer_credits?`:
  `Platform.Hosting.CreditPurchases.offer_buy?/2` for who is looking.
  """
  @spec loading(boolean(), boolean()) :: map()
  def loading(admin?, offer_credits? \\ false) do
    %{
      status: :loading,
      models: [],
      selected: nil,
      usage: :unavailable,
      admin?: admin?,
      offer_credits?: offer_credits?,
      refused?: false,
      support_contact: nil,
      name: "",
      name_error: nil,
      default: nil,
      expanded: [],
      focus_model: nil,
      retried?: false
    }
  end

  @doc "Read the offer and this month's usage, server-side. For `start_async`."
  @spec load(boolean(), boolean()) :: map()
  def load(admin?, offer_credits? \\ false) do
    # Before the balance is asked for: the balance is the newer of the two.
    base = %{
      loading(admin?, offer_credits?)
      | refused?: CreditPurchases.refused_over_invoice?(),
        support_contact: Copy.support_contact()
    }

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
    do: "No models are available on this install yet."

  def blocked_reason(%{status: :none}), do: "No models are available yet."

  def blocked_reason(%{usage: usage, admin?: admin?} = picker) do
    case stop(picker) do
      nil -> nil
      :invoice_unpaid when admin? -> :unavailable |> Copy.panel_stop(nil, true) |> elem(0)
      reason -> Copy.stopped_line(reason, usage, if(admin?, do: :admin, else: :member))
    end
  end

  # An unpaid invoice comes first: buying doesn't end that stop.
  defp stop(%{usage: usage} = picker) do
    if Copy.invoice_unpaid?(usage, Map.get(picker, :refused?, false), false),
      do: :invoice_unpaid,
      else: Copy.stopped(usage)
  end

  attr :picker, :map, required: true

  @doc "The way out of the out-of-credits line, for whoever it may be offered to."
  def add_credits(assigns) do
    ~H"""
    <a
      :if={@picker.offer_credits? && stop(@picker) == :out_of_credits}
      href="/admin#agent-usage"
      data-role="picker-add-credits"
      class="link inline-flex min-h-11 items-center font-medium"
    >
      {Copy.action_label(:add_credits)}
    </a>
    """
  end

  attr :picker, :map, required: true

  @doc "Beside \"No models are available on this install yet.\", for an admin."
  def contact_support(assigns) do
    ~H"""
    <a
      :if={@picker.status == :none && @picker.admin? && @picker.support_contact}
      href={@picker.support_contact}
      data-role="picker-contact-support"
      class="link inline-flex min-h-11 items-center font-medium"
    >
      {Copy.action_label(:contact_support)}
    </a>
    """
  end

  # The stopped line's one action for an admin: Raise limit below the
  # owner's ceiling; at it the line itself carries the ceiling ask.
  defp stop_action(picker) do
    case stop(picker) do
      :monthly_cap_reached -> Copy.raise_or_ceiling(picker.usage)
      _ -> nil
    end
  end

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

  @group_order ["anthropic", "openai", "openrouter"]

  @doc "OpenRouter models shown before their Show all button."
  @spec per_group() :: pos_integer()
  def per_group do
    case Application.get_env(:platform, :agent_picker_models_per_group, 3) do
      n when is_integer(n) and n > 0 -> n
      _ -> 3
    end
  end

  @doc """
  The groups by maker, the default model's first, each `%{provider, heading,
  show_all, models, visible, over_cap?}`.
  """
  @spec groups(map()) :: [map()]
  def groups(%{models: models} = picker) do
    cap = per_group()
    expanded = Map.get(picker, :expanded, [])
    default = Map.get(picker, :default)
    default? = &(&1["model"] == default)
    cut? = grouped?(picker)

    models
    |> Enum.group_by(&(&1["provider"] || "anthropic"))
    |> Enum.sort_by(fn {provider, [first | _] = group} ->
      {not Enum.any?(group, default?), group_rank(provider),
       Enum.find_index(models, &(&1 == first))}
    end)
    |> Enum.map(fn {provider, group} ->
      group = Enum.sort_by(group, &{not default?.(&1), position(&1)})

      visible =
        if cut? and provider == "openrouter" and provider not in expanded,
          do: Enum.take(group, cap),
          else: group

      %{
        provider: provider,
        heading: heading(provider, group),
        show_all: "Show all #{length(group)} models from other labs",
        models: group,
        visible: visible,
        over_cap?: length(visible) < length(group)
      }
    end)
  end

  @doc "True when two or more makers have listed models: then headings render."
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

  @doc """
  `new` instead of `old` after the offer was read again: what the person chose stays,
  if it is still on offer, and a list that is there stays if the read failed.
  """
  @spec reread(map(), map()) :: map()
  def reread(new, %{status: :ready} = old) do
    if new.status == :failed,
      do: %{
        old
        | usage: new.usage,
          refused?: new.refused?,
          offer_credits?: new.offer_credits?
      },
      else:
        change(%{new | expanded: old.expanded}, %{"model" => old.selected, "name" => old.name})
  end

  # The person pressed Retry, and that button goes away: the focus goes to the model
  # that is chosen (`load/2` chooses one).
  def reread(%{status: :ready} = new, %{retried?: true}), do: %{new | focus_model: new.selected}
  def reread(new, _old), do: new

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
  defp default_label(provider), do: provider

  attr :id, :string, required: true
  attr :picker, :map, required: true
  attr :name, :string, required: true, doc: "the radios' field name"

  attr :on_show_all, :string,
    default: nil,
    doc: "the event that expands the OpenRouter group; without one nothing is cut"

  slot :inner_block, doc: "the line shown while the list is not ready"

  @doc """
  The model list: one radio set under the label "Pick a model", its models
  grouped by maker, by name alone. It grows with the page.
  """
  def model_list(assigns) do
    ready? = assigns.picker.status == :ready

    assigns =
      assigns
      |> assign(:ready?, ready?)
      |> assign(:groups, if(ready?, do: groups(assigns.picker), else: []))
      |> assign(:headings?, grouped?(assigns.picker))

    ~H"""
    <div
      id={@id}
      data-role="model-list"
      role={@ready? && "radiogroup"}
      aria-labelledby={@ready? && "#{@id}-label"}
    >
      <p id={"#{@id}-label"} class="mb-1 text-sm font-semibold text-base-content">Pick a model</p>
      {render_slot(@inner_block)}
      <div :if={@ready?} class="space-y-4">
        <div :for={group <- @groups} class="space-y-2">
          <div
            data-role="model-group"
            data-provider={group.provider}
            role={@headings? && "group"}
            aria-labelledby={@headings? && "#{@id}-#{group.provider}-heading"}
            class="space-y-2"
          >
            <p
              :if={@headings?}
              id={"#{@id}-#{group.provider}-heading"}
              data-role="group-heading"
              class="text-sm text-secondary"
            >
              {group.heading}
            </p>
            <span
              :if={group.provider == "openrouter"}
              id={"#{@id}-via-openrouter"}
              class="sr-only"
            >
              via OpenRouter
            </span>
            <.model_card
              :for={model <- if(@on_show_all, do: group.visible, else: group.models)}
              id={"#{@id}-#{model["model"]}"}
              name={@name}
              model={model}
              picker={@picker}
              describedby={group.provider == "openrouter" && "#{@id}-via-openrouter"}
            />
          </div>
          <button
            :if={@on_show_all && group.over_cap?}
            type="button"
            phx-click={@on_show_all}
            phx-value-provider={group.provider}
            data-role="show-all"
            data-provider={group.provider}
            class="link min-h-11 text-sm text-secondary"
          >
            {group.show_all}
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :picker, :map, required: true

  def form(assigns) do
    picker = assigns.picker

    assigns =
      assigns
      |> assign(:blocked, blocked_reason(picker))
      |> assign(:stopped?, stop(picker) != nil)
      |> assign(:stop_action, stop_action(picker))

    ~H"""
    <form
      id="native-agent-form"
      phx-submit="submit_native"
      phx-change="metered_change"
      class="mt-6 space-y-4"
      data-role="metered-picker"
    >
      <input type="hidden" name="native[usage]" value="metered" />
      <label class="form-control block">
        <span class="mb-1 text-sm font-semibold text-base-content">Name</span>
        <input
          type="text"
          id="native-agent-name"
          name="native[name]"
          value={@picker.name}
          class="input input-bordered min-h-11 w-full"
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

      <.model_list
        id="metered-model"
        name="native[model]"
        picker={@picker}
        on_show_all="metered_show_all"
      >
        <p
          :if={@picker.status == :loading}
          data-role="models-loading"
          class="text-sm text-base-content"
        >
          Loading models…
        </p>
        <p :if={@picker.status == :failed} data-role="models-failed" class="text-sm text-base-content">
          Couldn't load models.
          <button type="button" phx-click="metered_retry" class="btn btn-ghost btn-xs min-h-11">
            Retry
          </button>
        </p>
        <p :if={@picker.status == :none} data-role="models-none" class="text-sm text-base-content">
          {blocked_reason(@picker)}
          <.contact_support picker={@picker} />
        </p>
      </.model_list>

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
          <.add_credits picker={@picker} />
        </span>
      </p>
      <p :if={!@stopped? && @blocked} id="metered-blocked" class="sr-only">{@blocked}</p>

      <button
        type="button"
        phx-click="metered_own_login"
        data-role="own-login-link"
        class="link min-h-11 text-xs text-subtle"
      >
        Use your own model subscription instead
      </button>

      <div class="flex justify-end gap-2">
        <button type="button" phx-click="close_onboarding" class="btn btn-ghost min-h-11">
          Cancel
        </button>
        <button
          type="submit"
          class="btn btn-primary min-h-11"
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

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :model, :map, required: true
  attr :picker, :map, required: true
  attr :describedby, :any, default: nil

  defp model_card(assigns) do
    # A Show all insert mounts only the new rows and focuses the first. After Retry
    # they are all new (`reread/2`).
    focus? = assigns.picker[:focus_model] == assigns.model["model"]

    assigns =
      assigns
      |> assign(:label, display_name(assigns.model))
      |> assign(:focus, focus? && Phoenix.LiveView.JS.focus())

    ~H"""
    <label
      for={@id}
      data-role="model-card"
      data-model={@model["model"]}
      class="flex min-h-11 cursor-pointer items-center gap-3 rounded-box border border-edge px-3 py-2 has-[:checked]:border-base-content"
    >
      <input
        type="radio"
        id={@id}
        name={@name}
        value={@model["model"]}
        checked={@model["model"] == @picker.selected}
        aria-label={@label}
        aria-describedby={@describedby}
        phx-mounted={@focus}
        class="radio radio-sm shrink-0 [--input-color:var(--color-base-content)]"
      />
      <span data-role="model-name" class="min-w-0 text-sm font-medium text-base-content">
        {@label}
      </span>
    </label>
    """
  end
end
