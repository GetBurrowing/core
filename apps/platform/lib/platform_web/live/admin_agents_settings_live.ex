defmodule PlatformWeb.AdminAgentsSettingsLive do
  @moduledoc """
  `/admin/agents-settings`: who on this install may add agents. Edits the
  `Platform.Agents.AddPolicy` singleton (`install_agent_settings`). Mirrors
  `PlatformWeb.AdminLinkUnfurlsLive`.

  Two named radios, not a switch, so the restricting direction is never in
  doubt, and one constant line under them that never changes with the
  selection. A choice saves on change; there is no confirmation, because
  choosing the other option is the undo. A failed save re-reads the saved
  value and puts the selection back to it, with a line saying what still
  holds.

  ## Authorization, twice

  The route is in the `:admin` live_session (`LiveAuth :ensure_admin`), AND
  `AddPolicy.update/2` re-checks `Platform.Access.authorize_install/1` on the
  actor threaded in from `@current_user_record`.
  """

  use PlatformWeb, :live_view

  alias Platform.Agents.AddPolicy

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Who can add agents")
     |> assign(:status, nil)
     |> assign_value(AddPolicy.get())}
  end

  @impl true
  def handle_event("save", %{"agents" => %{"who_can_add" => who}}, socket) do
    case AddPolicy.update(socket.assigns[:current_user_record], %{who_can_add: who}) do
      {:ok, settings} ->
        {:noreply, socket |> assign(:status, nil) |> assign_value(settings.who_can_add)}

      {:error, _reason} ->
        saved = AddPolicy.get()

        {:noreply,
         socket
         |> assign(:status, failure_line(saved))
         |> assign_value(saved)}
    end
  end

  def handle_event("save", _params, socket), do: {:noreply, socket}

  defp assign_value(socket, who) do
    socket
    |> assign(:who_can_add, who)
    |> assign(:form, to_form(%{"who_can_add" => who}, as: :agents))
  end

  defp failure_line("admins"), do: "Couldn't save. Adding agents is still limited to admins."
  defp failure_line(_), do: "Couldn't save. Members can still add their own agents."

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-full min-h-0 flex-col">
      <.breadcrumb segments={[
        %{label: "Admin", navigate: ~p"/admin"},
        %{label: "Agents", navigate: nil}
      ]} />
      <div class="flex items-center justify-between border-b border-edge px-4 py-3">
        <h1 class="text-sm font-semibold uppercase tracking-widest text-base-content">
          Admin · Agents
        </h1>
      </div>

      <div class="flex-1 min-h-0 overflow-y-auto p-4 clears-tab-bar">
        <div class="mx-auto max-w-2xl space-y-4">
          <.form
            for={@form}
            id="admin-agents-settings-form"
            phx-change="save"
            phx-submit="save"
            class="rounded-xl border border-edge bg-base-100 p-4"
          >
            <fieldset class="space-y-3">
              <legend class="text-sm font-medium text-base-content">Who can add agents</legend>

              <label class="flex cursor-pointer items-start gap-3">
                <input
                  type="radio"
                  id="who-can-add-everyone"
                  name={@form[:who_can_add].name}
                  value="everyone"
                  checked={@who_can_add == "everyone"}
                  class="radio radio-primary radio-sm mt-0.5"
                  aria-describedby="who-can-add-everyone-help who-can-add-constant"
                  data-role="who-can-add-everyone"
                />
                <span class="min-w-0">
                  <span class="block text-sm font-medium text-base-content">All members</span>
                  <span id="who-can-add-everyone-help" class="block text-sm text-base-content">
                    Members can add agents of their own.
                  </span>
                </span>
              </label>

              <label class="flex cursor-pointer items-start gap-3">
                <input
                  type="radio"
                  id="who-can-add-admins"
                  name={@form[:who_can_add].name}
                  value="admins"
                  checked={@who_can_add == "admins"}
                  class="radio radio-primary radio-sm mt-0.5"
                  aria-describedby="who-can-add-admins-help who-can-add-constant"
                  data-role="who-can-add-admins"
                />
                <span class="min-w-0">
                  <span class="block text-sm font-medium text-base-content">Admins only</span>
                  <span id="who-can-add-admins-help" class="block text-sm text-base-content">
                    Members can't add agents. Admins still can.
                  </span>
                </span>
              </label>

              <p id="who-can-add-constant" class="pt-2 text-sm text-base-content">
                Agents already added keep working, whichever you choose.
              </p>
            </fieldset>

            <div
              id="who-can-add-status"
              role="status"
              class="mt-3 flex items-start gap-2 text-sm text-base-content"
            >
              <span
                :if={@status}
                class="hero-exclamation-circle h-4 w-4 shrink-0 text-error"
                aria-hidden="true"
              /><span :if={@status} data-role="who-can-add-failure">{@status}</span>
            </div>
          </.form>
        </div>
      </div>
    </div>
    """
  end

  # A stray message (a shell broadcast, a late reply) must not crash an
  # admin page.
  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
