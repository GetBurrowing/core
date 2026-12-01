defmodule PlatformWeb.AdminMeetingCohostLive do
  @moduledoc """
  `/admin/meeting-cohost`: the install's meeting cohost profile (task
  01a22de1 stage 3). A root admin sets, edits or removes the single
  `Platform.Meetings.CohostProfiles` row stage 2 added. With no row the
  meeting offers no cohost at all, so this page is the only place the gate
  is visible.

  ## Admin panel, not org settings

  The profile is install-wide, for the reason `PlatformWeb.AdminBrandingLive`
  gives: an org in Burrow is a CLIENT, not a deployment. Core has no
  "Install settings › Meetings" section, so the admin panel is where it
  lives.

  ## Authorization, twice

  The route is in the `:admin` live_session, whose
  `PlatformWeb.LiveAuth.on_mount(:ensure_admin, ...)` redirects a non-admin
  mount. AND every write goes through `CohostProfiles.put/2` or
  `CohostProfiles.remove/1`, which re-check `Platform.Tenancy.root_admin?/1`
  on the actor threaded in from `@current_user_record`. Neither check is
  load-bearing alone.

  ## The preview is a picture, not a control

  The "In meetings" box shows the exact button participants will see,
  updated on every `phx-change`, with the meeting button's classes from
  `button_class/0`. It is `aria-hidden`, `inert`, takes no pointer events
  and carries no `phx-click`, so it cannot be focused or pressed. A
  visually hidden line beside it reads "Participants will see: <Name>
  cohost" for screen readers.

  ## Remove asks once

  "Remove cohost" opens an inline confirmation; only its "Remove" deletes.
  The confirmation names the consequence: the cohost disappears from every
  meeting on this install.
  """

  use PlatformWeb, :live_view

  alias Platform.Meetings.CohostProfiles
  alias Platform.Meetings.CohostProfiles.Profile

  # The meeting button's classes in its "off" state. The meeting template
  # (meeting_live.html.heex, `data-role="show-cohost-mode"`) builds the same
  # list; a test compares the rendered class attributes of both.
  @button_class "btn btn-sm h-auto min-h-7 py-1 btn-outline"

  @doc "The classes the preview button carries: the meeting button's, off."
  @spec button_class() :: String.t()
  def button_class, do: @button_class

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: CohostProfiles.subscribe()

    profile = CohostProfiles.get()

    {:ok,
     socket
     |> assign(:page_title, "Cohost")
     |> assign(:name_max, Profile.name_max())
     |> assign(:profile, profile)
     |> assign(:editing?, false)
     |> assign(:confirm_remove?, false)
     |> assign_form(CohostProfiles.change(profile))}
  end

  @impl true
  def handle_event("start_setup", _params, socket) do
    {:noreply, socket |> assign(:editing?, true) |> assign_form(CohostProfiles.change(nil))}
  end

  def handle_event("validate", %{"profile" => params}, socket) do
    changeset =
      socket.assigns.profile
      |> CohostProfiles.change(to_attrs(params))
      |> Map.put(:action, :validate)

    {:noreply, assign_form(socket, changeset)}
  end

  def handle_event("save", %{"profile" => params}, socket) do
    case CohostProfiles.put(socket.assigns[:current_user_record], to_attrs(params)) do
      {:ok, profile} ->
        {:noreply,
         socket
         |> assign(:profile, profile)
         |> assign(:editing?, false)
         |> assign(:confirm_remove?, false)
         |> assign_form(CohostProfiles.change(profile))
         |> put_flash(:info, "Cohost saved.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_form(socket, Map.put(changeset, :action, :insert))}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Only an install admin can change the cohost.")}
    end
  end

  def handle_event("ask_remove", _params, socket) do
    {:noreply, assign(socket, :confirm_remove?, true)}
  end

  def handle_event("cancel_remove", _params, socket) do
    {:noreply, assign(socket, :confirm_remove?, false)}
  end

  def handle_event("confirm_remove", _params, socket) do
    case CohostProfiles.remove(socket.assigns[:current_user_record]) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:profile, nil)
         |> assign(:editing?, false)
         |> assign(:confirm_remove?, false)
         |> assign_form(CohostProfiles.change(nil))
         |> put_flash(:info, "Cohost removed.")}

      {:error, :unauthorized} ->
        {:noreply,
         socket
         |> assign(:confirm_remove?, false)
         |> put_flash(:error, "Only an install admin can change the cohost.")}
    end
  end

  # Another admin (or the boot import) changed the profile. Take the saved
  # row for the Remove control and the empty state; leave a form being typed
  # into alone.
  @impl true
  def handle_info({:cohost_profile_changed, profile}, socket) do
    socket = assign(socket, :profile, profile)

    socket =
      if socket.assigns.form.source.action == nil,
        do: assign_form(socket, CohostProfiles.change(profile)),
        else: socket

    {:noreply, socket}
  end

  # A stray message (a shell broadcast, a late reply) must not crash an
  # admin page.
  def handle_info(_msg, socket), do: {:noreply, socket}

  # Only the three profile fields are read from params.
  @doc false
  def to_attrs(params) do
    Map.take(params, ["name", "persona", "briefing"])
  end

  defp assign_form(socket, %Ecto.Changeset{} = changeset) do
    socket
    |> assign(:form, to_form(changeset, as: :profile))
    |> assign(:preview_name, preview_name(changeset))
  end

  # What the preview shows: the name as typed, trimmed. Blank means the
  # preview asks for a name instead of showing a button with no label.
  defp preview_name(changeset) do
    case Ecto.Changeset.get_field(changeset, :name) do
      name when is_binary(name) -> String.trim(name)
      _ -> ""
    end
  end

  @doc false
  def show_form?(assigns), do: assigns.profile != nil or assigns.editing?

  @doc false
  def field_errors(field) do
    if Phoenix.Component.used_input?(field) or field.form.source.action == :insert,
      do: Enum.map(field.errors, &translate_error/1),
      else: []
  end

  attr(:field, Phoenix.HTML.FormField, required: true)

  # The mark carries the error hue; the words stay base-content.
  defp field_error_list(assigns) do
    assigns = assign(assigns, :messages, field_errors(assigns.field))

    ~H"""
    <div id={"#{@field.id}-errors"} aria-live="polite">
      <p
        :for={msg <- @messages}
        class="mt-1 flex items-start gap-1.5 text-sm text-base-content"
        data-role="cohost-field-error"
      >
        <span class="hero-exclamation-circle mt-0.5 size-4 shrink-0 text-error" aria-hidden="true" />
        {msg}
      </p>
    </div>
    """
  end
end
