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
      name_error: nil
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
      {:ok, []} ->
        %{base | status: :none, usage: usage}

      {:ok, models} ->
        default = Enum.find(models, & &1["is_default"]) || hd(models)
        %{base | status: :ready, models: models, selected: default["model"], usage: usage}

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

  @doc "The price hint for one model: \"about <cur>X a short reply\"."
  @spec price_hint(map()) :: String.t() | nil
  def price_hint(%{"short_reply_charged_micros" => micros}) when not is_nil(micros),
    do: "about #{Copy.micros(micros)} a short reply"

  def price_hint(_), do: nil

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

    ~H"""
    <form
      id="native-agent-form"
      phx-submit="submit_native"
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

      <fieldset role="radiogroup" aria-labelledby="metered-model-label">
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
          <label
            :for={model <- @picker.models}
            data-role="model-card"
            data-model={model["model"]}
            class="flex cursor-pointer items-start gap-3 rounded-box border border-edge px-3 py-3 has-[:checked]:ring-2 has-[:checked]:ring-inset has-[:checked]:ring-base-content has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-dashed has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-base-content"
          >
            <input
              type="radio"
              name="native[model]"
              value={model["model"]}
              checked={model["model"] == @picker.selected}
              aria-label={
                Enum.join(
                  Enum.reject([model["label"] || model["model"], price_hint(model)], &is_nil/1),
                  ", "
                )
              }
              class="peer sr-only"
            />
            <span class="min-w-0 flex-1">
              <span class="flex items-baseline justify-between gap-3">
                <span class="text-sm font-medium text-base-content">
                  {model["label"] || model["model"]}
                </span>
                <span
                  :if={price_hint(model)}
                  class="text-sm font-medium tabular-nums text-base-content"
                >
                  {price_hint(model)}
                </span>
              </span>
              <span :if={model["good_for"]} class="block text-xs text-subtle">
                {model["good_for"]}
              </span>
            </span>
            <span
              class="hero-check mt-0.5 size-4 shrink-0 text-base-content invisible peer-checked:visible"
              aria-hidden="true"
            />
          </label>
        </div>
      </fieldset>

      <p :if={@picker.status == :ready} class="text-xs text-subtle">
        Long conversations and tool use cost more per reply.
      </p>
      <details :if={@picker.status == :ready} data-role="price-disclosure" class="text-xs text-subtle">
        <summary class="cursor-pointer">How prices work</summary>
        <div :for={model <- @picker.models} class="mt-2">
          <p class="font-medium">{model["label"] || model["model"]}, per million tokens:</p>
          <p :for={{unit, price} <- unit_prices(model)} class="tabular-nums">
            {unit}: {Copy.micros(price)}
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
