defmodule PlatformWeb.AdminModelsLive do
  @moduledoc """
  `/admin/models` (task 01a2b8da stage 3): an install admin points each
  install-level AI feature at a provider and model. Backed by
  `Platform.AI.InstallModels` (stage 1); the features read the saved choice
  on their next call (stage 2), so there is no pending or restart state.

  ## Authorization, three times

  The route is in the `:admin` live_session and `PlatformWeb.ModuleGate`
  lists this view as `{:admin, nil}`. The `:admin` rail permission is
  `install.admin` (`Platform.Access.Registry`), which only a root admin
  holds today, so the gate already admits install admins only. `mount/3`
  still re-checks `Platform.Access.authorize_install/1` and redirects
  anyone else, as defence in depth should a role ever carry the rail
  permission without the install-wide right. Every write goes through
  `InstallModels`, which checks again on the actor.

  ## Keys are never on this page

  There is no key text input. The Key select lists `/admin/vault` shared
  secrets by id, slug and name only; no assign, form value, flash or
  attribute ever holds a key value or vault metadata. A failed Test shows a
  fixed sentence (`InstallModels.reason_text/1`), never a response body.

  ## Save policy

  Every choice other than Off saves only after a Test passed for the
  CURRENT provider, model, endpoint and key (Moore, 27 Dec); editing any of
  them clears the result. Save then opens a confirm step naming the
  recipient, and only the confirm writes, passing that recipient to
  `InstallModels.put/4` as `confirmed_destination`.
  """

  use PlatformWeb, :live_view

  alias Platform.Access
  alias Platform.AI.InstallModels
  alias Platform.AI.InstallModels.Destination
  alias Platform.AI.InstallModels.Features
  alias Platform.Vault.Shared

  @fields ~w(provider model base_url credential_id)

  @provider_labels %{
    "off" => "Off",
    "anthropic" => "Anthropic",
    "openai" => "OpenAI",
    "openai_compatible" => "OpenAI-compatible endpoint"
  }

  @hosted_line "Hosted installs can't send messages to a provider you choose until Burrow's privacy policy covers it."

  @impl true
  def mount(_params, _session, socket) do
    actor = socket.assigns[:current_user_record]

    case Access.authorize_install(actor) do
      :ok ->
        {:ok,
         socket
         |> assign(:page_title, "Models")
         |> assign(:hosted?, InstallModels.hosted?())
         |> assign(:notices, Features.read_only_notices())
         |> assign(:keys, vault_keys(actor))
         |> assign(:editing, nil)
         |> assign(:confirm, nil)
         |> assign(:params, %{})
         |> assign(:errors, %{})
         |> assign(:test, nil)
         |> assign(:save_error, nil)
         |> stream_configure(:rows, dom_id: &"model-row-#{&1.key}")
         |> load_entries()}

      _ ->
        {:ok,
         socket
         |> put_flash(:error, "Only an install admin can change model settings.")
         |> redirect(to: ~p"/admin")}
    end
  end

  # id, slug and name only: never a value, never metadata.
  defp vault_keys(actor) do
    case Shared.list(actor) do
      {:ok, creds} -> Enum.map(creds, &%{id: &1.id, slug: &1.slug, name: &1.name})
      _ -> []
    end
  end

  defp load_entries(socket) do
    case InstallModels.list(socket.assigns[:current_user_record]) do
      {:ok, entries} ->
        socket
        |> assign(:entries, Map.new(entries, &{&1.key, &1}))
        |> stream(:rows, entries, reset: true)

      {:error, _} ->
        socket
        |> assign(:entries, %{})
        |> stream(:rows, [], reset: true)
    end
  end

  # ── Events ─────────────────────────────────────────────────────────

  @impl true
  def handle_event("edit", %{"feature" => key}, socket) do
    case {socket.assigns.hosted?, Map.fetch(socket.assigns.entries, key)} do
      {false, {:ok, entry}} ->
        {:noreply,
         socket
         |> assign(:editing, key)
         |> assign(:confirm, nil)
         |> assign(:params, initial_params(entry))
         |> assign(:errors, %{})
         |> assign(:test, nil)
         |> assign(:save_error, nil)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("change", %{"model" => raw}, %{assigns: %{editing: key}} = socket)
      when is_binary(key) do
    params = clean_params(raw)
    changed? = choice(params) != choice(socket.assigns.params)

    {:noreply,
     socket
     |> assign(:params, params)
     |> assign(:errors, live_errors(params, socket.assigns.params, socket.assigns.errors))
     |> assign(:save_error, nil)
     # Any edit to provider, model, endpoint or key voids the last Test.
     |> then(&if(changed?, do: assign(&1, :test, nil), else: &1))}
  end

  def handle_event("test", _params, %{assigns: %{editing: key}} = socket) when is_binary(key) do
    actor = socket.assigns[:current_user_record]
    attrs = choice(socket.assigns.params)

    {:noreply,
     socket
     |> assign(:test, %{state: :running, attrs: attrs})
     |> start_async(:verify, fn -> InstallModels.verify(actor, key, attrs) end)}
  end

  def handle_event("save", _params, %{assigns: %{editing: key}} = socket) when is_binary(key) do
    if save_ready?(socket.assigns) do
      {:noreply, assign(socket, :confirm, :save)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("back", _params, socket), do: {:noreply, assign(socket, :confirm, nil)}

  def handle_event("confirm_save", %{"destination" => destination}, socket) do
    key = socket.assigns.editing
    attrs = save_attrs(socket.assigns)

    case InstallModels.put(socket.assigns[:current_user_record], key, attrs, destination) do
      {:ok, _entry} ->
        {:noreply,
         socket
         |> close_edit()
         |> load_entries()
         |> put_flash(:info, "#{label(key)} saved. It applies on the next request.")}

      {:error, {:invalid, errors}} ->
        {:noreply, socket |> assign(:confirm, nil) |> assign(:errors, errors)}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:confirm, nil)
         |> assign(:save_error, InstallModels.reason_text(reason))}
    end
  end

  def handle_event("confirm_save", _params, socket), do: {:noreply, socket}

  def handle_event("use_default", _params, %{assigns: %{editing: key}} = socket)
      when is_binary(key) do
    {:noreply, assign(socket, :confirm, :clear)}
  end

  def handle_event("confirm_clear", _params, %{assigns: %{editing: key}} = socket)
      when is_binary(key) do
    case InstallModels.clear(socket.assigns[:current_user_record], key) do
      {:ok, _entry} ->
        {:noreply,
         socket
         |> close_edit()
         |> load_entries()
         |> put_flash(:info, "#{label(key)} now uses the server default.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:confirm, nil)
         |> assign(:save_error, InstallModels.reason_text(reason))}
    end
  end

  def handle_event("close", _params, %{assigns: %{editing: key}} = socket) when is_binary(key) do
    _ = InstallModels.cancel_edit(socket.assigns[:current_user_record], key)
    {:noreply, close_edit(socket)}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:verify, {:ok, result}, socket) do
    tested = socket.assigns.test && socket.assigns.test.attrs

    # A result for settings the admin has since edited is dropped.
    if tested == choice(socket.assigns.params) do
      {:noreply, apply_test_result(socket, result, tested)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:verify, {:exit, _reason}, socket) do
    {:noreply,
     assign(socket, :test, %{
       state: :failed,
       attrs: socket.assigns.test && socket.assigns.test.attrs,
       text: InstallModels.reason_text(:unreachable)
     })}
  end

  defp apply_test_result(socket, {:ok, %{token: token, latency_ms: ms, at: at}}, tested) do
    assign(socket, :test, %{
      state: :passed,
      attrs: tested,
      token: token,
      text: passed_text(tested["provider"], at, ms)
    })
  end

  defp apply_test_result(socket, {:error, {:invalid, errors}}, _tested) do
    socket |> assign(:test, nil) |> assign(:errors, errors)
  end

  defp apply_test_result(socket, {:error, reason}, tested) do
    assign(socket, :test, %{
      state: :failed,
      attrs: tested,
      text: InstallModels.reason_text(reason)
    })
  end

  # A stray message must not crash an admin page.
  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  # ── Helpers ────────────────────────────────────────────────────────

  defp close_edit(socket) do
    socket
    |> assign(:editing, nil)
    |> assign(:confirm, nil)
    |> assign(:params, %{})
    |> assign(:errors, %{})
    |> assign(:test, nil)
    |> assign(:save_error, nil)
  end

  defp initial_params(%{source: :settings} = entry) do
    %{
      "provider" => entry.provider,
      "model" =>
        if(entry.model == Features.default_model(entry.key, entry.provider),
          do: "",
          else: entry.model || ""
        ),
      "base_url" => entry.base_url || "",
      "credential_id" => entry.credential_id || ""
    }
  end

  defp initial_params(entry) do
    provider = if entry.provider in entry.providers, do: entry.provider, else: "off"
    %{"provider" => provider, "model" => "", "base_url" => "", "credential_id" => ""}
  end

  defp clean_params(raw) do
    Map.new(@fields, fn f ->
      value = Map.get(raw, f, "")
      {f, if(is_binary(value), do: value, else: "")}
    end)
  end

  # Only the fields the provider uses: what verify/put see and what a
  # Test result is bound to.
  defp choice(%{"provider" => "off"}), do: %{"provider" => "off"}

  defp choice(%{"provider" => "openai_compatible"} = p) do
    %{
      "provider" => "openai_compatible",
      "model" => String.trim(p["model"] || ""),
      "base_url" => String.trim(p["base_url"] || ""),
      "credential_id" => p["credential_id"] || ""
    }
  end

  defp choice(%{"provider" => provider} = p) when is_binary(provider) do
    %{
      "provider" => provider,
      "model" => String.trim(p["model"] || ""),
      "credential_id" => p["credential_id"] || ""
    }
  end

  defp choice(_params), do: %{}

  defp save_attrs(assigns) do
    attrs = choice(assigns.params)

    case assigns.test do
      %{state: :passed, token: token} -> Map.put(attrs, "verify_token", token)
      _ -> attrs
    end
  end

  @doc false
  # Save is enabled for Off, or once a Test passed for exactly these settings.
  def save_ready?(%{params: params, test: test}) do
    case choice(params) do
      %{"provider" => "off"} -> true
      %{"provider" => _} = attrs -> match?(%{state: :passed, attrs: ^attrs}, test)
      _ -> false
    end
  end

  # Errors shown while typing: the endpoint's query/fragment rule and the
  # required Endpoint. The server validates everything again. An Endpoint
  # left empty from the start is not flagged; one the admin CLEARS is, and
  # the message stays until it is filled in again (review, stage 5: a
  # cleared Endpoint used to show only a disabled Save).
  defp live_errors(%{"provider" => "openai_compatible"} = p, prev, prev_errors) do
    url = String.trim(p["base_url"] || "")
    was = String.trim(prev["base_url"] || "")

    cond do
      url == "" and (was != "" or prev_errors[:base_url] == endpoint_required_message()) ->
        %{base_url: endpoint_required_message()}

      url == "" ->
        %{}

      String.contains?(url, ["?", "#"]) ->
        %{base_url: query_message()}

      true ->
        %{}
    end
  end

  defp live_errors(_params, _prev, _prev_errors), do: %{}

  defp endpoint_required_message, do: "Endpoint is required. Enter its base URL."

  defp query_message,
    do: "Remove the ? or # part. The endpoint address can't carry a query string or fragment."

  defp passed_text(provider, at, ms) do
    who = if provider == "openai_compatible", do: "The endpoint", else: provider_label(provider)
    "#{who} answered a test request at #{Calendar.strftime(at, "%H:%M")} UTC (#{ms} ms)."
  end

  defp label(key), do: (Features.get(key) || %{label: key}).label

  @doc false
  def provider_label(provider), do: Map.get(@provider_labels, provider, provider)

  @doc false
  def status_text(:active), do: "Active"
  def status_text(:off), do: "Off"
  def status_text(:needs_key), do: "Needs key"
  def status_text(:no_assignee), do: "No agent assigned"
  def status_text(:arm_conflict), do: "Experiment names another provider"
  def status_text(:hosted_unavailable), do: "Unavailable on hosted installs"
  def status_text(_), do: "Off"

  defp status_tone(:active), do: "info"
  defp status_tone(:off), do: "neutral"
  defp status_tone(_), do: "warning"

  @doc false
  def source_text(%{source: :settings}), do: "Set on this page"

  def source_text(%{source: :shared_vault_key, key: key, provider: provider}) do
    slug = if key == "design_evaluator", do: "openai", else: provider
    "Uses the server's shared #{provider_label(slug)} key"
  end

  def source_text(_entry), do: "From server environment"

  @doc false
  def choice_text(%{provider: provider, model: model})
      when is_binary(provider) and provider != "off" do
    case model do
      m when is_binary(m) and m != "" -> "#{provider_label(provider)} · #{m}"
      _ -> provider_label(provider)
    end
  end

  def choice_text(_entry), do: "No provider selected"

  defp key_options(keys) do
    Enum.map(keys, fn k ->
      label =
        if k.name && k.name != "" && k.name != k.slug, do: "#{k.name} (#{k.slug})", else: k.slug

      {label, k.id}
    end)
  end

  defp provider_options(entry) do
    Enum.map(entry.providers, &{provider_label(&1), &1})
  end

  defp intent_note("meetings_intent"),
    do:
      "Meeting intent uses this model only for an agent assigned to it that has no endpoint of its own."

  defp intent_note(_key), do: nil

  defp server_default_text(entry) do
    sd = entry.server_default || %{}

    case sd[:provider] do
      p when is_binary(p) and p != "off" ->
        Destination.disclosure(entry.key, %{"provider" => p, "base_url" => sd[:base_url]}) ||
          "#{choice_text(sd)}."

      _ ->
        Destination.off_effect(entry.key)
    end
  end

  # ── Render ─────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:entry, assigns.editing && Map.get(assigns.entries, assigns.editing))
      |> assign(:hosted_line, @hosted_line)

    ~H"""
    <div class="flex h-full min-h-0 flex-col bg-base-100" data-role="admin-models">
      <.breadcrumb segments={[
        %{label: "Settings", navigate: ~p"/settings"},
        %{label: "Models", navigate: nil}
      ]} />

      <div class="flex-1 min-h-0 overflow-y-auto p-4 clears-tab-bar">
        <div class="mx-auto max-w-4xl space-y-4">
          <header>
            <h1 class="text-xl font-semibold text-base-content" data-role="models-heading">Models</h1>
            <p class="mt-1 text-sm text-subtle" data-role="models-subtitle">
              Choose the provider and model used by each feature.
            </p>
            <%!-- Moore, stage 5: the page is not the whole picture. One
                 general line, naming no module. --%>
            <p class="mt-1 text-sm text-subtle" data-role="models-scope-note">
              Agents and installed modules can use their own AI provider; those aren't listed here.
            </p>
          </header>

          <p
            :if={@hosted?}
            class="rounded-box border border-warning bg-base-200 px-3 py-2 text-sm text-base-content"
            data-role="models-hosted-note"
          >
            {@hosted_line}
          </p>

          <ul
            id="model-rows"
            phx-update="stream"
            class="divide-y divide-edge rounded-box border border-edge bg-base-100"
            data-role="model-rows"
          >
            <li
              :for={{dom_id, row} <- @streams.rows}
              id={dom_id}
              data-role={"model-row-#{row.key}"}
              data-status={row.status}
              class="flex flex-col gap-2 p-4 md:flex-row md:items-center md:gap-4"
            >
              <div class="min-w-0 md:w-56">
                <p class="font-medium text-base-content" data-role="model-row-name">{row.label}</p>
                <p class="text-xs text-subtle" data-role="model-row-source">{source_text(row)}</p>
              </div>
              <p
                class="min-w-0 flex-1 break-all font-mono text-sm text-base-content"
                data-role="model-row-choice"
              >
                {choice_text(row)}
              </p>
              <div class="flex items-center gap-3 md:justify-end">
                <.chip tone={status_tone(row.status)} data-role="model-row-status">
                  {status_text(row.status)}
                </.chip>
                <.button
                  type="button"
                  variant="secondary"
                  class="btn btn-sm focus-visible-ring"
                  phx-click="edit"
                  phx-value-feature={row.key}
                  disabled={@hosted?}
                  aria-label={"Edit #{row.label}"}
                  data-role="model-row-edit"
                >
                  Edit
                </.button>
              </div>
              <p
                :if={row.conflict_effect}
                class="text-xs text-base-content md:basis-full"
                data-role="model-row-conflict"
              >
                {row.conflict_effect}
              </p>
              <p
                :for={notice <- row.experiment_notices}
                class="text-xs text-base-content md:basis-full"
                data-role="model-row-experiment"
              >
                {notice}
              </p>
            </li>
          </ul>

          <p
            :for={n <- @notices}
            class="text-xs text-subtle"
            data-role={"read-only-notice-#{n.key}"}
          >
            {n.notice}
          </p>
        </div>
      </div>

      <.edit_surface
        :if={@entry}
        entry={@entry}
        params={@params}
        errors={@errors}
        test={@test}
        confirm={@confirm}
        keys={@keys}
        save_error={@save_error}
        save_ready?={save_ready?(%{params: @params, test: @test})}
      />
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :params, :map, required: true
  attr :errors, :map, required: true
  attr :test, :map, default: nil
  attr :confirm, :atom, default: nil
  attr :keys, :list, required: true
  attr :save_error, :string, default: nil
  attr :save_ready?, :boolean, required: true

  defp edit_surface(assigns) do
    attrs = choice(assigns.params)
    provider = attrs["provider"]

    assigns =
      assigns
      |> assign(:provider, provider)
      |> assign(:off?, provider == "off")
      |> assign(:compat?, provider == "openai_compatible")
      |> assign(:recipient, Destination.recipient(assigns.entry.key, attrs))
      |> assign(:disclosure, Destination.disclosure(assigns.entry.key, attrs))
      |> assign(:test_disclosure, Destination.test_disclosure(assigns.entry.key, attrs))
      |> assign(:default_hint, Features.default_model(assigns.entry.key, provider))
      |> assign(:intent_note, intent_note(assigns.entry.key))

    ~H"""
    <div
      id="model-edit"
      class="fixed inset-0 z-50 flex items-end justify-center bg-black/50 md:items-center md:p-4"
      phx-window-keydown="close"
      phx-key="escape"
      data-role="model-edit"
    >
      <%!-- focus_wrap (LiveView's built-in, no app JS) keeps Tab inside the
           aria-modal dialog (review, stage 5). --%>
      <.focus_wrap
        id="model-edit-panel"
        phx-mounted={Phoenix.LiveView.JS.focus_first()}
        class="flex max-h-[92dvh] w-full flex-col rounded-t-box border border-edge bg-base-100 md:max-w-lg md:rounded-box"
        role="dialog"
        aria-modal="true"
        aria-labelledby="model-edit-title"
        data-role="model-edit-panel"
      >
        <div class="flex items-center justify-between gap-2 border-b border-edge px-4 py-3">
          <h2 id="model-edit-title" class="text-base font-semibold text-base-content">
            Edit {@entry.label}
          </h2>
          <button
            type="button"
            class="btn btn-ghost btn-sm focus-visible-ring"
            phx-click="close"
            aria-label="Close"
            data-role="model-edit-close"
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>

        <div
          :if={@confirm == :save}
          class="space-y-4 overflow-y-auto px-4 py-4"
          data-role="model-confirm"
        >
          <p :if={@off?} class="text-base font-medium text-base-content" data-role="confirm-question">
            Turn off {@entry.label}?
          </p>
          <p :if={!@off?} class="text-base font-medium text-base-content" data-role="confirm-question">
            Send {@entry.data_sent} to <span data-role="destination-recipient">{@recipient}</span>?
          </p>
          <div
            class="rounded-box border border-info bg-base-200 px-3 py-2 text-sm text-base-content"
            data-role="destination-panel"
          >
            <p class="mb-1 text-xs font-semibold uppercase tracking-wide text-info">
              Data destination
            </p>
            <p>{@disclosure}</p>
            <p :if={@intent_note && !@off?} class="mt-1">{@intent_note}</p>
          </div>
          <div class="flex flex-col-reverse gap-2 md:flex-row md:justify-end">
            <button
              type="button"
              class="btn focus-visible-ring"
              phx-click="back"
              data-role="confirm-cancel"
            >
              Cancel
            </button>
            <button
              type="button"
              class="btn btn-primary focus-visible-ring"
              phx-click="confirm_save"
              phx-value-destination={@recipient}
              data-role="confirm-send"
            >
              {if @off?, do: "Turn off", else: "Send to #{@recipient}"}
            </button>
          </div>
        </div>

        <div
          :if={@confirm == :clear}
          class="space-y-4 overflow-y-auto px-4 py-4"
          data-role="model-confirm-clear"
        >
          <p class="text-base font-medium text-base-content">
            Use the server default for {@entry.label}?
          </p>
          <div
            class="rounded-box border border-info bg-base-200 px-3 py-2 text-sm text-base-content"
            data-role="destination-panel"
          >
            <p class="mb-1 text-xs font-semibold uppercase tracking-wide text-info">
              Data destination
            </p>
            <p data-role="server-default-destination">{server_default_text(@entry)}</p>
            <p
              :for={notice <- @entry.server_default[:experiment_notices] || []}
              class="mt-1"
              data-role="server-default-experiment"
            >
              {notice}
            </p>
          </div>
          <div class="flex flex-col-reverse gap-2 md:flex-row md:justify-end">
            <button type="button" class="btn focus-visible-ring" phx-click="back">Cancel</button>
            <button
              type="button"
              class="btn btn-primary focus-visible-ring"
              phx-click="confirm_clear"
              data-role="confirm-clear"
            >
              Use server default
            </button>
          </div>
        </div>

        <form
          :if={@confirm == nil}
          id="model-edit-form"
          phx-change="change"
          phx-submit="save"
          class="flex min-h-0 flex-col"
          autocomplete="off"
        >
          <div class="space-y-4 overflow-y-auto px-4 py-4">
            <p class="text-xs text-subtle">Fields marked * are required.</p>

            <.input
              type="select"
              id="model-provider"
              name="model[provider]"
              label="Provider"
              value={@provider}
              options={provider_options(@entry)}
              errors={List.wrap(@errors[:provider])}
              class="w-full select rounded-field focus-visible-ring"
              data-role="model-provider"
            />

            <div :if={!@off?}>
              <.input
                type="text"
                id="model-model"
                name="model[model]"
                label="Model ID"
                value={@params["model"]}
                required={@compat?}
                placeholder={@default_hint}
                errors={List.wrap(@errors[:model])}
                class="w-full input rounded-field font-mono focus-visible-ring"
                data-role="model-model"
              />
              <p
                :if={!@compat? && @default_hint}
                class="mt-1 text-xs text-subtle"
                data-role="model-default-hint"
              >
                Leave blank to use {@default_hint}.
              </p>
              <p
                :if={!@compat? && !@default_hint}
                class="mt-1 text-xs text-subtle"
                data-role="model-default-hint"
              >
                Leave blank to use the provider's default model.
              </p>
            </div>

            <.input
              :if={@compat?}
              type="text"
              id="model-base-url"
              name="model[base_url]"
              label="Endpoint"
              value={@params["base_url"]}
              required
              placeholder="http://host:port/v1"
              errors={List.wrap(@errors[:base_url])}
              class="w-full input rounded-field font-mono focus-visible-ring"
              data-role="model-base-url"
            />

            <div :if={!@off?}>
              <.input
                type="select"
                id="model-credential"
                name="model[credential_id]"
                label="Key"
                value={@params["credential_id"]}
                prompt={if @compat?, do: "None", else: "Choose a key"}
                options={key_options(@keys)}
                required={!@compat?}
                errors={List.wrap(@errors[:credential_id])}
                class="w-full select rounded-field focus-visible-ring"
                data-role="model-credential"
              />
              <.link
                navigate={~p"/admin/vault"}
                class="mt-1 inline-block text-xs text-base-content underline focus-visible-ring"
                data-role="model-add-key"
              >
                Add a key in Vault
              </.link>
            </div>

            <div :if={!@off?} class="space-y-2">
              <div class="flex flex-wrap items-center gap-3">
                <button
                  type="button"
                  class="btn btn-sm rounded-selector focus-visible-ring"
                  phx-click="test"
                  disabled={@test && @test.state == :running}
                  data-role="model-test"
                >
                  {if @compat?, do: "Test endpoint", else: "Test"}
                </button>
                <span :if={@test && @test.state == :running} class="text-xs text-subtle">
                  Testing…
                </span>
              </div>
              <p :if={@test_disclosure} class="text-xs text-subtle" data-role="model-test-disclosure">
                {@test_disclosure}
              </p>
              <p
                :if={@test && @test.state in [:passed, :failed]}
                class={[
                  "text-sm",
                  @test.state == :failed && "text-error",
                  @test.state == :passed && "text-base-content"
                ]}
                role="status"
                data-role="model-test-result"
                data-state={@test.state}
              >
                {@test.text}
              </p>
            </div>

            <div
              class="rounded-box border border-info bg-base-200 px-3 py-2 text-sm text-base-content"
              data-role="destination-panel"
            >
              <p class="mb-1 text-xs font-semibold uppercase tracking-wide text-info">
                Data destination
              </p>
              <p :if={@disclosure} data-role="destination-text">{@disclosure}</p>
              <p :if={!@disclosure} data-role="destination-text">
                Enter the endpoint to see where {@entry.data_sent} would be sent.
              </p>
              <p :if={@intent_note && !@off?} class="mt-1" data-role="destination-intent-note">
                {@intent_note}
              </p>
            </div>

            <p :if={@save_error} class="text-sm text-error" role="alert" data-role="model-save-error">
              {@save_error}
            </p>

            <button
              :if={@entry.source == :settings}
              type="button"
              class="btn btn-ghost btn-sm focus-visible-ring"
              phx-click="use_default"
              data-role="model-use-default"
            >
              Use server default
            </button>
          </div>

          <div class="flex flex-col-reverse gap-2 border-t border-edge px-4 py-3 md:flex-row md:justify-end">
            <button
              type="button"
              class="btn focus-visible-ring"
              phx-click="close"
              data-role="model-cancel"
            >
              Cancel
            </button>
            <button
              type="submit"
              class="btn btn-primary focus-visible-ring"
              disabled={!@save_ready?}
              data-role="model-save"
            >
              Save changes
            </button>
          </div>
        </form>
      </.focus_wrap>
    </div>
    """
  end
end
