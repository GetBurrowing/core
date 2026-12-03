defmodule PlatformWeb.AdminReportsLive do
  @moduledoc """
  `/admin/reports`: the messages people reported (task 01a1934d stage 3, App
  Store guideline 1.2). Each report names the message (with a link to it in
  its space), the person who sent it, who reported it and why. The admin can
  delete the message, remove the person from the space, remove them from the
  install, or dismiss the report (`Platform.Chat.Moderation.resolve_report/3`).
  Each admin also got a `content_report` Inbox row and push linking here.

  ## Authorization, twice

  The route is in the `:admin` live_session (`LiveAuth :ensure_admin`), AND
  `resolve_report/3` re-checks that `@current_user_record` is an install
  admin.
  """

  use PlatformWeb, :live_view

  alias Platform.Chat.Moderation

  @actions %{
    "delete_message" => "Message deleted.",
    "remove_from_space" => "Removed from the space.",
    "remove_from_install" => "Removed from this install.",
    "dismiss" => "Report dismissed."
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Reports")
     |> assign(:status, "open")
     |> load()}
  end

  @impl true
  def handle_params(%{"status" => "resolved"}, _uri, socket),
    do: {:noreply, socket |> assign(:status, "resolved") |> load()}

  def handle_params(_params, _uri, socket),
    do: {:noreply, socket |> assign(:status, "open") |> load()}

  @impl true
  def handle_event("resolve", %{"id" => id, "action" => action}, socket)
      when is_map_key(@actions, action) do
    case Moderation.resolve_report(socket.assigns[:current_user_record], id, action) do
      {:ok, _report} ->
        {:noreply, socket |> put_flash(:info, Map.fetch!(@actions, action)) |> load()}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, error_copy(reason)) |> load()}
    end
  end

  def handle_event("resolve", _params, socket), do: {:noreply, socket}

  defp error_copy(:unauthorized), do: "Only an install admin can act on reports."
  defp error_copy(:already_resolved), do: "Another admin already handled this report."
  defp error_copy(:self), do: "You can't remove yourself."
  defp error_copy(:not_a_person), do: "An agent can't be removed from the install."
  defp error_copy(_), do: "Couldn't do that. Nothing was changed."

  defp load(socket), do: assign(socket, :reports, Moderation.list_reports(socket.assigns.status))

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-full min-h-0 flex-col">
      <.breadcrumb segments={[
        %{label: "Admin", navigate: ~p"/admin"},
        %{label: "Reports", navigate: nil}
      ]} />
      <div class="flex items-center justify-between border-b border-edge px-4 py-3">
        <h1 class="text-sm font-semibold uppercase tracking-widest text-base-content">
          Admin · Reports
        </h1>
      </div>

      <div class="flex-1 min-h-0 overflow-y-auto p-4 clears-tab-bar">
        <div class="mx-auto max-w-2xl space-y-4">
          <p class="text-sm text-subtle">
            Messages people on this install reported. The person who reported a message no longer
            sees it.
          </p>

          <nav class="flex gap-2" aria-label="Report status">
            <.link
              patch={~p"/admin/reports"}
              data-role="admin-reports-open-tab"
              aria-current={if @status == "open", do: "page"}
              class={[
                "inline-flex min-h-11 items-center rounded-full border border-edge px-4 text-sm",
                if(@status == "open", do: "bg-base-300 text-base-content", else: "text-subtle")
              ]}
            >
              Open
            </.link>
            <.link
              patch={~p"/admin/reports?status=resolved"}
              data-role="admin-reports-resolved-tab"
              aria-current={if @status == "resolved", do: "page"}
              class={[
                "inline-flex min-h-11 items-center rounded-full border border-edge px-4 text-sm",
                if(@status == "resolved", do: "bg-base-300 text-base-content", else: "text-subtle")
              ]}
            >
              Resolved
            </.link>
          </nav>

          <p
            :if={@reports == []}
            data-role="admin-reports-empty"
            class="rounded-xl border border-edge bg-base-100 p-4 text-sm text-subtle"
          >
            {if @status == "open", do: "No open reports.", else: "No resolved reports."}
          </p>

          <article
            :for={row <- @reports}
            id={"report-#{row.report.id}"}
            data-role="admin-report"
            class="space-y-3 rounded-xl border border-edge bg-base-100 p-4"
          >
            <div class="flex flex-wrap items-baseline justify-between gap-2">
              <p class="text-sm font-semibold text-base-content" data-role="admin-report-reason">
                {Moderation.reason_label(row.report.reason)}
              </p>
              <p class="text-xs text-subtle">
                {Calendar.strftime(row.report.inserted_at, "%Y-%m-%d %H:%M UTC")}
              </p>
            </div>
            <p class="text-sm text-base-content" data-role="admin-report-people">
              {row.reporter_name} reported a message from {reported_label(row)}.
            </p>
            <blockquote
              data-role="admin-report-excerpt"
              class="whitespace-pre-wrap break-words rounded-box border border-edge bg-base-200 px-3 py-2 text-sm text-base-content"
            >
              {row.report.message_excerpt}
            </blockquote>
            <p :if={row.report.note} class="text-sm text-base-content" data-role="admin-report-note">
              Note: {row.report.note}
            </p>
            <.link
              :if={row.message_url}
              navigate={row.message_url}
              data-role="admin-report-message-link"
              class="inline-flex min-h-11 items-center gap-1 text-sm text-base-content underline"
            >
              <span class="hero-arrow-top-right-on-square size-4" aria-hidden="true"></span>
              Open the message
            </.link>
            <p
              :if={row.report.status == "resolved"}
              class="text-sm text-subtle"
              data-role="admin-report-resolution"
            >
              {resolution_copy(row.report.resolution)}
            </p>
            <div :if={row.report.status == "open"} class="flex flex-wrap gap-2">
              <button
                type="button"
                phx-click="resolve"
                phx-value-id={row.report.id}
                phx-value-action="delete_message"
                data-confirm="Delete this message for everyone?"
                data-role="admin-report-delete-message"
                class="btn btn-sm min-h-11"
              >
                Delete message
              </button>
              <button
                type="button"
                phx-click="resolve"
                phx-value-id={row.report.id}
                phx-value-action="remove_from_space"
                data-confirm={"Remove #{row.reported_name} from this space?"}
                data-role="admin-report-remove-from-space"
                class="btn btn-sm min-h-11"
              >
                Remove from space
              </button>
              <button
                :if={row.reported_kind == :user}
                type="button"
                phx-click="resolve"
                phx-value-id={row.report.id}
                phx-value-action="remove_from_install"
                data-confirm={"Remove #{row.reported_name} from this install? They are signed out and can't sign in again until an admin restores them."}
                data-role="admin-report-remove-from-install"
                class="btn btn-sm btn-error min-h-11"
              >
                Remove from install
              </button>
              <button
                type="button"
                phx-click="resolve"
                phx-value-id={row.report.id}
                phx-value-action="dismiss"
                data-role="admin-report-dismiss"
                class="btn btn-sm btn-ghost min-h-11"
              >
                Dismiss
              </button>
            </div>
          </article>
        </div>
      </div>
    </div>
    """
  end

  defp reported_label(%{reported_kind: :agent, reported_name: name}), do: "#{name} (agent)"
  defp reported_label(%{reported_name: name}), do: name

  defp resolution_copy("message_deleted"), do: "Resolved: message deleted."
  defp resolution_copy("removed_from_space"), do: "Resolved: removed from the space."
  defp resolution_copy("removed_from_install"), do: "Resolved: removed from this install."
  defp resolution_copy(_), do: "Resolved: dismissed."

  # A stray message (a shell broadcast, a late reply) must not crash an
  # admin page.
  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
