defmodule PlatformWeb.CalendarLive.Components do
  @moduledoc """
  Calendar v4 function components (task 01a18d9f stage 1). The spec is
  prototype `01a178d2-1759-7000-9308-91156fa39e67` version 4; each
  component cites the `app.js` / `index.html` rule it renders.

  Colours are main's semantic slots only (ground `base-200`, surface
  `base-100`, raised `base-300`, edge `border-edge`, muted `text-subtle`,
  accent `primary`). The chip kinds, grid lines, now line and today tint live
  in the `/* calendar v4 */` block of `app.css`.

  The desktop parts (`list_pane/1`, the desktop `cal_header/1`, `week_grid/1`)
  show at `lg`; below it the page is `PlatformWeb.CalendarLive.Mobile` (the
  agenda, Day view and week strip) and `section_tabs/1` on the settings page. The prototype switches at 899px; main's shell
  switches at Tailwind `lg` (1024px, `icon_rail.ex` `bottom-nav lg:hidden`).
  """
  use Phoenix.Component
  use PlatformWeb, :verified_routes
  alias Phoenix.LiveView.JS

  import PlatformWeb.CoreComponents, only: [icon: 1]

  import PlatformWeb.Components.Meetings.InviteControl,
    only: [invite_list: 1, invite_control: 1]

  import PlatformWeb.Components.Meetings.CancelMeeting,
    only: [cancel_meeting: 1, cancelled_chip: 1]

  import PlatformWeb.Components.Meetings.EditMeeting,
    only: [edit_button: 1, invitees: 1, summary: 1, was: 1]

  import PlatformWeb.Components.Meetings.DeleteMeeting, only: [delete_meeting: 1]
  import PlatformWeb.Components.Meetings.MoveMeeting, only: [project_row: 1]

  alias PlatformWeb.CalendarLive, as: Cal
  alias PlatformWeb.CalendarLive.Editor

  @primary_btn "inline-flex h-8 items-center gap-1.5 whitespace-nowrap rounded-full bg-primary px-3 text-xs font-semibold text-primary-content hover:brightness-110"
  @ghost_btn "inline-flex h-8 items-center gap-1.5 whitespace-nowrap rounded-full border border-subtle px-3 text-xs text-base-content hover:bg-base-300"
  @icon_btn "inline-flex size-[34px] shrink-0 items-center justify-center rounded-full text-subtle hover:bg-base-300 hover:text-base-content"

  def primary_btn, do: @primary_btn
  def ghost_btn, do: @ghost_btn
  def icon_btn, do: @icon_btn

  # ── Meet now ───────────────────────────────────────────────────────────

  # Above this many projects the list gets a filter field (canvas 01a23c30,
  # state 2).
  @meet_now_filter_above 8

  attr(:id, :string, required: true)
  attr(:variant, :atom, default: :ghost, values: [:ghost, :pane, :sheet])
  attr(:projects, :list, default: [])
  attr(:default_project_id, :string, default: nil)
  attr(:filter, :string, default: "")

  @doc """
  Meet now: one press starts an instant room in the viewer's default project
  and takes them into it (`CalendarLive`'s `meet_now`). Drawn beside each
  New event control, as the secondary action.

  `projects` is the viewer's own projects and `default_project_id` the one a
  plain press lands in; the button's `title` and `aria-label` name it. With
  two or more projects the button is split and names the default on its
  face (`Meet now · <project>`, the name truncating first): a caret opens
  the list of projects ("Meet now in", the default first and marked), and
  choosing one starts the room there (`meet_now` with `project_id`). Above
  #{@meet_now_filter_above} projects the list has a filter field
  (`meet_now_filter`). With one project, or none, it is the plain button.

  While a press is in flight the pressed half reads `Starting in
  <project>…` (the project actually used) in the same box, so the button
  never changes width: every label sits in one grid cell and the starting
  ones take no width of their own. The group is `aria-busy`, both halves
  `aria-disabled` and pointer-inert, and `Starting a room in <project>` is
  announced once. The page's failure line (`meet_now_failure/1`) clears
  those attributes when it mounts; a success navigates away.

  `:pane` is the same pill stretched across the desktop list pane's row,
  its list opening from the left edge so the pane does not clip it.
  `:ghost` is the desktop pill, its list a popover under the button (the
  split and menu of `MeetingBarLive`'s Leave control). `:sheet` is the phone
  New sheet's row: `Meet now` over `In <project>`, with a visible `Change`
  sibling; the sheet scrolls and would clip a popover, so its list opens
  in the flow under the row and focus moves to its heading.

  Escape on the caret or anywhere in the list closes it and returns focus to
  the caret (or Change): LiveView matches `phx-keydown` on the focused
  element only, so each focusable part carries it.
  Click-away is bound on the whole control, not the list, so a second press
  on the caret closes the list instead of closing and reopening it.
  """
  def meet_now_button(assigns) do
    projects = assigns.projects
    default = Enum.find(projects, &(&1.id == assigns.default_project_id))
    split? = match?([_, _ | _], projects)
    filter? = length(projects) > @meet_now_filter_above
    id = assigns.id

    assigns =
      assigns
      |> assign(:default, default)
      |> assign(:label, if(default, do: "Meet now in #{default.name}", else: "Meet now"))
      |> assign(:split?, split?)
      |> assign(:filter?, filter?)
      |> assign(:listed, meet_now_listed(projects, default, filter? && assigns.filter))
      |> assign(:starting, if(split?, do: projects, else: List.wrap(default)))
      |> assign(:group_id, id <> "-group")
      |> assign(:popover_id, id <> "-popover")
      |> assign(:menu_id, id <> "-menu")
      |> assign(:heading_id, id <> "-heading")
      |> assign(:caret_id, id <> "-caret")

    ~H"""
    <span
      id={@group_id}
      role={@split? && "group"}
      aria-label={@split? && "Meet now"}
      data-role={if @split?, do: "calendar-meet-now-split", else: "calendar-meet-now-group"}
      data-meet-now-group
      phx-click-away={@split? && meet_now_menu_close(@popover_id, @caret_id)}
      class={[
        meet_now_class(@variant, if(@split?, do: :wrap, else: :alone_wrap)),
        "[&.phx-click-loading]:pointer-events-none"
      ]}
    >
      <button
        id={@id}
        type="button"
        phx-click={meet_now_start(@id, @default && @default.id, nil)}
        data-role="calendar-meet-now"
        data-meet-now-half
        title={@label}
        aria-label={@label}
        class={meet_now_class(@variant, if(@split?, do: :main, else: :alone))}
      >
        <.icon name="hero-video-camera" class="size-3.5 shrink-0" />
        <span class="grid min-w-0 text-left">
          <span
            :if={@variant != :sheet}
            class="col-start-1 row-start-1 flex min-w-0 items-baseline gap-1 phx-click-loading:invisible"
          >
            <span class="shrink-0">Meet now</span>
            <span
              :if={@split? && @default}
              data-role="calendar-meet-now-project"
              class="min-w-0 max-w-[18ch] truncate font-normal text-secondary"
            >
              · {@default.name}
            </span>
          </span>
          <span
            :if={@variant == :sheet}
            class="col-start-1 row-start-1 flex min-w-0 flex-col phx-click-loading:invisible"
          >
            <span class="truncate">Meet now</span>
            <span
              :if={@split? && @default}
              data-role="calendar-meet-now-project"
              class="truncate text-xs font-normal text-secondary"
            >
              In {@default.name}
            </span>
          </span>
          <span
            :for={project <- @starting}
            id={meet_now_starting_id(@id, project.id)}
            data-role="calendar-meet-now-starting"
            data-project-id={project.id}
            aria-hidden="true"
            class="invisible col-start-1 row-start-1 w-0 min-w-full self-center truncate [&.phx-click-loading]:visible"
          >
            Starting in {project.name}…
          </span>
        </span>
      </button>
      <span class="sr-only" role="status">
        <span
          :for={project <- @starting}
          id={meet_now_announce_id(@id, project.id)}
          class="hidden [&.phx-click-loading]:inline"
        >
          Starting a room in {project.name}
        </span>
      </span>
      <button
        :if={@split?}
        id={@caret_id}
        type="button"
        data-role="calendar-meet-now-caret"
        data-meet-now-half
        aria-label={meet_now_caret_label(@variant)}
        title={meet_now_caret_label(@variant)}
        aria-haspopup={if @filter?, do: "dialog", else: "menu"}
        aria-expanded="false"
        aria-controls={if @filter?, do: @popover_id, else: @menu_id}
        phx-keydown={meet_now_menu_close(@popover_id, @caret_id)}
        phx-key="Escape"
        phx-click={meet_now_menu_toggle(@variant, @filter?, @id)}
        class={meet_now_class(@variant, :caret)}
      >
        <span :if={@variant == :sheet}>Change</span>
        <.icon :if={@variant != :sheet} name="hero-chevron-down" class="size-3.5" />
      </button>
      <span
        :if={@split?}
        id={@popover_id}
        role={@filter? && "dialog"}
        aria-labelledby={@filter? && @heading_id}
        data-role="calendar-meet-now-popover"
        class={meet_now_class(@variant, :menu)}
      >
        <span
          id={@heading_id}
          tabindex="-1"
          phx-keydown={meet_now_menu_close(@popover_id, @caret_id)}
          phx-key="Escape"
          data-role="calendar-meet-now-heading"
          class="block px-3 pb-1 pt-2 text-xs font-semibold text-secondary focus:outline-none"
        >
          Meet now in
        </span>
        <form
          :if={@filter?}
          id={@id <> "-filter"}
          phx-change="meet_now_filter"
          phx-submit="meet_now_filter"
          class="px-1 pb-1"
        >
          <input
            id={@id <> "-filter-input"}
            type="search"
            name="q"
            value={@filter}
            placeholder="Filter projects"
            aria-label="Filter projects"
            aria-controls={@menu_id}
            autocomplete="off"
            phx-debounce="150"
            phx-keydown={meet_now_menu_close(@popover_id, @caret_id)}
            phx-key="Escape"
            data-role="calendar-meet-now-filter"
            class="h-9 w-full rounded-[var(--radius-field)] border border-edge bg-base-100 px-2.5 text-sm text-base-content focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus-ring"
          />
        </form>
        <span
          id={@menu_id}
          role="menu"
          aria-labelledby={@heading_id}
          data-role="calendar-meet-now-menu"
          class="block"
        >
          <button
            :for={project <- @listed}
            type="button"
            role="menuitem"
            phx-keydown={meet_now_menu_close(@popover_id, @caret_id)}
            phx-key="Escape"
            data-project-id={project.id}
            data-default={to_string(project.id == @default_project_id)}
            aria-current={project.id == @default_project_id && "true"}
            aria-label={meet_now_item_label(project, @default_project_id)}
            phx-click={
              meet_now_menu_close(@popover_id, @caret_id, false)
              |> meet_now_start(@id, project.id, project.id)
            }
            class={meet_now_class(@variant, :item)}
          >
            <span class="min-w-0 flex-1 truncate">{project.name}</span>
            <span
              :if={project.id == @default_project_id}
              data-role="calendar-meet-now-default"
              class="shrink-0 text-xs font-normal text-secondary"
            >
              Default
            </span>
          </button>
          <span
            :if={@listed == []}
            data-role="calendar-meet-now-no-match"
            class="block px-3 py-2 text-sm text-subtle"
          >
            No project matches.
          </span>
        </span>
      </span>
    </span>
    """
  end

  # The list: the default first, then the rest in name order, narrowed by
  # the filter (case-insensitive substring) when it is shown and not empty.
  defp meet_now_listed(projects, default, filter) do
    ordered = if default, do: [default | List.delete(projects, default)], else: projects

    case filter && String.trim(filter) do
      q when is_binary(q) and q != "" ->
        q = String.downcase(q)
        Enum.filter(ordered, &String.contains?(String.downcase(&1.name), q))

      _ ->
        ordered
    end
  end

  defp meet_now_item_label(project, default_id) do
    if project.id == default_id,
      do: "Start in #{project.name}, default",
      else: "Start in #{project.name}"
  end

  defp meet_now_caret_label(:sheet), do: "Change project for Meet now"
  defp meet_now_caret_label(_ghost_or_pane), do: "Choose a project for Meet now"

  defp meet_now_starting_id(id, project_id), do: "#{id}-starting-#{project_id}"
  defp meet_now_announce_id(id, project_id), do: "#{id}-announce-#{project_id}"

  @doc """
  The JS a Meet now press runs: mark the control busy, then push `meet_now`
  (with `project_id` when one was chosen) with the group, the `Starting in
  <project>…` label and its announcement as the loading targets. `shown_id`
  is the project the label names: the default for a plain press.
  """
  def meet_now_start(js \\ %JS{}, id, shown_id, project_id) do
    group = "##{id}-group"

    loading =
      if shown_id,
        do:
          Enum.join(
            [
              group,
              "#" <> meet_now_starting_id(id, shown_id),
              "#" <> meet_now_announce_id(id, shown_id)
            ],
            ", "
          ),
        else: group

    js
    |> JS.set_attribute({"aria-busy", "true"}, to: group)
    |> JS.set_attribute({"aria-disabled", "true"}, to: "#{group} [data-meet-now-half]")
    |> JS.push("meet_now",
      value: if(project_id, do: %{project_id: project_id}, else: %{}),
      loading: loading
    )
  end

  # The caret (or Change) opens and closes the list. Opening moves focus
  # into it: the sheet's to its heading, a filtered list to the field, a
  # menu to its first item. On close the focus call finds nothing visible
  # and focus stays on the caret.
  defp meet_now_menu_toggle(variant, filter?, id) do
    js =
      JS.toggle(to: "##{id}-popover")
      |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{id}-caret")

    cond do
      variant == :sheet -> JS.focus(js, to: "##{id}-heading")
      filter? -> JS.focus(js, to: "##{id}-filter-input")
      true -> JS.focus_first(js, to: "##{id}-menu")
    end
  end

  defp meet_now_menu_close(popover_id, caret_id, refocus? \\ true) do
    js =
      JS.hide(to: "##{popover_id}")
      |> JS.set_attribute({"aria-expanded", "false"}, to: "##{caret_id}")

    if refocus?, do: JS.focus(js, to: "##{caret_id}"), else: js
  end

  attr(:id, :string, required: true)
  attr(:failure, :map, default: nil)
  attr(:class, :any, default: nil)

  @doc """
  The Meet now failure line (canvas 01a23c30, state 4): `Couldn't start a
  room in <project>.` with Try again, which retries in THAT project, never
  the default. A persistent polite status region, so the line is announced
  once when it appears; on mount focus moves to Try again and the Meet now
  controls drop their busy state. Each failure (`attempt`) is a new line.
  The close clears it, and so does a later success.
  """
  def meet_now_failure(assigns) do
    ~H"""
    <div id={@id} role="status" aria-live="polite" class={@class}>
      <div
        :if={@failure}
        id={"#{@id}-line-#{@failure.attempt}"}
        data-role="calendar-meet-now-failure"
        data-project-id={@failure.project_id}
        phx-mounted={
          JS.remove_attribute("aria-busy", to: "[data-meet-now-group]")
          |> JS.remove_attribute("aria-disabled", to: "[data-meet-now-half]")
          |> JS.focus(to: "##{@id}-retry-#{@failure.attempt}")
        }
        class="flex min-h-11 items-center gap-2 border-b border-edge bg-base-100 px-4 py-1.5 text-sm text-base-content"
      >
        <.icon name="hero-x-circle-mini" class="size-4 shrink-0 text-error" />
        <span class="min-w-0 flex-1" data-role="calendar-meet-now-failure-text">
          Couldn't start a room in {@failure.project_name}.
        </span>
        <button
          id={"#{@id}-retry-#{@failure.attempt}"}
          type="button"
          data-role="calendar-meet-now-retry"
          phx-click={JS.push("meet_now", value: %{project_id: @failure.project_id})}
          phx-disable-with={"Starting in #{@failure.project_name}…"}
          class="inline-flex min-h-11 shrink-0 items-center rounded-full px-3 text-sm font-semibold text-base-content hover:bg-base-200 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus-ring lg:min-h-8"
        >
          Try again
        </button>
        <button
          type="button"
          phx-click="meet_now_dismiss"
          aria-label="Dismiss"
          data-role="calendar-meet-now-dismiss"
          class="inline-flex size-11 shrink-0 items-center justify-center rounded-full text-subtle hover:bg-base-200 hover:text-base-content lg:size-8"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </div>
    """
  end

  @sheet_btn "inline-flex min-h-11 items-center justify-center gap-1.5 border border-subtle text-sm font-semibold hover:bg-base-200"

  @meet_now_item "flex w-full items-center gap-2 rounded-lg px-3 py-2 text-left text-[13px] font-semibold text-base-content hover:bg-base-200 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-focus-ring"

  defp meet_now_class(:ghost, :alone_wrap), do: "inline-flex min-w-0"
  defp meet_now_class(:ghost, :alone), do: [@ghost_btn, "min-w-0 overflow-hidden"]
  defp meet_now_class(:ghost, :wrap), do: "relative inline-flex min-w-0"
  defp meet_now_class(:ghost, :main), do: [@ghost_btn, "min-w-0 overflow-hidden rounded-r-none"]

  defp meet_now_class(:ghost, :caret),
    do:
      "inline-flex h-8 shrink-0 items-center rounded-r-full border border-l-0 border-subtle pl-1.5 pr-2 text-base-content hover:bg-base-300"

  defp meet_now_class(:ghost, :menu),
    do:
      "absolute right-0 top-full z-[60] mt-1.5 hidden max-h-80 w-max min-w-44 max-w-64 overflow-y-auto rounded-xl border border-edge bg-base-100 p-1 text-base-content shadow-lg"

  defp meet_now_class(:ghost, :item), do: @meet_now_item

  defp meet_now_class(:pane, :alone_wrap), do: "flex min-w-0 flex-1"
  defp meet_now_class(:pane, :alone), do: [@ghost_btn, "min-w-0 flex-1 overflow-hidden"]
  defp meet_now_class(:pane, :wrap), do: "relative flex min-w-0 flex-1"

  defp meet_now_class(:pane, :main),
    do: [@ghost_btn, "min-w-0 flex-1 overflow-hidden rounded-r-none"]

  defp meet_now_class(:pane, :caret), do: meet_now_class(:ghost, :caret)

  defp meet_now_class(:pane, :menu),
    do:
      "absolute left-0 top-full z-[60] mt-1.5 hidden max-h-80 w-max min-w-full max-w-[15.25rem] overflow-y-auto rounded-xl border border-edge bg-base-100 p-1 text-base-content shadow-lg"

  defp meet_now_class(:pane, :item), do: @meet_now_item

  defp meet_now_class(:sheet, :alone_wrap), do: "mt-2 flex w-full"
  defp meet_now_class(:sheet, :alone), do: [@sheet_btn, "w-full rounded-full px-4"]
  defp meet_now_class(:sheet, :wrap), do: "mt-2 flex flex-wrap"

  defp meet_now_class(:sheet, :main),
    do: [@sheet_btn, "min-w-0 flex-1 justify-start rounded-l-full py-1 pl-4 pr-3"]

  defp meet_now_class(:sheet, :caret),
    do: [@sheet_btn, "min-w-11 shrink-0 rounded-r-full border-l-0 px-4"]

  defp meet_now_class(:sheet, :menu),
    do:
      "mt-2 hidden max-h-72 w-full overflow-y-auto rounded-box border border-edge bg-base-100 p-1"

  defp meet_now_class(:sheet, :item), do: [@meet_now_item, "min-h-11"]

  # ── list pane (index.html `.list`, app.js `renderList`) ────────────────

  attr(:mini_month, Date, required: true)
  attr(:cursor, Date, required: true)
  attr(:today, Date, required: true)
  attr(:view, :string, required: true)
  attr(:section, :atom, default: :calendar, values: [:calendar, :booking, :settings])
  attr(:booking_link_count, :integer, default: 0)
  attr(:calendars, :list, default: [])
  attr(:calendars_shown, :map, default: %{})
  attr(:past_open, :boolean, default: false)

  attr(:meetings_on, :boolean, default: false)
  attr(:meet_now_projects, :list, default: [])
  attr(:meet_now_default_id, :string, default: nil)
  attr(:meet_now_filter, :string, default: "")

  @doc "The 270px desktop list pane: header, mini month, nav rows, calendar toggles."
  def list_pane(assigns) do
    ~H"""
    <section
      class="hidden w-[270px] shrink-0 min-h-0 flex-col overflow-hidden border-r border-edge bg-base-100 lg:flex"
      aria-label="Calendar navigation"
      data-role="calendar-list-pane"
    >
      <%!-- With meetings, Meet now and + New share a second row so Meet now
           can name its project (canvas 01a23c30, "Desktop list pane"); the
           DOM order keeps the tab order Meet now, caret, New. --%>
      <div class={[
        "flex shrink-0 flex-wrap items-center gap-1.5 border-b border-edge px-3",
        if(@meetings_on, do: "pb-2.5 pt-3", else: "h-[52px]")
      ]}>
        <h2 class={["m-0 flex-1 text-[17px] font-[650]", @meetings_on && "basis-full pb-1"]}>
          Calendar
        </h2>
        <.meet_now_button
          :if={@meetings_on}
          id="calendar-list-meet-now"
          variant={:pane}
          projects={@meet_now_projects}
          default_project_id={@meet_now_default_id}
          filter={@meet_now_filter}
        />
        <button id="calendar-new" type="button" phx-click="new" class={primary_btn()}>
          + New
        </button>
      </div>
      <div class="min-h-0 flex-1 overflow-y-auto p-2">
        <.mini_month month={@mini_month} cursor={@cursor} today={@today} view={@view} />
        <.nav_row
          href={~p"/calendar"}
          current={@section == :calendar}
          navigate={@section == :booking}
          icon="hero-calendar"
          label="Calendar"
          note="week and month"
        />
        <.nav_row
          href={~p"/calendar/booking"}
          current={@section == :booking}
          icon="hero-user-group"
          navigate
          label="Booking links"
          note={"#{@booking_link_count} #{if @booking_link_count == 1, do: "link", else: "links"}"}
        />
        <.nav_row
          href={~p"/calendar/settings"}
          current={@section == :settings}
          navigate={@section == :booking}
          icon="hero-lock-closed"
          label="Calendar settings"
          note="feed · external · agents"
        />
        <%!-- Past events (task 01a1b8a5 stage 4; v7 `[data-past-events]`).
             Where the retired Meetings archive went. --%>
        <.nav_row
          href={~p"/calendar?#{%{view: @view, past: 1}}"}
          current={@past_open}
          navigate={@section != :calendar}
          icon="hero-archive-box"
          label="Past events"
          note="Call summaries, transcripts, recordings"
          data_past_events
        />
        <div class="px-2 pb-1 pt-3 text-xs font-[650] uppercase tracking-[.08em] text-subtle">
          Calendars
        </div>
        <.legend_toggle
          :for={cal <- @calendars}
          cal={cal}
          shown={Cal.shown?(@calendars_shown, cal.key)}
        />
      </div>
    </section>
    """
  end

  attr(:href, :string, required: true)
  attr(:navigate, :boolean, default: false)
  attr(:current, :boolean, default: false)
  attr(:icon, :string, required: true)
  attr(:label, :string, required: true)
  attr(:note, :string, required: true)
  attr(:data_past_events, :boolean, default: false)

  defp nav_row(assigns) do
    ~H"""
    <.link
      patch={!@navigate && @href}
      navigate={@navigate && @href}
      data-past-events={@data_past_events && "open"}
      class={[
        "relative flex w-full items-center gap-2 rounded-[var(--radius-field)] p-2 text-left text-[13px] hover:bg-base-300",
        @current && "bg-base-300"
      ]}
      aria-current={@current && "true"}
    >
      <.icon name={@icon} class="size-[18px] shrink-0" />
      <span class="min-w-0 flex-1">
        {@label}<small class="block text-xs text-subtle">{@note}</small>
      </span>
    </.link>
    """
  end

  attr(:cal, :map, required: true)
  attr(:shown, :boolean, required: true)

  def legend_toggle(assigns) do
    ~H"""
    <button
      type="button"
      role="checkbox"
      aria-checked={to_string(@shown)}
      phx-click="toggle_calendar"
      phx-value-key={@cal.key}
      data-calendar-key={@cal.key}
      class="flex w-full items-center gap-2.5 rounded-[var(--radius-field)] px-2 py-1.5 text-left text-[13px] hover:bg-base-300"
    >
      <span class={[
        "inline-flex size-4 shrink-0 items-center justify-center rounded border-[1.5px]",
        @shown && "border-base-content bg-base-content text-base-200",
        !@shown && "border-subtle"
      ]}>
        <.icon :if={@shown} name="hero-check" class="size-3" />
      </span>
      <span class="min-w-0 flex-1">
        {@cal.label}<small class="block text-xs text-subtle">{@cal.note}</small>
      </span>
      <i class={"cal-sw cal-k-#{@cal.kind}"}></i>
    </button>
    """
  end

  # ── mini month (app.js `miniMonth`) ────────────────────────────────────

  attr(:month, Date, required: true)
  attr(:cursor, Date, required: true)
  attr(:today, Date, required: true)
  attr(:view, :string, required: true)

  def mini_month(assigns) do
    assigns =
      assign(assigns,
        weeks: assigns.month |> Cal.mini_days() |> Enum.chunk_every(7),
        week: Cal.week_days(assigns.cursor)
      )

    ~H"""
    <div class="px-1 pb-2 pt-1" data-role="calendar-mini-month">
      <div class="flex items-center px-1 pb-1 text-[13px] font-semibold">
        <span class="flex-1" data-role="calendar-mini-label">
          {Calendar.strftime(@month, "%B %Y")}
        </span>
        <button
          type="button"
          class={icon_btn()}
          phx-click="mini_month"
          phx-value-direction="previous"
          aria-label="Previous month"
        >
          <.icon name="hero-chevron-left" class="size-[18px]" />
        </button>
        <button
          type="button"
          class={icon_btn()}
          phx-click="mini_month"
          phx-value-direction="next"
          aria-label="Next month"
        >
          <.icon name="hero-chevron-right" class="size-[18px]" />
        </button>
      </div>
      <table class="w-full border-collapse text-center text-xs">
        <thead>
          <tr>
            <th :for={d <- ~w(M T W T F S S)} class="py-0.5 font-[550] text-subtle">{d}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={week <- @weeks}>
            <td :for={day <- week}>
              <button
                type="button"
                phx-click="goday"
                phx-value-date={Date.to_iso8601(day)}
                aria-label={Cal.day_label(day)}
                class={[
                  "size-7 rounded-full text-xs",
                  day == @today && "bg-primary font-bold text-primary-content",
                  day != @today && "hover:bg-base-300",
                  day != @today && day.month != @month.month && "text-subtle",
                  day != @today && day.month == @month.month && "text-base-content",
                  day != @today && @view == "week" && day in @week && "bg-base-300"
                ]}
              >
                {day.day}
              </button>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  # ── scheduling language (v7 renderMain `#quick-plan`, task 01a1b8a5 s3) ─

  attr(:plan, :map, required: true)

  @doc """
  v7's `#quick-plan`: "Describe what you want to schedule", the text and
  Draft event. The words go to a real calendar agent the owner granted
  `create`, through the owner's DM with it (`Platform.Calendar.Draft.ask/4`);
  nothing here parses them. The agent chooser, the waiting, reply,
  unavailable and failure states and Review draft are production
  extensions (not in canvas), declared under Design deviations.
  """
  def quick_plan(assigns) do
    plan = assigns.plan
    agent = Enum.find(plan.agents, &(&1.id == plan.agent_id))

    assigns =
      assign(assigns,
        agent: agent,
        agent_name: (agent && agent.name) || "Your agent",
        busy?: plan.status in [:waiting, :slow]
      )

    ~H"""
    <section
      id="quick-plan"
      class="shrink-0 border-b border-edge bg-base-100 px-3 py-2.5 lg:px-4"
      aria-labelledby="quick-plan-label"
      data-role="quick-plan"
      data-status={@plan.status}
    >
      <form
        id="quick-plan-form"
        phx-submit="plan_submit"
        phx-change="plan_change"
        class="flex flex-col gap-2 lg:flex-row lg:items-end"
      >
        <label class="flex min-w-0 flex-1 flex-col gap-1">
          <span id="quick-plan-label" class="text-xs font-[550] text-subtle">
            Describe what you want to schedule
          </span>
          <input
            type="text"
            name="plan[text]"
            value={@plan.text}
            placeholder="Meet Friday at 2pm with Alex and Sam"
            maxlength="2000"
            autocomplete="off"
            class="cal-input"
            disabled={@plan.agents == []}
            data-role="quick-plan-text"
          />
        </label>
        <div class="flex items-end gap-2">
          <label :if={length(@plan.agents) > 1} class="flex min-w-0 flex-col gap-1">
            <span class="text-xs font-[550] text-subtle">Drafted by</span>
            <select name="plan[agent_id]" class="cal-input" data-role="quick-plan-agent">
              <option
                :for={choice <- @plan.agents}
                value={choice.id}
                selected={choice.id == @plan.agent_id}
              >
                {choice.name}
              </option>
            </select>
          </label>
          <button
            type="submit"
            class={
              [
                primary_btn(),
                "h-[38px] px-4 disabled:opacity-50",
                # Below lg this sits in the [+] sheet, and [+] is the phone's
                # only orange (canvas 01a2111c palette).
                "max-lg:bg-base-content max-lg:text-base-100"
              ]
            }
            disabled={@plan.agents == [] or @busy?}
            data-role="quick-plan-submit"
          >
            Draft event
          </button>
        </div>
      </form>

      <p :if={@plan.agents == []} class="mt-2 text-xs text-subtle" data-role="quick-plan-empty">
        No agent can draft events for you yet. Give one access in <.link
          navigate={~p"/calendar/settings"}
          class="underline"
        >Calendar settings</.link>.
      </p>
      <p
        :if={length(@plan.agents) == 1 and @plan.status == :idle}
        class="mt-1.5 text-xs text-subtle"
        data-role="quick-plan-agent-note"
      >
        {@agent_name} drafts it; nothing is saved until you choose Create event.
      </p>

      <div
        :if={@plan.status != :idle}
        class="mt-2 flex flex-col gap-1.5 text-[13px]"
        role="status"
        aria-live="polite"
        data-role="quick-plan-state"
      >
        <p :if={@plan.status == :waiting} class="text-subtle" data-role="quick-plan-waiting">
          Sent to {@agent_name}. Waiting for a reply…
        </p>
        <p :if={@plan.status == :slow} class="text-subtle" data-role="quick-plan-slow">
          {@agent_name} hasn't replied yet. You can keep waiting, or add the event yourself with + New.
        </p>
        <p
          :if={@plan.status == :unavailable}
          class="font-[550] text-error"
          data-role="quick-plan-unavailable"
        >
          {@agent_name} isn't connected right now, so nothing was sent. You can still add the event yourself with + New.
        </p>
        <p :if={@plan.status == :failed} class="font-[550] text-error" data-role="quick-plan-failed">
          {@plan.error ||
            "Couldn't send that to #{@agent_name}. Try again, or add the event yourself with + New."}
        </p>
        <div
          :for={reply <- @plan.replies}
          class="rounded-[var(--radius-field)] bg-base-200 px-3 py-2"
          data-role="quick-plan-reply"
        >
          <span class="text-xs font-[650] text-subtle">{@agent_name}</span>
          <p class="m-0 whitespace-pre-line break-words">{reply.content}</p>
        </div>
        <div
          :if={@plan.draft}
          class="flex flex-wrap items-center gap-2"
          data-role="quick-plan-draft"
          data-draft-status={@plan.draft.status}
        >
          <span :if={@plan.draft.status == "ready"}>{@agent_name} drafted an event.</span>
          <span :if={@plan.draft.status == "needs_clarification"}>
            {@agent_name} drafted an event that needs your answer before you can save it.
          </span>
          <span :if={@plan.draft.status == "incomplete"}>
            {@agent_name} drafted an event with details still missing.
          </span>
          <button
            type="button"
            class={primary_btn()}
            phx-click="plan_open_draft"
            data-role="quick-plan-review"
          >
            Review draft
          </button>
        </div>
        <div class="flex flex-wrap gap-2">
          <.link
            :if={@plan.space}
            navigate={~p"/chat/#{PlatformWeb.ChatLive.space_nav_target(@plan.space)}"}
            class={ghost_btn()}
            data-role="quick-plan-conversation"
          >
            Open conversation
          </.link>
          <button
            type="button"
            class={ghost_btn()}
            phx-click="plan_reset"
            data-role="quick-plan-reset"
          >
            Start over
          </button>
        </div>
      </div>
    </section>
    """
  end

  # The agent's open questions inside the editor (production extension:
  # agent clarification state, not in canvas).
  attr(:agent, :map, required: true)

  defp agent_questions(assigns) do
    ~H"""
    <div
      class="flex flex-col gap-2 rounded-[var(--radius-box)] border border-edge bg-base-200 p-3 text-[13px]"
      data-role="calendar-editor-agent"
    >
      <p class="m-0 text-xs text-subtle">
        Drafted by {@agent.name}. Nothing is saved until you choose Create event.
      </p>
      <ul :if={@agent.issues != []} class="m-0 list-none p-0 text-xs text-subtle">
        <li :for={issue <- @agent.issues} data-role="calendar-editor-agent-issue">{issue}</li>
      </ul>
      <div
        :for={question <- @agent.clarifications}
        class="flex flex-col gap-1.5"
        data-role="calendar-editor-agent-question"
        data-kind={question["kind"]}
        data-answered={to_string(question["id"] in @agent.resolved)}
      >
        <p class="m-0 font-[550]">{question["question"]}</p>
        <div
          :if={question["kind"] == "attendee" and question["id"] not in @agent.resolved}
          class="flex flex-wrap gap-1.5"
        >
          <button
            :for={candidate <- question["candidates"] || []}
            type="button"
            class={ghost_btn()}
            phx-click="draft_resolve"
            phx-value-id={question["id"]}
            phx-value-choice={candidate["user_id"]}
            data-role="calendar-editor-agent-candidate"
          >
            Add {candidate["name"]}
          </button>
          <button
            type="button"
            class={ghost_btn()}
            phx-click="draft_resolve"
            phx-value-id={question["id"]}
            phx-value-choice="skip"
            data-role="calendar-editor-agent-skip"
          >
            Leave out
          </button>
        </div>
        <p
          :if={question["kind"] == "attendee" and question["id"] in @agent.resolved}
          class="m-0 text-xs text-subtle"
        >
          Answered.
        </p>
      </div>
    </div>
    """
  end

  # ── header (app.js `headHTML`) ─────────────────────────────────────────

  attr(:view, :string, required: true)
  attr(:cursor, Date, required: true)
  attr(:sel_day, Date, required: true)
  attr(:zone, :string, required: true)
  attr(:meetings_on, :boolean, default: false)
  attr(:meet_now_projects, :list, default: [])
  attr(:meet_now_default_id, :string, default: nil)
  attr(:meet_now_filter, :string, default: "")

  @doc "The main pane header at `lg`; below it the phone controls are `CalendarLive.Mobile.controls/1`."
  def cal_header(assigns) do
    ~H"""
    <div
      class="hidden min-h-[52px] shrink-0 flex-wrap items-center gap-2 border-b border-edge px-4 lg:flex"
      data-role="calendar-header"
    >
      <.date_nav step="week" />
      <span class="whitespace-nowrap text-[13px] font-semibold" data-role="calendar-range">
        {Cal.range_label(@view, @cursor, @sel_day)}
      </span>
      <span class="rounded-[calc(var(--radius-field)-3px)] border border-edge px-1.5 py-px cal-mono text-xs text-subtle">
        {@zone}
      </span>
      <span class="flex-1"></span>
      <.view_switch view={@view} />
      <.meet_now_button
        :if={@meetings_on}
        id="calendar-meet-now"
        projects={@meet_now_projects}
        default_project_id={@meet_now_default_id}
        filter={@meet_now_filter}
      />
      <button type="button" class={primary_btn()} phx-click="new" id="calendar-new-event">
        + New event
      </button>
      <%!-- v7 headHTML `[data-past-events]`, after + New event (stage 5 review). --%>
      <.link
        patch={~p"/calendar?#{%{view: @view, past: 1}}"}
        class={ghost_btn()}
        data-past-events="open"
        data-role="calendar-header-past"
      >
        <.icon name="hero-archive-box" class="size-3.5" /> Past events
      </.link>
    </div>
    """
  end

  attr(:step, :string, required: true)

  defp date_nav(assigns) do
    ~H"""
    <button
      type="button"
      class={icon_btn()}
      phx-click="navigate_date"
      phx-value-direction="previous"
      phx-value-step={@step}
      aria-label="Previous"
    >
      <.icon name="hero-chevron-left" class="size-[18px]" />
    </button>
    <button
      type="button"
      class={icon_btn()}
      phx-click="navigate_date"
      phx-value-direction="next"
      phx-value-step={@step}
      aria-label="Next"
    >
      <.icon name="hero-chevron-right" class="size-[18px]" />
    </button>
    <button type="button" class={ghost_btn()} phx-click="today">Today</button>
    """
  end

  attr(:view, :string, required: true)

  defp view_switch(assigns) do
    ~H"""
    <div
      class="inline-flex rounded-[var(--radius-field)] border border-edge bg-base-200 p-0.5"
      role="tablist"
      aria-label="Calendar view"
    >
      <.link
        :for={{value, label} <- [{"week", "Week"}, {"month", "Month"}]}
        patch={~p"/calendar?#{%{view: value}}"}
        role="tab"
        aria-selected={to_string(@view == value)}
        class={[
          "inline-flex h-[30px] items-center rounded-[calc(var(--radius-field)-2px)] px-2.5 text-xs",
          @view == value && "bg-base-100 text-base-content shadow-sm",
          @view != value && "text-subtle hover:text-base-content"
        ]}
      >
        {label}
      </.link>
    </div>
    """
  end

  # ── phone section tabs (app.js `.mnav`) ────────────────────────────────

  attr(:section, :atom, default: :calendar)

  def section_tabs(assigns) do
    ~H"""
    <nav
      class="flex shrink-0 gap-1.5 overflow-x-auto border-b border-edge px-3 py-2 [scrollbar-width:none] lg:hidden"
      aria-label="Calendar sections"
      data-role="calendar-section-tabs"
    >
      <.link
        :for={
          {key, label, href} <- [
            {:calendar, "Calendar", ~p"/calendar"},
            {:booking, "Booking links", ~p"/calendar/booking"},
            {:settings, "Settings", ~p"/calendar/settings"}
          ]
        }
        patch={key != :booking && @section != :booking && href}
        navigate={(key == :booking or @section == :booking) && href}
        aria-current={@section == key && "page"}
        class={[
          "inline-flex h-8 shrink-0 items-center whitespace-nowrap rounded-full border px-3 text-xs",
          @section == key && "border-subtle bg-base-300 text-base-content",
          @section != key && "border-edge text-subtle"
        ]}
      >
        {label}
      </.link>
    </nav>
    """
  end

  # ── legend (app.js `legendHTML`) ───────────────────────────────────────

  attr(:meetings_on, :boolean, required: true)

  def legend(assigns) do
    ~H"""
    <div
      class="flex flex-nowrap items-center gap-3 overflow-x-auto whitespace-nowrap border-b border-edge px-3 py-2 text-xs text-subtle [scrollbar-width:none] lg:flex-wrap lg:px-4"
      aria-label="Legend"
      data-role="calendar-legend"
    >
      <span class="inline-flex items-center gap-1.5">
        <i class="cal-sw cal-k-native"></i>Your events
      </span>
      <span :if={@meetings_on} class="inline-flex items-center gap-1.5" data-legend="meeting">
        <i class="cal-sw cal-k-meeting"></i>Calls
      </span>
      <span class="inline-flex items-center gap-1.5">
        <i class="cal-sw cal-k-external"></i>External · read-only, blocks availability
      </span>
      <span class="inline-flex items-center gap-1.5">
        <i class="cal-sw cal-k-tentative"></i>Tentative agent hold
      </span>
    </div>
    """
  end

  # ── week grid (app.js `renderWeek`, index.html `.wk`) ──────────────────

  attr(:days, :list, required: true)
  attr(:entries, :list, required: true)
  attr(:zone, :string, required: true)
  attr(:today, Date, required: true)
  attr(:selected_id, :any, default: nil)
  attr(:day_entries, :list, default: [])

  @doc "The desktop week: sticky day header, 07–21 gutter, seven columns."
  def week_grid(assigns) do
    ~H"""
    <div
      id="calendar-week"
      class="hidden grid-cols-[56px_repeat(7,minmax(0,1fr))] lg:grid"
      data-role="calendar-week"
      phx-hook="CalendarSelection"
    >
      <div class="sticky top-0 z-[4] border-b border-edge bg-base-200"></div>
      <div
        :for={day <- @days}
        class="sticky top-0 z-[4] border-b border-l border-edge bg-base-200 p-1.5 text-center"
        data-today={day == @today && "true"}
      >
        <small class="block text-xs uppercase tracking-[.1em] text-subtle">
          {Calendar.strftime(day, "%a")}
        </small>
        <b class={[
          "inline-flex size-[26px] items-center justify-center rounded-full text-xs font-semibold",
          day == @today && "bg-primary text-primary-content"
        ]}>
          {day.day}
        </b>
        <.all_day_chips entries={@entries} day={day} zone={@zone} />
        <.calendar_day_chips day={day} day_entries={@day_entries} placement="week-desktop" />
      </div>
      <.gutter class="w-14 pr-2" />
      <.day_column
        :for={day <- @days}
        day={day}
        entries={@entries}
        zone={@zone}
        today={@today}
        selected_id={@selected_id}
        id_prefix="week"
      />
    </div>
    """
  end

  attr(:entries, :list, required: true)
  attr(:day, Date, required: true)
  attr(:zone, :string, required: true)

  # All-day events have no row in v4; PR #51 keeps them (Event.all_day), so
  # they sit under the date in the day header.
  defp all_day_chips(assigns) do
    assigns =
      assign(
        assigns,
        :all_day,
        assigns.entries |> Cal.entries_on(assigns.day, assigns.zone) |> Enum.filter(& &1.all_day)
      )

    ~H"""
    <button
      :for={entry <- @all_day}
      type="button"
      phx-click="select"
      phx-value-kind={entry.kind}
      phx-value-id={entry.id}
      phx-value-start={DateTime.to_unix(entry.starts_at)}
      data-kind={Cal.chip_kind(entry)}
      class={"cal-mchip mt-1 cal-k-#{Cal.chip_kind(entry)}"}
    >
      {Cal.chip_title(entry)}
    </button>
    """
  end

  attr(:class, :string, default: "")

  defp gutter(assigns) do
    {first, last} = Cal.hour_window()
    assigns = assign(assigns, hours: Enum.to_list(first..(last - 1)), first: first)

    ~H"""
    <div class="relative" aria-hidden="true">
      <div
        :for={hour <- @hours}
        class={["h-12 -translate-y-[7px] text-right cal-mono text-xs text-subtle", @class]}
      >
        {if hour == @first, do: "", else: Cal.hm(hour * 60)}
      </div>
    </div>
    """
  end

  attr(:day, Date, required: true)
  attr(:entries, :list, required: true)
  attr(:zone, :string, required: true)
  attr(:today, Date, required: true)
  attr(:selected_id, :any, default: nil)
  attr(:id_prefix, :string, required: true)

  @doc "One day column: 30-minute slot buttons, chips, the now line."
  def day_column(assigns) do
    {first, last} = Cal.hour_window()

    assigns =
      assign(assigns,
        slots: Enum.take_every((first * 60)..(last * 60 - 1), 30),
        chips: Cal.day_chips(assigns.entries, assigns.day, assigns.zone),
        first: first,
        now_top: assigns.day == assigns.today && Cal.now_top(assigns.zone)
      )

    ~H"""
    <div
      class={["cal-col", @day == @today && "cal-today"]}
      style={"height: #{Cal.grid_px()}px"}
      data-role="calendar-day-column"
      data-date={Date.to_iso8601(@day)}
    >
      <button
        :for={minute <- @slots}
        type="button"
        tabindex="-1"
        class="cal-slot"
        style={"top: #{(minute - @first * 60) / 60 * Cal.hour_px()}px"}
        phx-click="new_at"
        phx-value-date={Date.to_iso8601(@day)}
        phx-value-minute={minute}
        aria-label={"New event #{Cal.day_label(@day)} #{Cal.hm(minute)}"}
      >
      </button>
      <.event_chip
        :for={chip <- @chips}
        chip={chip}
        selected={@selected_id == chip.entry.id}
        id_prefix={@id_prefix}
      />
      <div :if={@now_top} class="cal-now" style={"top: #{@now_top}px"} data-role="calendar-now"></div>
    </div>
    """
  end

  attr(:chip, :map, required: true)
  attr(:selected, :boolean, default: false)
  attr(:id_prefix, :string, default: "chip")
  attr(:style, :string, default: nil, doc: "replaces the px placement (the phone Day view)")
  attr(:label, :string, default: nil, doc: "replaces the aria-label")

  @doc "A positioned chip of one of the four kinds (cal.css `.ev`, `.k-*`)."
  def event_chip(assigns) do
    %{chip: chip} = assigns
    entry = chip.entry
    width = 100 / chip.lanes

    assigns =
      assign(assigns,
        entry: entry,
        kind: Cal.chip_kind(entry),
        live: Cal.live?(entry),
        range: "#{Cal.hm(chip.s)}–#{Cal.hm(min(chip.e, 1439))}",
        style:
          assigns.style ||
            "top: #{chip.top}px; height: #{chip.height}px; " <>
              "left: calc(#{chip.lane * width}% + 3px); width: calc(#{width}% - 6px);",
        label: assigns.label || Cal.chip_label(entry, chip.date, chip.s, min(chip.e, 1439)),
        cancelled: Cal.cancelled?(entry),
        # The chip drops on a short (compact) block and on a block that
        # shares time with another (its lane is genuinely narrow); there the
        # strike-through alone says it. A block that overlaps nothing keeps
        # it even on a day whose other blocks overlap. Width is the CSS
        # container query's job (app.css `.cal-cancelled`).
        cancelled_chip: Cal.cancelled?(entry) and not chip.compact and not chip[:overlapped]
      )

    ~H"""
    <button
      type="button"
      id={"#{@id_prefix}-#{@chip.date}-#{@entry.kind}-#{@entry.id}-#{DateTime.to_unix(@entry.starts_at, :microsecond)}"}
      class={["cal-ev", "cal-k-#{@kind}", @live && "cal-live", @cancelled && "cal-cancelled"]}
      style={@style}
      phx-click="select"
      phx-value-kind={@entry.kind}
      phx-value-id={@entry.id}
      phx-value-start={DateTime.to_unix(@entry.starts_at)}
      aria-label={@label}
      aria-current={to_string(@selected)}
      data-kind={@kind}
      data-cancelled={@cancelled && "true"}
    >
      <b :if={!@cancelled}>{Cal.chip_title(@entry)}</b>
      <span :if={@cancelled} class="flex min-w-0 items-center gap-1">
        <b class="min-w-0 truncate line-through text-neutral dark:text-neutral-content">
          {Cal.chip_title(@entry)}
        </b>
        <.cancelled_chip :if={@cancelled_chip} />
      </span>
      <small :if={!@chip.compact} data-role="chip-meta">
        <.chip_meta entry={@entry} kind={@kind} live={@live} range={@range} />
      </small>
    </button>
    """
  end

  attr(:entry, :map, required: true)
  attr(:kind, :string, required: true)
  attr(:live, :boolean, default: false)
  attr(:range, :string, required: true)

  # app.js `chipInner` meta line, verbatim.
  defp chip_meta(%{kind: "meeting"} = assigns) do
    ~H"""
    <i :if={@live} class="cal-pulse"></i>{if @live, do: "Live · "}<.icon
      name="hero-video-camera"
      class="cal-cam size-3 shrink-0"
    />Meeting · {@range}
    """
  end

  defp chip_meta(%{kind: "external"} = assigns) do
    ~H"""
    <.icon name="hero-lock-closed" class="size-3 shrink-0" />{Cal.external_label(@entry)} · {@range}
    """
  end

  defp chip_meta(%{kind: "tentative"} = assigns) do
    ~H"""
    Tentative · {@entry[:agent] || "Agent"} · needs OK
    """
  end

  defp chip_meta(assigns) do
    ~H"""
    <.icon :if={Cal.busy?(@entry)} name="hero-eye-slash" class="size-3 shrink-0" /><.icon
      :if={Cal.recurring?(@entry)}
      name="hero-arrow-path"
      class="size-3 shrink-0"
    />{@range}
    """
  end

  # ── month grid (app.js `renderMonth`, index.html `.mo`) ────────────────

  attr(:cursor, Date, required: true)
  attr(:today, Date, required: true)
  attr(:entries, :list, required: true)
  attr(:zone, :string, required: true)
  attr(:phone, :boolean, default: false)
  attr(:day_entries, :list, default: [])

  def month_grid(assigns) do
    days = Cal.month_days(assigns.cursor)

    assigns =
      assign(assigns,
        days: days,
        weeks: div(length(days), 7),
        max: if(assigns.phone, do: 6, else: 3),
        min_row: if(assigns.phone, do: 76, else: 112)
      )

    ~H"""
    <div
      class={[
        "grid grid-cols-7",
        @phone && "lg:hidden",
        !@phone && "hidden h-full lg:grid"
      ]}
      style={"grid-template-rows: auto repeat(#{@weeks}, minmax(#{@min_row}px, 1fr))"}
      data-role={if @phone, do: "calendar-month-phone", else: "calendar-month"}
    >
      <div
        :for={name <- ~w(Mon Tue Wed Thu Fri Sat Sun)}
        class="border-b border-edge px-2 py-1.5 text-xs uppercase tracking-[.1em] text-subtle"
      >
        {if @phone, do: String.first(name), else: name}
      </div>
      <div
        :for={day <- @days}
        role="button"
        tabindex="0"
        phx-click="goday"
        phx-value-date={Date.to_iso8601(day)}
        aria-label={"#{Cal.day_label(day)}, #{length(Cal.entries_on(@entries, day, @zone))} items"}
        class={[
          "cal-mcell flex min-w-0 flex-col gap-[3px] overflow-hidden border-b border-r border-edge p-1 text-left",
          @phone && "!p-0",
          day.month != @cursor.month && "cal-mcell-out"
        ]}
        data-date={Date.to_iso8601(day)}
      >
        <span class={[
          "inline-flex size-6 shrink-0 items-center justify-center rounded-full text-xs font-semibold",
          day == @today && "bg-primary text-primary-content",
          day != @today && day.month != @cursor.month && "text-subtle"
        ]}>
          {day.day}
        </span>
        <.calendar_day_chips
          day={day}
          day_entries={@day_entries}
          placement={if @phone, do: "month-phone", else: "month-desktop"}
          compact={@phone}
        />
        <% list = Cal.entries_on(@entries, day, @zone) %>
        <div class={@phone && "flex flex-wrap gap-[3px] pl-1"}>
          <button
            :for={entry <- Enum.take(list, @max)}
            type="button"
            phx-click="select"
            phx-value-kind={entry.kind}
            phx-value-id={entry.id}
            phx-value-start={DateTime.to_unix(entry.starts_at)}
            data-kind={Cal.chip_kind(entry)}
            aria-label={month_chip_label(entry, day, @zone)}
            class={[
              if(@phone, do: "cal-dot", else: "cal-mchip mb-[3px]"),
              "cal-k-#{Cal.chip_kind(entry)}",
              Cal.live?(entry) && "cal-live",
              Cal.cancelled?(entry) && "cal-cancelled"
            ]}
            data-cancelled={Cal.cancelled?(entry) && "true"}
          >
            <span :if={!@phone} class="cal-mono">{month_time(entry, day, @zone)}</span>
            <span
              :if={!@phone}
              class={
                Cal.cancelled?(entry) &&
                  "line-through text-neutral dark:text-neutral-content"
              }
            >
              {Cal.chip_title(entry)}
            </span>
          </button>
        </div>
        <span :if={!@phone and length(list) > @max} class="pl-1.5 text-xs text-subtle">
          +{length(list) - @max} more
        </span>
      </div>
    </div>
    """
  end

  def day_chip_id(placement, key, day),
    do:
      "calendar-day-chip-#{placement}-#{Date.to_iso8601(day)}-#{Base.url_encode64(key, padding: false)}"

  attr(:day, Date, required: true)
  attr(:day_entries, :list, default: [])
  attr(:placement, :string, required: true)
  attr(:compact, :boolean, default: false)

  def calendar_day_chips(assigns) do
    ~H"""
    <button
      :for={entry <- @day_entries}
      :if={entry.day == @day and entry.items != []}
      type="button"
      phx-click="calendar_day_open"
      phx-value-key={entry.key}
      phx-value-date={Date.to_iso8601(@day)}
      phx-value-placement={@placement}
      id={day_chip_id(@placement, entry.key, @day)}
      data-role="calendar-extension-chip"
      data-date={Date.to_iso8601(@day)}
      aria-label={entry.aria}
      class={
        if @compact,
          do: "inline-flex min-h-11 min-w-11 items-center justify-center",
          else: "cal-mchip mt-1"
      }
    >
      <span :if={@compact} class="rounded-full bg-base-300 px-2 text-xs font-semibold">
        {length(entry.items)}
      </span>
      <span :if={!@compact}>{entry.label} · {length(entry.items)}</span>
    </button>
    """
  end

  attr(:selected, :map, required: true)

  attr(:phone, :boolean,
    default: false,
    doc:
      "Below lg: a bounded region whose title row and Close stay put while the items scroll inside it. The calendar island caps its height (`--m-ext-max`) and shows the fade."
  )

  def calendar_day_list(%{phone: true} = assigns) do
    ~H"""
    <section
      id={"calendar-day-list-#{@selected.open_seq}"}
      data-role="calendar-extension-list"
      data-phone
      tabindex="-1"
      phx-mounted={JS.focus()}
      phx-remove={JS.focus(to: "##{@selected.trigger_id}")}
      aria-labelledby={"calendar-day-list-#{@selected.open_seq}-title"}
      class="flex max-h-[var(--m-ext-max,40dvh)] min-h-0 flex-col overflow-hidden rounded-box border border-edge bg-base-100 text-sm"
    >
      <div class="flex shrink-0 items-center justify-between gap-3 border-b border-edge pl-3 pr-1">
        <h2
          id={"calendar-day-list-#{@selected.open_seq}-title"}
          class="min-w-0 break-words py-2 font-semibold"
        >
          {@selected.label} · {Calendar.strftime(@selected.day, "%a %-d %b")}
        </h2>
        <button
          type="button"
          phx-click="calendar_day_close"
          aria-label="Close list"
          class="btn btn-ghost btn-sm min-h-11 shrink-0"
        >
          Close
        </button>
      </div>
      <div class="relative flex min-h-0 flex-1 flex-col">
        <ul
          data-role="m-ext-body"
          class="peer min-h-0 flex-1 overflow-y-auto overscroll-contain px-3"
        >
          <li :for={item <- @selected.items} class="border-b border-edge py-2 last:border-b-0">
            <p class="break-words">{item.text}</p>
            <a href={item.href} class="inline-flex min-h-11 items-center underline underline-offset-2">
              {item.link_label}
            </a>
          </li>
        </ul>
        <div
          aria-hidden="true"
          data-role="m-ext-fade"
          class="pointer-events-none absolute inset-x-0 bottom-0 h-4 bg-gradient-to-t from-base-100 to-transparent opacity-0 peer-data-[more]:opacity-100"
        >
        </div>
      </div>
    </section>
    """
  end

  def calendar_day_list(assigns) do
    ~H"""
    <section
      id={"calendar-day-list-#{@selected.open_seq}"}
      data-role="calendar-extension-list"
      tabindex="-1"
      phx-mounted={JS.focus()}
      phx-remove={JS.focus(to: "##{@selected.trigger_id}")}
      class="rounded-box border border-edge bg-base-100 p-3 text-sm"
    >
      <div class="flex items-center justify-between gap-3">
        <h2 class="font-semibold">
          {@selected.heading} · {Calendar.strftime(@selected.day, "%a %-d %b")}
        </h2>
        <button
          type="button"
          phx-click="calendar_day_close"
          aria-label="Close list"
          class="btn btn-ghost btn-sm"
        >
          Close
        </button>
      </div>
      <ul>
        <li :for={item <- @selected.items} class="flex flex-wrap gap-2 py-1">
          <span>{item.text}</span><a href={item.href} class="link inline-flex min-h-11 items-center">{item.link_label}</a>
        </li>
      </ul>
    </section>
    """
  end

  defp month_time(entry, day, zone) do
    {first, _} = Cal.day_minutes(entry, day, zone)
    Cal.hm(first)
  end

  defp month_chip_label(entry, day, zone) do
    {first, last} = Cal.day_minutes(entry, day, zone)
    Cal.chip_label(entry, day, first, min(last, 1439))
  end

  # ── details (app.js `renderDetails`, index.html `.details`) ────────────

  attr(:detail, :map, required: true)
  attr(:invite, :map, default: %{}, doc: "the caller's `:meeting_invite_*` assigns")

  attr(:cancel, :map,
    default: nil,
    doc: "`%{state}` for the selected meeting's Cancel control (task 01a19e7f); nil draws none"
  )

  attr(:delete, :map,
    default: nil,
    doc:
      "`%{state}` for the selected meeting's Delete control (task 01a1b281 stage 4); nil draws none"
  )

  attr(:move, :map,
    default: nil,
    doc: "the caller's `:meeting_move` (task 01a23c2b stage 3); nil draws no Project row"
  )

  @doc """
  The details: a 320px right column at `lg`, a bottom sheet over a scrim
  below it (index.html `.details` / `@media (max-width:899px) .details`).
  """
  def details_panel(assigns) do
    assigns =
      assign(assigns,
        head:
          case assigns.detail.kind do
            "meeting" -> "Meeting"
            "external" -> "External event"
            "tentative" -> "Agent hold"
            _ -> "Event"
          end
      )

    ~H"""
    <div class="cal-sheet-scrim" phx-click="close_details" data-role="calendar-details-scrim"></div>
    <%!-- `data-covers-tab-bar`: below lg this is a bottom sheet whose footer
         holds Join now / Open call room. On the web it covers the tab bar
         (z 60 over 30); the iOS app's native bar cannot be covered, so
         `native_tab_bar.js` hides it while this is in the DOM. Without the
         marker the native bar sat over the footer and hid Join. --%>
    <aside
      class="cal-details"
      aria-label="Event details"
      data-role="calendar-details"
      data-covers-tab-bar
      data-kind={@detail.kind}
    >
      <div class="cal-dhead">
        <b>{@head}</b>
        <button type="button" class={icon_btn()} phx-click="close_details" aria-label="Close details">
          <.icon name="hero-x-mark" class="size-[18px]" />
        </button>
      </div>
      <div class="cal-dbody">
        <div class="flex flex-wrap gap-1.5"><.detail_pill detail={@detail} /></div>
        <h3>{@detail.title}</h3>
        <.detail_row icon="hero-clock" text={@detail.when} sub={@detail[:recurrence]} />
        <%!-- Project and Move… (task 01a23c2b stage 3), for the meeting
           the details show; the row checks the id itself. --%>
        <.project_row
          :if={
            @detail.kind == "meeting" and is_map(@move) and @move.meeting_id == @detail[:meeting_id]
          }
          move={@move}
          id_prefix="calendar-detail"
          class="my-2"
        />
        <.detail_body detail={@detail} invite={@invite} />
        <.call_block :if={@detail[:call]} call={@detail.call} />
        <.cancel_meeting
          :if={@detail.kind == "meeting" and @cancel}
          can_cancel={@detail.can_cancel}
          state={@cancel.state}
          audience={@detail.audience}
          escape={false}
          id_prefix="calendar-detail-cancel"
        />
        <.delete_meeting
          :if={@detail.kind == "meeting" and @delete}
          can_delete={@detail[:can_delete] == true}
          state={@delete.state}
          escape={false}
          id_prefix="calendar-detail-delete"
        />
      </div>
      <div :if={footer?(@detail)} class="cal-dfoot">
        <.detail_footer detail={@detail} />
      </div>
    </aside>
    """
  end

  defp footer?(%{kind: "native", owner?: owner?}), do: owner? == true
  defp footer?(_), do: true

  # ── the call on an event (task 01a1b8a5 stage 4) ───────────────────────

  attr(:call, :map, required: true)

  # v7 `.dl` call row and `.panel` "After the call". A call that is off says
  # so instead of offering a room; a finished call lists its three records,
  # each one admitted for this viewer (`Meetings.PastEvents.records/2`), and
  # an absent record says it is absent rather than linking nothing.
  defp call_block(assigns) do
    ~H"""
    <div
      :if={!@call.enabled? and !@call.cancelled?}
      class="cal-dl"
      data-role="calendar-detail-call-off"
    >
      <.icon name="hero-video-camera-slash" class="size-3.5" />
      <span class="min-w-0">
        No Burrow call<small>The call is off for this event, so there is no room to join.</small>
      </span>
    </div>
    <div :if={@call.enabled? and @call.live?} class="cal-dl" data-role="calendar-detail-call-live">
      <.icon name="hero-video-camera" class="size-3.5" />
      <span class="min-w-0">Burrow call<small>Live now</small></span>
    </div>
    <div :if={@call.ended?} class="cal-panel" data-role="calendar-detail-recap">
      <h3>After the call</h3>
      <p :if={@call.records.summary} class="!text-base-content" data-record="summary">
        <span class="whitespace-pre-line">{@call.records.summary}</span>
      </p>
      <p :if={!@call.records.summary and !@call.records.transcript_id} data-record="summary-none">
        No summary was saved.
      </p>
      <p :if={!@call.records.summary and @call.records.transcript_id} data-record="summary-missing">
        Summary missing. The transcript was saved, but no summary was written for it.
      </p>
      <p :if={@call.records.transcript_id} data-record="transcript">
        <a
          href={~p"/api/transcripts/#{@call.records.transcript_id}/download"}
          class="text-interactive underline"
        >
          Transcript
        </a>
      </p>
      <p :if={!@call.records.transcript_id} data-record="transcript-none">
        No transcript was saved.
      </p>
      <p :if={@call.records.recording_url} data-record="recording">
        <a
          href={@call.records.recording_url}
          class="text-interactive underline"
          target="_blank"
          rel="noopener"
        >
          Recording
        </a>
      </p>
      <p :if={!@call.records.recording_url} data-record="recording-none">
        No recording was saved.
      </p>
    </div>
    """
  end

  attr(:call, :map, default: nil)
  attr(:primary, :boolean, default: true)

  # Join now / Open call room. Absent when there is nothing to join: the
  # call is off or the meeting was cancelled. The room's own breadcrumb and
  # "Back to Calendar" return to this event (`/calendar?meeting=<id>`).
  defp call_link(assigns) do
    ~H"""
    <.link
      :if={call_offered?(@call)}
      navigate={~p"/meetings/#{@call.slug}"}
      class={if @primary, do: primary_btn(), else: ghost_btn()}
      data-role="calendar-detail-join"
    >
      <.icon name="hero-video-camera" class="size-3.5" />
      {if @call.live?, do: "Join now", else: "Open call room"}
    </.link>
    """
  end

  attr(:detail, :map, required: true)

  defp detail_pill(%{detail: %{kind: "meeting", cancelled?: true}} = assigns) do
    ~H"""
    <.cancelled_chip />
    """
  end

  defp detail_pill(%{detail: %{kind: "meeting", live?: true}} = assigns) do
    ~H"""
    <span class="cal-pill cal-pill-ok"><i class="cal-pulse"></i>Live</span>
    """
  end

  defp detail_pill(%{detail: %{kind: "meeting"}} = assigns) do
    ~H"""
    <span class="cal-pill cal-pill-acc">Meeting</span>
    """
  end

  defp detail_pill(%{detail: %{kind: "external"}} = assigns) do
    ~H"""
    <span class="cal-pill"><.icon name="hero-lock-closed" class="size-3" />Read-only</span>
    """
  end

  defp detail_pill(%{detail: %{kind: "tentative"}} = assigns) do
    ~H"""
    <span class="cal-pill cal-pill-acc">Tentative · needs your OK</span>
    """
  end

  defp detail_pill(%{detail: %{owner?: true}} = assigns) do
    ~H"""
    <span class="cal-pill cal-pill-info">Your event</span>
    """
  end

  # An event shared into a space or project by someone else: PR #51 lists
  # it (Calendar.list_events visible_query), v4 has no such state.
  defp detail_pill(assigns) do
    ~H"""
    <span class="cal-pill cal-pill-info">Shared event</span>
    """
  end

  attr(:detail, :map, required: true)
  attr(:invite, :map, default: %{})

  defp detail_body(%{detail: %{kind: kind}} = assigns) when kind in ["native", "tentative"] do
    ~H"""
    <%!-- v7 `.dl` call row and invitees on the owner's own call event. --%>
    <.detail_row
      :if={@detail[:call]}
      icon="hero-video-camera"
      text={"Burrow meeting in #{@detail.call.space || "its call space"}"}
      sub={@detail.call.host && "hosted by #{@detail.call.host}"}
      data-role="calendar-detail-call"
    />
    <.detail_row
      :if={@detail[:call] && !@detail.call[:invite_entries] && @detail.call.invitees != []}
      icon="hero-user-group"
      text={"#{length(@detail.call.invitees)} invited"}
      sub={Enum.join(@detail.call.invitees, ", ")}
      data-role="calendar-detail-people"
    />
    <%!-- The organiser who may edit the call gets the call record's live
         invite surface (task 01a27b4f stage 2), the same markup and ids as
         the kind "meeting" clause below; see the notes there. --%>
    <.invite_list
      :if={@detail[:call] && @detail.call[:invite_entries]}
      mode={:live}
      entries={@detail.call.invite_entries}
      id_prefix="calendar-detail-invite"
      time_zone={@detail[:time_zone]}
    />
    <div
      :if={@detail[:call] && @detail.call[:invite_entries] && @invite[:open]}
      data-role="calendar-detail-invite-expansion"
    >
      <.invite_control
        mode={:live}
        id="calendar-detail-invite-control"
        query={@invite.query}
        candidates={@invite.candidates}
        email_option={@invite.email}
        dropdown={:inline}
      />
    </div>
    <%!-- An event set in another zone (canvas 01a2111c "Timezone"): the
         times above are the viewer's; this row names the event's own. --%>
    <.detail_row
      :if={@detail[:zone_note]}
      icon="hero-globe-alt"
      text={@detail.zone_note.text}
      sub={@detail.zone_note.sub}
      data-role="calendar-detail-zone"
    />
    <.detail_row
      icon="hero-eye-slash"
      text={if @detail.busy?, do: "Busy only", else: "Full details"}
      sub={
        if @detail.busy?,
          do: "Others, agents and your feed see “Busy”",
          else: "Others with access see the title and notes"
      }
    />
    <.detail_row
      :if={@detail.notes not in [nil, ""]}
      icon="hero-document-text"
      text={@detail.notes}
    />
    <.detail_row
      :if={@detail.calendar}
      icon="hero-calendar"
      text={@detail.calendar}
      sub={if @detail.kind == "tentative", do: "held by #{@detail.agent}"}
    />
    <%!-- v7 renderDetails, verbatim: a Focus time / Out of office event
         ends with one panel line, below the calendar row (stage 5 review).
         phx-no-format keeps the text node free of surrounding whitespace. --%>
    <p
      :if={@detail[:preset] in ["focus", "ooo"]}
      class="cal-panel"
      data-role="calendar-detail-blocks"
      data-preset={@detail.preset}
      phx-no-format
    >{preset_label(@detail.preset)} · blocks your availability.</p>
    """
  end

  defp detail_body(%{detail: %{kind: "meeting"}} = assigns) do
    ~H"""
    <.detail_row
      icon="hero-video-camera"
      text={"Burrow meeting in #{@detail.space || "Meetings"}"}
      sub={@detail.host && "hosted by #{@detail.host}"}
      data-role="calendar-detail-call"
    />
    <%!-- The same live invite surface as /meetings' detail panel (task
       01a19e7b). There is ONE aside for the lg column and the <lg sheet,
       so one id prefix, distinct from MeetingLive's, keeps the per-row
       CopyToClipboard ids unique. `dropdown={:inline}` is load-bearing:
       `.cal-details` is overflow:hidden and `.cal-dbody` is the scroll
       region, so a floating dropdown would be clipped. No meeting-wide
       invite link: invites are minted per person. --%>
    <%!-- v7 renderDetails: an invitee sees "N invited / names", the same
         row as the owner's own call event (stage 5 review, third pass). --%>
    <.detail_row
      :if={@detail[:invitee_view?] && @detail.invitees != []}
      icon="hero-user-group"
      text={"#{length(@detail.invitees)} invited"}
      sub={Enum.join(@detail.invitees, ", ")}
      data-role="calendar-detail-people"
    />
    <p
      :if={@detail[:invitee_view?]}
      class="m-0 text-xs text-subtle"
      data-role="calendar-detail-people-refusal"
    >
      Only the organiser can add people.
    </p>
    <.rsvp_control :if={@detail[:my_rsvp] && !@detail[:cancelled?]} rsvp={@detail.my_rsvp} />
    <.invite_list
      :if={!@detail[:invitee_view?]}
      mode={:live}
      entries={@detail.invite_entries}
      id_prefix="calendar-detail-invite"
      time_zone={@detail[:time_zone]}
    />
    <div
      :if={!@detail[:invitee_view?] && @invite[:open]}
      data-role="calendar-detail-invite-expansion"
    >
      <.invite_control
        mode={:live}
        id="calendar-detail-invite-control"
        query={@invite.query}
        candidates={@invite.candidates}
        email_option={@invite.email}
        dropdown={:inline}
      />
    </div>
    """
  end

  defp detail_body(%{detail: %{kind: "external"}} = assigns) do
    ~H"""
    <.detail_row
      icon="hero-lock-closed"
      text={"From #{@detail.calendar}"}
      sub="Read-only. Edit it in the source calendar."
    />
    <.detail_row
      icon="hero-calendar"
      text="Blocks your availability"
      sub="Booking-link guests can’t pick this time"
    />
    <p :if={@detail.stale} class="m-0 text-xs font-[550] text-error" role="status">
      Refresh required; availability unknown.
    </p>
    """
  end

  attr(:rsvp, :string, required: true)

  # The viewer's own answer to their invite. The pressed button is the
  # current answer; "invited" means none yet.
  defp rsvp_control(assigns) do
    assigns =
      assign(assigns, :choices, [
        {"accepted", "Accept"},
        {"tentative", "Maybe"},
        {"declined", "Decline"}
      ])

    ~H"""
    <div class="cal-dl" data-role="meeting-rsvp" data-rsvp={@rsvp}>
      <.icon name="hero-envelope-open" class="size-3.5" />
      <span class="min-w-0 flex-1">
        Going?
        <span class="mt-1 flex flex-wrap gap-1.5" role="group" aria-label="Your answer">
          <button
            :for={{value, label} <- @choices}
            type="button"
            class={[if(@rsvp == value, do: primary_btn(), else: ghost_btn())]}
            aria-pressed={to_string(@rsvp == value)}
            data-role="meeting-rsvp-choice"
            data-value={value}
            phx-click="meeting_rsvp"
            phx-value-status={value}
          >
            {label}
          </button>
        </span>
      </span>
    </div>
    """
  end

  attr(:icon, :string, required: true)
  attr(:text, :string, required: true)
  attr(:sub, :string, default: nil)
  attr(:class, :string, default: nil)
  attr(:rest, :global)

  defp detail_row(assigns) do
    ~H"""
    <div class="cal-dl" {@rest}>
      <.icon name={@icon} class="size-3.5" />
      <span class={["min-w-0", @class]}>
        {@text}<small :if={@sub}>{@sub}</small>
      </span>
    </div>
    """
  end

  attr(:detail, :map, required: true)

  defp detail_footer(%{detail: %{kind: "native"}} = assigns) do
    ~H"""
    <.call_link call={@detail[:call]} />
    <button
      type="button"
      class={if call_offered?(@detail[:call]), do: ghost_btn(), else: primary_btn()}
      phx-click="edit"
    >
      {if @detail[:call], do: "Edit event", else: "Edit"}
    </button>
    <button type="button" class={[ghost_btn(), "cal-danger-btn"]} phx-click="delete">Delete</button>
    """
  end

  # Approve / Revert live in Inbox only (task 01a1b8a5 stage 5: every
  # briefing, consent included, stays Inbox-only; v7 excludes inline
  # consent). The hold's details point there instead.
  defp detail_footer(%{detail: %{kind: "tentative"}} = assigns) do
    ~H"""
    <span class="text-xs text-subtle" data-role="calendar-detail-consent-note">
      Approve or revert this hold in Inbox.
    </span>
    <.link navigate={~p"/inbox"} class={primary_btn()} data-role="calendar-detail-open-inbox">
      Open Inbox
    </.link>
    """
  end

  defp detail_footer(%{detail: %{kind: "meeting"}} = assigns) do
    ~H"""
    <.call_link call={@detail[:call]} />
    <.edit_button
      can_edit={@detail[:can_edit] == true}
      variant={:text}
      id="calendar-detail-edit"
    />
    """
  end

  defp detail_footer(%{detail: %{kind: "external"}} = assigns) do
    ~H"""
    <.link patch={~p"/calendar/settings"} class={ghost_btn()}>Manage external calendars</.link>
    """
  end

  defp call_offered?(%{enabled?: true, cancelled?: false}), do: true
  defp call_offered?(_call), do: false

  # ── past events (v7 `[data-past-events]` modal, task 01a1b8a5 stage 4) ─

  attr(:past, :map, required: true)
  attr(:zone, :string, required: true)
  attr(:view, :string, default: "week")

  @doc """
  Past events: the calls the viewer can look back on
  (`Platform.Meetings.PastEvents.page/2`), newest first, a page at a time.
  A row opens its event in the Calendar (`?meeting=<id>`), where the
  details' "After the call" panel holds the records. Production states
  beyond v7: empty, unavailable (no video calls for this viewer) and a
  pager.
  """
  def past_events(assigns) do
    ~H"""
    <div class="cal-sheet-scrim" phx-click="close_past" data-role="past-events-scrim"></div>
    <div
      class="fixed inset-x-0 bottom-0 z-50 flex max-h-[85vh] flex-col rounded-t-2xl border border-edge bg-base-100 shadow-2xl lg:inset-auto lg:left-1/2 lg:top-1/2 lg:w-[560px] lg:-translate-x-1/2 lg:-translate-y-1/2 lg:rounded-2xl"
      role="dialog"
      aria-modal="true"
      aria-labelledby="past-events-title"
      data-role="past-events"
      data-state={@past.state}
    >
      <div class="flex shrink-0 items-center gap-2 border-b border-edge px-4 py-3">
        <div class="min-w-0 flex-1">
          <h2 id="past-events-title" class="m-0 text-base font-[650]">Past events</h2>
          <p class="m-0 text-xs text-subtle">Call records stay attached to their calendar event.</p>
        </div>
        <button type="button" class={icon_btn()} phx-click="close_past" aria-label="Close">
          <.icon name="hero-x-mark" class="size-[18px]" />
        </button>
      </div>
      <div class="min-h-0 flex-1 overflow-y-auto px-2 py-2">
        <p
          :if={@past.state == :unavailable}
          class="m-0 px-2 py-6 text-center text-sm text-subtle"
          data-role="past-events-unavailable"
        >
          Past events need Burrow calls, and calls aren’t available to you. Ask an admin to turn on video calls.
        </p>
        <p
          :if={@past.state == :empty}
          class="m-0 px-2 py-6 text-center text-sm text-subtle"
          data-role="past-events-empty"
        >
          No past calls yet. When a call you can see ends, it appears here with its summary, transcript and recording.
        </p>
        <.link
          :for={row <- @past.rows}
          patch={~p"/calendar?#{%{meeting: row.id}}"}
          class="flex items-start gap-3 rounded-[var(--radius-field)] px-2 py-2.5 hover:bg-base-300"
          data-role="past-event-row"
          data-meeting-id={row.id}
        >
          <.icon name="hero-video-camera" class="mt-0.5 size-4 shrink-0 text-subtle" />
          <span class="min-w-0 flex-1">
            <span class="block truncate text-[13px] font-semibold text-base-content">
              {row.name}
            </span>
            <small class="block text-xs text-subtle">
              {past_when(row, @zone)}<span :if={row.project_path}> · {row.project_path}</span>
            </small>
            <small class="mt-1 flex flex-wrap gap-1.5 text-xs" data-role="past-event-records">
              <span :if={row.status == "cancelled"} class="text-subtle">
                Cancelled · no call records
              </span>
              <span
                :if={row.status != "cancelled"}
                class={if row.summary, do: "text-base-content", else: "text-subtle line-through"}
                data-record={if row.summary, do: "summary", else: "summary-none"}
              >
                Summary
              </span>
              <span :if={row.status != "cancelled"} class="text-subtle" aria-hidden="true">·</span>
              <span
                :if={row.status != "cancelled"}
                class={
                  if row.transcript_id, do: "text-base-content", else: "text-subtle line-through"
                }
                data-record={if row.transcript_id, do: "transcript", else: "transcript-none"}
              >
                Transcript
              </span>
              <span :if={row.status != "cancelled"} class="text-subtle" aria-hidden="true">·</span>
              <span
                :if={row.status != "cancelled"}
                class={
                  if row.recording_url, do: "text-base-content", else: "text-subtle line-through"
                }
                data-record={if row.recording_url, do: "recording", else: "recording-none"}
              >
                Recording
              </span>
            </small>
          </span>
        </.link>
      </div>
      <div class="flex shrink-0 items-center gap-2 border-t border-edge px-4 py-3">
        <.link
          :if={@past.page > 1}
          patch={~p"/calendar?#{%{view: @view, past: 1, past_page: @past.page - 1}}"}
          class={ghost_btn()}
          data-role="past-events-newer"
        >
          Newer
        </.link>
        <.link
          :if={@past.more?}
          patch={~p"/calendar?#{%{view: @view, past: 1, past_page: @past.page + 1}}"}
          class={ghost_btn()}
          data-role="past-events-older"
        >
          Older
        </.link>
        <span class="flex-1"></span>
        <button type="button" class={ghost_btn()} phx-click="close_past">Close</button>
      </div>
    </div>
    """
  end

  defp past_when(%{at: %DateTime{} = at}, zone),
    do: at |> DateTime.shift_zone!(zone) |> Calendar.strftime("%a %-d %b %Y · %H:%M")

  defp past_when(_row, _zone), do: "No date"

  # ── editor (app.js `openEditor`, index.html `.modal`) ──────────────────

  attr(:editor, :map, required: true, doc: "the `:editor` assign (`CalendarLive.Editor`)")
  attr(:where_options, :list, default: [])
  attr(:projects, :list, default: [])
  attr(:user, :any, default: nil)

  @doc """
  The ONE event editor (prototype 01a178d2 v7 app.js `openEditor`, task
  01a1b8a5 stage 2): a 520px modal at `lg`, a bottom sheet below it. New,
  edit, slot, drag, month, mobile and agent drafts all render this from a
  `Platform.Calendar.EventDraft`; there is no Event | Meeting split.

  Production extensions beyond v7, declared as design deviations: all-day
  and custom recurrence (PR #51), Where, the call's Project when Where does
  not name one, the staged-people rows with removed/undo and the
  last-invitee refusal, the per-field "was ..." markers and the "When you
  save" summary for an event with a call record (task 01a1b281).

  DOM contract: the v7 ids as `data-role` (`f-title`, `f-date`, `f-s`,
  `f-e`, `f-type`, `type-help`, `f-people`, `f-call`, `f-rec`, `f-notes`,
  `f-err`, `f-save`), `data-close-modal` on the X and Cancel, `data-del` on
  Delete and `data-vis` on the visibility choices.
  """
  def event_editor(assigns) do
    editor = assigns.editor
    form = editor.form
    all_day? = form[:all_day].value in [true, "true"]
    base = editor.base

    assigns =
      assign(assigns,
        form: form,
        new?: editor.new?,
        all_day?: all_day?,
        repeat: form[:repeat].value || "",
        visibility: form[:visibility].value || "details",
        preset: Editor.preset(editor),
        people?: Editor.people_enabled?(editor),
        call_shown?: Editor.call_shown?(editor),
        call_enabled?: Editor.call_enabled?(editor, assigns.projects),
        call_checked?: Editor.call_checked?(editor),
        project?: Editor.project_needed?(editor) and assigns.projects != [],
        changed: Editor.changed(editor),
        original: editor.original,
        recurring?: not editor.new? and base.recurrence not in [nil, ""],
        custom_label:
          if(base.recurrence not in [nil, "", "FREQ=DAILY", "FREQ=WEEKLY", "FREQ=MONTHLY"],
            do:
              Cal.recurrence_label(%{
                recurrence: base.recurrence,
                starts_at: base.starts_at,
                time_zone: base.time_zone || "Etc/UTC"
              })
          )
      )

    ~H"""
    <div
      id="calendar-editor-scrim"
      class="cal-modal-scrim"
      data-role="calendar-editor-scrim"
      data-covers-tab-bar
      phx-hook="CalendarEditorFocus"
    >
      <.focus_wrap
        id="calendar-editor"
        class="cal-modal"
        role="dialog"
        aria-modal="true"
        aria-labelledby="calendar-editor-title"
        phx-click-away="close_editor"
        data-role="calendar-editor"
        data-source={@editor.base.source}
      >
        <div class="cal-editor-head">
          <h2 id="calendar-editor-title" class="editor-heading">
            {if @new?, do: "New event", else: "Edit event"}
          </h2>
          <button
            type="button"
            class={[icon_btn(), "cal-editor-close"]}
            phx-click="close_editor"
            aria-label="Close event editor"
            data-close-modal
            data-role="calendar-editor-close"
          >
            <.icon name="hero-x-mark" class="size-[18px]" />
          </button>
        </div>
        <.agent_questions :if={@editor.agent} agent={@editor.agent} />
        <.form
          for={@form}
          id="calendar-event-form"
          phx-submit="save"
          phx-change="event_change"
          class="flex flex-col gap-3"
          novalidate
        >
          <input type="hidden" name={@form[:time_zone].name} value={@form[:time_zone].value} />
          <label class="cal-field">
            <span>Title <.was :if={@changed["title"]} text={@original["title"]} /></span>
            <input
              type="text"
              name={@form[:title].name}
              value={@form[:title].value}
              placeholder="What is it?"
              maxlength="300"
              class="cal-input"
              aria-describedby="calendar-event-error"
              aria-invalid={to_string(:title in @editor.invalid)}
              phx-mounted={Phoenix.LiveView.JS.focus()}
              data-role="f-title"
            />
          </label>
          <div class="cal-formgrid">
            <label class="cal-field cal-field-date">
              <span>Date <.was :if={@changed["date"]} text={@original["date"]} /></span>
              <input
                type="date"
                name={@form[:date].name}
                value={@form[:date].value}
                class="cal-input"
                aria-invalid={to_string(:date in @editor.invalid)}
                data-role="f-date"
              />
            </label>
            <%= if @all_day? do %>
              <label class="cal-field cal-field-span">
                Last day<input
                  type="date"
                  name={@form[:end_date].name}
                  value={@form[:end_date].value}
                  class="cal-input"
                  aria-invalid={to_string(:end in @editor.invalid)}
                />
              </label>
            <% else %>
              <%!-- Text, not type="time" (task 01a192d6): PlatformWeb.TimeEntry
                   parses them, so a time with no AM/PM gets "pick AM or PM"
                   instead of posting "" and reading as a missing start. --%>
              <label class="cal-field">
                <span>Start <.was :if={@changed["start"]} text={@original["start"]} /></span>
                <input
                  type="text"
                  inputmode="text"
                  autocomplete="off"
                  placeholder="1:00 PM"
                  name={@form[:start].name}
                  value={@form[:start].value}
                  class="cal-input"
                  aria-invalid={to_string(:start in @editor.invalid)}
                  data-role="f-s"
                />
              </label>
              <label class="cal-field">
                <span>End <.was :if={@changed["end"]} text={@original["end"]} /></span>
                <input
                  type="text"
                  inputmode="text"
                  autocomplete="off"
                  placeholder="1:00 PM"
                  name={@form[:end].name}
                  value={@form[:end].value}
                  class="cal-input"
                  aria-invalid={to_string(:end in @editor.invalid)}
                  data-role="f-e"
                />
              </label>
            <% end %>
          </div>
          <label class="cal-check">
            <input type="hidden" name={@form[:all_day].name} value="false" />
            <input
              type="checkbox"
              name={@form[:all_day].name}
              value="true"
              checked={@all_day?}
              class="cal-checkbox"
            /> All day
          </label>
          <label class="cal-field">
            Type<select name={@form[:preset].name} class="cal-input" data-role="f-type">
            <option
                :for={
                  {label, value} <- [
                    {"Event", "event"},
                    {"Focus time", "focus"},
                    {"Out of office", "ooo"}
                  ]
                }
                value={value}
                selected={@preset == value}
              >
              {label}
            </option>
          </select>
            <span class="cal-hint" data-role="type-help" data-preset={@preset}>
              {type_help(@preset)}
            </span>
          </label>
          <div :if={@people?} data-role="f-people" class="cal-people">
            <.invitees
              staging={@editor}
              kept={Editor.kept(@editor)}
              removed={Editor.removed(@editor)}
              label="People"
              label_class="text-xs font-[550] text-subtle"
              placeholder="Names or email addresses"
              id="calendar-editor-people"
              always_open
            />
            <span
              :if={@people? and @projects == [] and is_nil(@editor.base.meeting_id)}
              class="cal-hint"
              data-role="calendar-editor-people-no-project"
            >
              {Editor.no_project_people()}
            </span>
          </div>
          <label :if={!@people?} class="cal-field" data-role="f-people" data-disabled="true">
            People<input
              type="text"
              class="cal-input"
              placeholder="Names or email addresses"
              disabled
            />
          </label>
          <div :if={@call_shown?} class="cal-field">
            <label class="cal-check" data-role="calendar-editor-call">
              <input
                :if={@call_enabled?}
                type="hidden"
                name={@form[:call_enabled].name}
                value="false"
              />
              <input
                type="checkbox"
                id="calendar-editor-call"
                name={@call_enabled? && @form[:call_enabled].name}
                value="true"
                checked={@call_enabled? and @call_checked?}
                disabled={!@call_enabled?}
                class="cal-checkbox"
                data-role="f-call"
              /> Add a Burrow call
            </label>
            <span
              :if={@people? and !@call_enabled? and @projects == []}
              class="cal-hint"
              data-role="calendar-editor-call-no-project"
            >
              Create a project before adding a Burrow call.
            </span>
          </div>
          <label :if={@project?} class="cal-field" data-role="calendar-editor-call-project">
            Project<select
              name={@form[:call_project].name}
              class="cal-input"
              aria-invalid={to_string(:call_project in @editor.invalid)}
            >
            <option
                :for={project <- @projects}
                value={project.id}
                selected={@form[:call_project].value == project.id}
              >
              {project.name}
            </option>
          </select>
          </label>
          <label class="cal-field">
            Repeat (optional)<select
              name={@form[:repeat].name}
              class="cal-input"
              data-role="f-rec"
              aria-invalid={to_string(:repeat in @editor.invalid)}
            >
            <option
                :for={
                  {label, value} <- [
                    {"Does not repeat", ""},
                    {"Every day", "FREQ=DAILY"},
                    {"Weekly", "FREQ=WEEKLY"},
                    {"Monthly", "FREQ=MONTHLY"},
                    {@custom_label || "Custom…", "custom"}
                  ]
                }
                value={value}
                selected={@repeat == value}
              >
              {label}
            </option>
          </select>
            <span :if={@recurring?} class="cal-hint">Changes apply to every occurrence.</span>
          </label>
          <div :if={@repeat == "custom"} class="cal-formgrid" data-role="calendar-custom-repeat">
            <label class="cal-field">
              Every<input
                type="number"
                min="1"
                max="365"
                name={@form[:custom_interval].name}
                value={@form[:custom_interval].value}
                class="cal-input"
              />
            </label>
            <label class="cal-field">
              Period<select name={@form[:custom_frequency].name} class="cal-input">
              <option
                  :for={
                    {label, value} <- [{"Days", "DAILY"}, {"Weeks", "WEEKLY"}, {"Months", "MONTHLY"}]
                  }
                  value={value}
                  selected={@form[:custom_frequency].value == value}
                >
                {label}
              </option>
            </select>
            </label>
            <label class="cal-field">
              Times (optional)<input
                type="number"
                min="1"
                max="10000"
                name={@form[:custom_count].name}
                value={@form[:custom_count].value}
                class="cal-input"
              />
            </label>
            <label class="cal-field cal-field-full">
              Last date (optional)<input
                type="date"
                name={@form[:custom_until].name}
                value={@form[:custom_until].value}
                class="cal-input"
              />
            </label>
          </div>
          <div class="cal-field">
            Visibility
            <div class="cal-visopt" role="radiogroup" aria-label="Visibility">
              <label
                :for={
                  {value, vis, label, note} <- [
                    {"busy", "busy", "Busy only",
                     "Others, agents and your iCal feed just see “Busy”."},
                    {"details", "full", "Full details", "People with access see the title and notes."}
                  ]
                }
                class="relative"
                data-vis={vis}
              >
                <input
                  type="radio"
                  name={@form[:visibility].name}
                  value={value}
                  checked={@visibility == value}
                  class="sr-only"
                />
                {label}<small>{note}</small>
              </label>
            </div>
          </div>
          <label :if={length(@where_options) > 1} class="cal-field">
            Where<select name={@form[:where].name} class="cal-input">
            <option
                :for={{label, value} <- @where_options}
                value={value}
                selected={@form[:where].value == value}
              >
              {label}
            </option>
          </select>
          </label>
          <label class="cal-field">
            <span>Notes <.was :if={@changed["description"]} text="edited" bare /></span><textarea
              name={@form[:description].name}
              placeholder="Optional"
              maxlength="10000"
              class="cal-input"
              data-role="f-notes"
            >{@form[:description].value}</textarea>
          </label>
          <.summary :if={@editor.preview} preview={@editor.preview} />
          <p id="calendar-event-error" class="cal-err" role="alert" data-role="f-err">
            {@editor.error}
          </p>
          <div class="cal-ft">
            <button
              :if={!@new? and @editor.deletable?}
              type="button"
              class={[ghost_btn(), "cal-danger-btn cal-ft-btn mr-auto"]}
              phx-click="delete"
              data-del
              data-role="calendar-editor-delete"
            >
              Delete
            </button>
            <button
              type="button"
              class={[ghost_btn(), "cal-ft-btn"]}
              phx-click="close_editor"
              data-close-modal
              data-role="calendar-editor-cancel"
            >
              Cancel
            </button>
            <button
              type="submit"
              class={[primary_btn(), "cal-ft-btn disabled:opacity-50"]}
              disabled={Editor.unresolved(@editor) != []}
              data-role="f-save"
            >
              {if @new?, do: "Create event", else: "Save"}
            </button>
          </div>
        </.form>
      </.focus_wrap>
    </div>
    """
  end

  defp preset_label("focus"), do: "Focus time"
  defp preset_label("ooo"), do: "Out of office"

  @doc "The v7 `#type-help` line for a preset, verbatim."
  def type_help("focus"), do: "Focus time · blocks bookings, with no call."

  def type_help("ooo"),
    do:
      "Out of office · blocks bookings. Existing events are kept; no invitations are declined automatically."

  def type_help(_event),
    do: "People and a call are optional. This event blocks your availability."

  # ── Calendar settings page (app.js `renderSettings`) ───────────────────

  attr(:feed_url, :string, default: nil)
  attr(:feed_old, :string, default: nil)
  attr(:feed_exists?, :boolean, default: false)
  attr(:feed_modal, :boolean, default: false)
  attr(:subscriptions, :list, default: [])
  attr(:calendars_shown, :map, default: %{})
  attr(:ext_error, :string, default: nil)
  attr(:ext_url, :string, default: nil)
  attr(:ext_label, :string, default: nil)
  attr(:agent_rows, :list, default: [])
  attr(:agent_choices, :list, default: [])
  attr(:grant_form, :any, required: true)

  @doc """
  `/calendar/settings`: the v4 page's three panels, Private iCal feed,
  External calendars and Agents with calendar access (task 01a18d9f
  stage 3). PR #51's per-agent permission editor stays under the agents,
  styled as v4 setrows (declared).
  """
  def settings_page(assigns) do
    ~H"""
    <div class="cal-page" data-role="calendar-settings-page">
      <h2>Calendar settings</h2>
      <div class="cal-panel" data-role="settings-feed">
        <h3>Private iCal feed</h3>
        <p>
          Subscribe from Apple Calendar, Google or Outlook. Anyone with this URL can read your events, so treat it like a password.
        </p>
        <div class="cal-feed">
          <%= if @feed_url do %>
            <code id="feed-url">{@feed_url}</code>
            <button
              id="calendar-copy-feed"
              type="button"
              class={ghost_btn()}
              phx-hook="CopyToClipboard"
              data-clipboard-text={@feed_url}
              phx-click="copied"
            >
              <.icon name="hero-document-duplicate" class="size-3.5" />Copy
            </button>
          <% else %>
            <code id="feed-url">{PlatformWeb.Endpoint.url()}/calendar/feed/••••••.ics</code>
            <button type="button" class={ghost_btn()} phx-click="confirm_rotate">
              Make a new URL
            </button>
          <% end %>
          <button
            type="button"
            class={[ghost_btn(), "cal-danger-btn"]}
            phx-click="confirm_rotate"
            data-role="feed-revoke"
          >
            Revoke
          </button>
        </div>
        <p :if={@feed_old} class="cal-hint !mb-0 !mt-2" data-role="feed-old">
          Old URL …/{@feed_old}….ics was revoked and has stopped working. Re-subscribe with the new one.
        </p>
      </div>

      <div class="cal-panel" data-role="settings-external">
        <h3>External calendars</h3>
        <p>
          Added by iCal URL and read-only. Their events show hatched and block your availability on booking links.
        </p>
        <div :for={sub <- @subscriptions} class="cal-setrow" id={"external-calendar-#{sub.id}"}>
          <i class="cal-sw cal-k-external !size-[22px]"></i>
          <span class="min-w-0 flex-1">
            {sub.name}
            <span class="cal-pill"><.icon name="hero-lock-closed" class="size-3" />Read-only</span>
            <small class="truncate cal-mono">{masked_url(sub)}</small>
            <small :if={sub.error} class="!text-error">{sub.error}</small>
            <small :if={is_nil(sub.error) and Platform.Calendar.Subscriptions.complete?(sub)}>
              Synced {synced(sub.refreshed_at)} · blocks availability
            </small>
            <small
              :if={is_nil(sub.error) and not Platform.Calendar.Subscriptions.complete?(sub)}
              class="!text-warning"
              data-role="ext-skipped"
            >
              Synced {synced(sub.refreshed_at)} · {skipped_text(sub.skipped_count)} · availability unknown
            </small>
          </span>
          <button
            type="button"
            class="cal-switch"
            role="switch"
            aria-checked={
              to_string(PlatformWeb.CalendarLive.shown?(@calendars_shown, "ext:" <> sub.id))
            }
            aria-label={"Show #{sub.name}"}
            phx-click="toggle_calendar"
            phx-value-key={"ext:" <> sub.id}
          >
          </button>
          <button
            type="button"
            class={ghost_btn()}
            phx-click="remove_external"
            phx-value-id={sub.id}
          >
            Remove
          </button>
        </div>
        <form id="external-calendar-form" phx-submit="add_external" class="cal-addrow" novalidate>
          <label class="cal-field flex-1">
            Add by iCal URL<input
              name="url"
              value={@ext_url}
              placeholder="https://… or webcal://… .ics"
              autocomplete="off"
              class="cal-input"
              aria-invalid={to_string(!!@ext_error)}
              aria-describedby="ext-err"
            />
          </label>
          <label class="cal-field cal-addrow-label">
            Label (optional)<input
              name="label"
              value={@ext_label}
              placeholder="e.g. Work"
              maxlength="100"
              class="cal-input"
            />
          </label>
          <button type="submit" class={[primary_btn(), "lg:mt-[22px] !h-[38px]"]}>
            Add calendar
          </button>
        </form>
        <p id="ext-err" class="cal-err" role="alert">{@ext_error}</p>
      </div>

      <div class="cal-panel" data-role="settings-agents">
        <h3>Agents with calendar access</h3>
        <p>
          Each grant is per agent. Revoking one stops that agent reading your calendar and removes any hold it is still waiting on.
        </p>
        <div
          :for={%{grant: grant, agent: agent} <- @agent_rows}
          class="cal-setrow"
          data-agent={agent.id}
        >
          <PlatformWeb.AvatarComponents.agent_avatar
            name={agent.name}
            avatar_url={agent.avatar_url}
            size="sm"
          />
          <span class="min-w-0 flex-1">
            <b>{agent.name}</b>
            <span :if={agent_role(agent)} class="text-xs text-subtle">· {agent_role(agent)}</span>
            <small>
              {if grant.revoked_at,
                do: "Revoked · no calendar access",
                else:
                  "#{grant_summary(grant)} · granted #{Calendar.strftime(grant.inserted_at, "%b %-d")}"}
            </small>
          </span>
          <button
            :if={is_nil(grant.revoked_at)}
            id={"calendar-revoke-agent-#{agent.id}"}
            type="button"
            class={[ghost_btn(), "cal-danger-btn"]}
            phx-click="revoke_agent"
            phx-value-id={agent.id}
          >
            Revoke
          </button>
          <button
            :if={grant.revoked_at}
            id={"calendar-grant-again-#{agent.id}"}
            type="button"
            class={ghost_btn()}
            phx-click="grant_again"
            phx-value-id={agent.id}
          >
            Grant again
          </button>
        </div>
        <.form
          :if={@agent_choices != []}
          for={@grant_form}
          id="calendar-agent-grant-form"
          phx-submit="grant_agent"
          class="cal-grant-editor"
        >
          <label class="cal-field">
            Change what an agent may do<select
              name={@grant_form[:agent_id].name}
              class="cal-input"
              phx-change="choose_grant_agent"
            >
              <option
                :for={agent <- @agent_choices}
                value={agent.id}
                selected={agent.id == @grant_form[:agent_id].value}
              >
                {agent.name}
              </option>
            </select>
          </label>
          <label
            :for={
              {field, label, note} <- [
                {:read, "Read free/busy", "See when you are busy"},
                {:read_private, "Read event details", "Titles and notes, including busy-only events"},
                {:create, "Add tentative holds", "Each one appears on your calendar as a hold"},
                {:move, "Move events", "Propose a new time for an event"},
                {:preapprove, "Preapprove changes", "Holds and moves skip your OK in Inbox"}
              ]
            }
            class="cal-setrow cursor-pointer"
          >
            <span class="min-w-0 flex-1">{label}<small>{note}</small></span>
            <input type="hidden" name={@grant_form[field].name} value="false" />
            <input
              type="checkbox"
              id={"grant_#{field}"}
              name={@grant_form[field].name}
              value="true"
              checked={@grant_form[field].value in [true, "true"]}
              class="cal-checkbox"
            />
          </label>
          <button type="submit" class={[primary_btn(), "self-start"]}>Save access</button>
        </.form>
      </div>
    </div>

    <div :if={@feed_modal} class="cal-modal-scrim" data-role="feed-modal" data-covers-tab-bar>
      <.focus_wrap
        id="calendar-feed-modal"
        class="cal-modal"
        role="dialog"
        aria-modal="true"
        aria-labelledby="feed-modal-title"
        phx-click-away="cancel_rotate"
        phx-window-keydown="cancel_rotate"
        phx-key="Escape"
      >
        <h2 id="feed-modal-title">Revoke this feed URL?</h2>
        <p class="m-0 text-[13px] text-subtle">
          Apps subscribed with it stop updating right away. You get a new private URL to re-subscribe with.
        </p>
        <div class="cal-ft">
          <button type="button" class={ghost_btn()} phx-click="cancel_rotate">Cancel</button>
          <button type="button" class={primary_btn()} phx-click="rotate_feed">
            Revoke and make a new URL
          </button>
        </div>
      </.focus_wrap>
    </div>
    """
  end

  # The subscription URL is a bearer secret (Subscription.url is an
  # EncryptedBinary with redact: true), so only scheme and host show.
  defp masked_url(%{url: url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when is_binary(host) -> "#{scheme}://#{host}/••••••"
      _ -> "••••••"
    end
  end

  defp masked_url(_), do: "••••••"

  @doc "How many events a partial external calendar left out, in words."
  def skipped_text(1), do: "1 event couldn't be read"
  def skipped_text(n), do: "#{n} events couldn't be read"

  defp synced(nil), do: "not yet"

  defp synced(at) do
    seconds = DateTime.diff(DateTime.utc_now(), at)

    cond do
      seconds < 60 -> "just now"
      seconds < 3600 -> "#{div(seconds, 60)} min ago"
      seconds < 86_400 -> "#{div(seconds, 3600)} h ago"
      true -> "#{div(seconds, 86_400)} days ago"
    end
  end

  defp agent_role(%{metadata: %{"role" => role}}) when is_binary(role) and role != "", do: role
  defp agent_role(_), do: nil

  @doc "`Read free/busy, add tentative holds (each one needs your OK)` from a grant's flags."
  def grant_summary(grant) do
    reads =
      cond do
        grant.read_private -> ["Read event details"]
        grant.read -> ["Read free/busy"]
        true -> []
      end

    writes =
      if(grant.create, do: ["add tentative holds"], else: []) ++
        if(grant.move, do: ["move events"], else: [])

    text =
      (reads ++ writes)
      |> Enum.join(", ")
      |> then(fn
        "" -> "No permissions"
        <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest
      end)

    cond do
      writes == [] -> text
      grant.preapprove -> text <> " (preapproved)"
      true -> text <> " (each one needs your OK)"
    end
  end
end
