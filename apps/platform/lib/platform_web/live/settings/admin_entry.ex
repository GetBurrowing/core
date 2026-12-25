defmodule PlatformWeb.SettingsLive.AdminEntry do
  @moduledoc """
  Settings → Admin: the row and its sheet (moved out of
  `PlatformWeb.SettingsLive` in task 01a2522a stage 4, so the page's surface
  budget holds).

  What the row is depends on HOW MANY admin pages the person may open
  (`PlatformWeb.SettingsLive.visible_admin_rows/1`), not on whether the
  person is an admin:

    * none: no row.
    * exactly one: the row carries that page's own name and opens it
      directly. A member who may read experiments sees "Experiments", not
      an "Admin" heading with one line behind it.
    * two or more: "Admin", which opens the sheet listing them.

  Experiments is the one row whose page is not an admin page: a member
  holding experiments.read may read it (writes stay admin-gated inside the
  LiveView). It has no navigation row of its own, so this row is its way in,
  and like every row it is shown by the page's own gate
  (`ModuleGate.mounts?/2` in `visible_admin_rows/1`), not by an admin check:
  hiding it from such a member would make a page they may read unreachable.
  """
  use Phoenix.Component

  import PlatformWeb.Components.Sheet

  attr :rows, :list, required: true
  attr :summary, :string, default: ""
  attr :class, :string, required: true
  attr :value_class, :string, required: true

  def row(%{rows: [only]} = assigns) do
    assigns = assign(assigns, :only, only)

    ~H"""
    <.link
      navigate={@only.path}
      data-role="settings-admin-page"
      data-path={@only.path}
      class={[@class, Map.get(@only, :desktop_only, false) && "max-lg:hidden"]}
    >
      <span class="min-w-0 truncate">{@only.label}</span>
      <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
    </.link>
    """
  end

  def row(assigns) do
    ~H"""
    <button
      :if={@rows != []}
      type="button"
      phx-click="open_admin_sheet"
      data-role="settings-admin"
      class={@class}
    >
      <span class="shrink-0">Admin</span>
      <span class="flex min-w-0 items-center gap-1">
        <span class={@value_class}>{@summary}</span>
        <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
      </span>
    </button>
    """
  end

  attr :rows, :list, required: true
  attr :open, :boolean, default: false
  attr :row_class, :string, required: true
  attr :title_class, :string, required: true

  def panel(assigns) do
    ~H"""
    <.sheet
      id="settings-admin-sheet"
      open={@open}
      placement={:bottom}
      on_close="close_settings_sheet"
      swipe_dismiss
      handle_close
    >
      <:title>Admin</:title>
      <p class={@title_class} aria-hidden="true">Admin</p>
      <nav aria-label="Admin pages">
        <.link
          :for={row <- @rows}
          navigate={row.path}
          data-role="settings-admin-row"
          data-path={row.path}
          class={[@row_class, Map.get(row, :desktop_only, false) && "max-lg:hidden"]}
        >
          <span class="min-w-0 truncate">{row.label}</span>
          <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
        </.link>
      </nav>
    </.sheet>
    """
  end
end
