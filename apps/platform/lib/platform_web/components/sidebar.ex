defmodule PlatformWeb.Components.Sidebar do
  @moduledoc """
  The desktop shell's sidebar (Burrow redesign 22, stage 1): at `lg` and up
  the shell is sidebar | main. It replaces the desktop icon rail, its
  collapse control and the utility bar at `lg`. Spec: master-desktop.html
  (`#side`, L569-590).

  ## Rows: the person's four, then More

  The top group is the person's first four destinations
  (`IconRail.desktop_rail_destinations/2`: Chat, Calendar, Inbox, Tasks
  with nothing saved), the same four as the phone bar's tabs. Then a "More"
  label, then `IconRail.desktop_more_rows/3`: everything after the four, in
  the person's order (`Platform.Navigation`). An extension's row arrives
  through `Platform.Extensions.rail_items/0` without core naming the
  extension, and can be one of the four. A module the actor may not open
  leaves no gap. `rows/3` is that list.

  What rides a row follows the row wherever it is drawn: Inbox carries its
  count badge (`IconRail.inbox_badge/1`, the phone tab's badge on the row's
  icon: 1-9, then 9+, nothing at 0), Chat its unread count, Calendar the
  live-call dot. A person who hid Inbox has no Inbox row and so no badge
  here.

  Skills is drawn as the child of Agents when it comes directly after it in
  the same group (`IconRail.child_keys/1` reads the order as drawn):
  indented, with a smaller icon, same paint and focus ring. Moved away from
  Agents, or without an Agents row, it is an ordinary row. Nothing stores
  that relation. Experiments is not a row: it is under Settings > Admin,
  and Settings is the current row on it.

  Beside the "More" label sits "Customize", a link to the screen where the
  person arranges all of this (`PlatformWeb.SettingsLive.Navigation`).

  The current row is `IconRail.more_sheet_current_key/2` over every row, so
  the longest-prefix rule decides (`/control/usage` is Settings, not
  Agents), and Settings is current on `IconRail.settings_paths/0`.

  ## Brand row

  The mark, the install's name and, at the right end, `#cmdk-btn`
  (rung 23 stage 3): a 34px round icon button that pushes `palette_open` to
  the shell's `PlatformWeb.CommandPaletteLive` (`#command-palette`).

  ## Footer

  Settings, the theme mode row (`#mode-toggle`), the "Names masked" chip
  while masked, and the user row, which links `/settings` (where Sign out
  lives). The mode row flips light/dark through the theme picker's own
  path: `window.burrowTheme.apply/1`, then `set_theme` (the `ModeToggle`
  hook). Presets stay in Settings > Appearance, whose Theme row opens the
  picker popover rendered here, beside the mode row. Under the user row, the
  `#sidebar-cmdk-hint` line: "⌘K jump · Esc close".

  ## Paint

  Rest rows are `text-subtle`; hover (`lg:hover:`, the surface is desktop
  only) and current are `bg-base-300 text-base-content`; current also
  carries a 3px `bg-primary` bar at the row's left (`.sidebar-row`'s
  `::before` in app.css). Widths come from `--sidebar-width` (app.css):
  220px, 200px at or below 1100px.
  """
  use Phoenix.Component
  use PlatformWeb, :verified_routes

  import PlatformWeb.CoreComponents, only: [icon: 1]
  import PlatformWeb.AvatarComponents, only: [human_avatar: 1]
  import PlatformWeb.Components.ThemePicker, only: [theme_picker: 1]
  import PlatformWeb.Components.MaskNamesChip, only: [mask_names_chip: 1]
  import PlatformWeb.Components.InstallSwitch, only: [install_switch: 1]

  alias Phoenix.LiveView.JS
  alias Platform.Accounts
  alias PlatformWeb.Components.IconRail

  attr :gaming, :boolean, default: false
  attr :current_path, :string, default: "/"
  attr :root_user, :boolean, default: false, doc: "legacy filter, used only without a Scope"
  attr :access_scope, :any, default: nil, doc: "the actor's `%Platform.Access.Scope{}`"
  attr :inbox_unread_count, :integer, default: 0
  attr :chat_unread_count, :integer, default: 0
  attr :meeting_active, :boolean, default: false, doc: "true while a call is live"
  attr :brand_name, :string, default: "", doc: "the install's app name; the mark's alt"
  attr :current_user, :any, default: nil, doc: "the viewer's display name"
  attr :user, :any, default: nil, doc: "the viewer's `%User{}` (avatar, theme preference)"
  attr :org_name, :string, default: nil, doc: "the viewer's org; the user row's small line"
  attr :theme_picker_open, :boolean, default: false

  attr :org_themes, :list,
    default: [],
    doc: "the published org themes the viewer can see, for the picker"

  attr :masked?, :boolean, default: false
  attr :mask_until, :any, default: nil
  attr :mask_zone, :string, default: nil
  attr :connected?, :boolean, default: false
  attr :mask_chip_open, :boolean, default: false

  def sidebar(assigns) do
    {tabs, more} =
      rows(assigns[:access_scope], Map.get(assigns, :root_user, false), assigns[:user])

    {tabs, more} =
      if assigns.gaming do
        Enum.split_with(tabs ++ more, &(&1.key in [:chat, :voice, :tasks, :meetings]))
      else
        {tabs, more}
      end

    resolved = resolved_mode(assigns[:user])

    assigns =
      assigns
      |> assign(:tabs, tabs)
      |> assign(:more, more)
      |> assign(:child_keys, IconRail.child_keys(tabs) ++ IconRail.child_keys(more))
      |> assign(
        :current_key,
        IconRail.more_sheet_current_key(tabs ++ more, IconRail.nav_path(assigns.current_path))
      )
      |> assign(:chat_badge, IconRail.chat_badge_text(assigns.chat_unread_count))
      |> assign(:resolved_mode, resolved)
      |> assign(:name, display_name(assigns[:current_user], assigns[:user]))

    ~H"""
    <aside
      id="sidebar"
      class="sidebar hidden lg:flex w-[var(--sidebar-width)] shrink-0 min-h-0 flex-col gap-0.5 border-r border-edge bg-base-200 px-2 py-3"
      aria-label="Sidebar"
      data-sidebar
    >
      <div
        id="sidebar-brand"
        class="flex h-9 shrink-0 items-center gap-2 px-2 pb-1"
        data-role="sidebar-brand"
      >
        <%!-- Task 01a1ccd4 stage 3: the install switcher replaces the bare
             mark + name, the same component as the phone top bar's
             #native-install-switch (canvas 01a1cd29-e313). --%>
        <.install_switch
          id="sidebar-install-switch"
          variant={:sidebar}
          brand_name={@brand_name}
          current_unread={@chat_unread_count}
        />
        <span class="flex-1"></span>
        <%!-- masters #cmdk-btn (L570, .icon-btn L65): opens the palette
             mounted once in the shell (CommandPaletteLive, #command-palette). --%>
        <button
          id="cmdk-btn"
          type="button"
          title="Jump anywhere (⌘K)"
          aria-label="Command palette"
          phx-click={JS.push("palette_open", target: "#command-palette")}
          class="inline-flex size-[34px] shrink-0 items-center justify-center rounded-full text-subtle lg:hover:bg-base-300 lg:hover:text-base-content focus-visible-ring"
        >
          <.icon name="hero-magnifying-glass" class="size-4" />
        </button>
      </div>

      <PlatformWeb.Components.GamingShell.modes :if={@gaming} mode="create" />

      <nav
        id="sidebar-nav"
        class="-mx-2 flex min-h-0 flex-1 flex-col gap-0.5 overflow-y-auto px-2"
        aria-label="Main navigation"
      >
        <%!-- The person's four, set apart by a light bracket (direction
             canvas 01a2aa49): the same four the phone bar shows. The game
             dock keeps its plain rows. --%>
        <div
          :if={@tabs != []}
          class={[
            "flex shrink-0 flex-col gap-0.5",
            !@gaming && "-mx-[5px] rounded-box border border-edge p-1"
          ]}
          role="group"
          aria-label={if @gaming, do: "Workspace", else: "Your four"}
          data-role="sidebar-four"
        >
          <div
            :if={!@gaming}
            class="px-2 pt-0.5 text-xs text-subtle"
            data-role="sidebar-four-label"
            aria-hidden="true"
          >
            Your four
          </div>
          <.nav_row
            :for={dest <- @tabs}
            dest={dest}
            icon={IconRail.tab_icon(dest, false)}
            icon_url={if !IconRail.tab_icon?(dest.key), do: Map.get(dest, :icon_url)}
            {row_state(assigns, dest)}
          />
        </div>

        <%!-- The divider between the four and the rest is this line's top
             border. "Customize" opens the screen where the person arranges
             their own navigation (`SettingsLive.Navigation`); it is there
             even when nothing is left for More. --%>
        <div
          :if={!@gaming}
          class="mt-2 flex shrink-0 items-center border-t border-edge px-2 pt-3 pb-1 text-xs text-subtle"
          data-role="sidebar-more-head"
        >
          <span
            :if={@more != []}
            class="font-[650] uppercase tracking-[.08em]"
            data-role="sidebar-more-label"
          >
            More
          </span>
          <.link
            navigate={PlatformWeb.SettingsLive.Navigation.path()}
            class="ml-auto rounded-box px-1 lg:hover:text-base-content focus-visible-ring"
            data-role="sidebar-customize"
          >
            Customize
          </.link>
        </div>

        <.nav_row
          :for={dest <- @more}
          :if={!@gaming}
          dest={dest}
          icon={IconRail.dest_hero_icon(dest)}
          icon_url={Map.get(dest, :icon_url)}
          {row_state(assigns, dest)}
        />
        <details
          :if={@gaming && @more != []}
          id="gaming-more-modules"
          class="cg-module-more"
          open={Enum.any?(@more, &(&1.key == @current_key))}
        >
          <summary>More<.icon name="hero-chevron-down" class="size-4" /></summary>
          <.nav_row
            :for={dest <- @more}
            dest={dest}
            icon={IconRail.dest_hero_icon(dest)}
            icon_url={Map.get(dest, :icon_url)}
            {row_state(assigns, dest)}
          />
        </details>
      </nav>

      <div class="flex shrink-0 flex-col gap-0.5 pt-2">
        <.row
          dest={%{key: :settings, label: "Settings", path: ~p"/settings"}}
          icon="hero-cog-6-tooth"
          current?={@current_key == :settings}
        />

        <div :if={!@gaming} class="relative">
          <button
            id="mode-toggle"
            type="button"
            phx-hook="ModeToggle"
            data-resolved={@resolved_mode}
            class="sidebar-row focus-visible-ring text-subtle lg:hover:bg-base-300 lg:hover:text-base-content"
          >
            <%!-- The crescent is masters' own glyph (L588), inline: the
                 heroicon's class name is a token the install-identity guard
                 denies on every rendered page
                 (install_identity_rendered_pages_test.exs). --%>
            <svg
              data-mode-icon="dark"
              class={["size-[18px] shrink-0", @resolved_mode != "dark" && "hidden"]}
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="1.8"
              stroke-linecap="round"
              stroke-linejoin="round"
              aria-hidden="true"
            >
              <path d="M12 3a9 9 0 1 0 9 9c0-.5 0-1-.1-1.4A5.5 5.5 0 0 1 13.4 3.1C13 3 12.5 3 12 3z" />
            </svg>
            <span
              data-mode-icon="light"
              class={["hero-sun size-[18px] shrink-0", @resolved_mode == "dark" && "hidden"]}
              aria-hidden="true"
            >
            </span>
            <span id="mode-label" data-mode-label class="min-w-0 truncate">
              {mode_label(@resolved_mode)}
            </span>
          </button>
          <.theme_picker open={@theme_picker_open} user={@user} org_themes={@org_themes} />
        </div>

        <div :if={@masked?} class="px-1 py-2.5">
          <.mask_names_chip
            id_prefix="sidebar-mask-names"
            popover_class="left-0 bottom-full mb-1"
            masked?={@masked?}
            until={@mask_until}
            zone={@mask_zone}
            connected?={@connected?}
            open={@mask_chip_open}
          />
        </div>

        <.link
          id="sidebar-user"
          navigate={~p"/settings"}
          class="flex items-center gap-2 rounded-field p-2 text-sm text-base-content lg:hover:bg-base-300 focus-visible-ring"
          data-nav-label="Settings"
        >
          <.human_avatar
            name={@name}
            avatar_url={Map.get(@user || %{}, :avatar_url)}
            seed={Map.get(@user || %{}, :id) || @name}
            size="sm"
          />
          <span class="min-w-0">
            <b class="block truncate font-semibold" data-role="sidebar-user-name">{@name}</b>
            <small
              :if={is_binary(@org_name) and @org_name != ""}
              class="block truncate text-xs text-subtle"
              data-role="sidebar-user-org"
            >
              {@org_name}
            </small>
          </span>
        </.link>

        <%!-- masters .side .ck (L590, CSS L46; kbd CSS L25). The kbd is
             text-xs, not masters' 11px: subtle text under 12px is frozen
             (subtle_text_ratchet_test.exs, ADR 0050). --%>
        <div
          id="sidebar-cmdk-hint"
          data-role="sidebar-cmdk-hint"
          class="flex items-center gap-1.5 px-2 py-1 text-xs text-subtle"
        >
          <kbd class={kbd_class()}>⌘K</kbd> jump · <kbd class={kbd_class()}>Esc</kbd> close
        </div>
      </div>
    </aside>
    """
  end

  # What a row carries besides its icon and label, wherever it is drawn:
  # current, child of the row before it, and the count or dot that follows
  # the destination (Inbox, Chat, Calendar).
  defp row_state(assigns, dest) do
    %{
      current?: dest.key == assigns.current_key,
      child?: dest.key in assigns.child_keys,
      inbox_count: if(dest.key == :inbox, do: assigns.inbox_unread_count),
      chat_badge: if(dest.key == :chat, do: assigns.chat_badge),
      chat_unread_count: assigns.chat_unread_count,
      live_call?: dest.key == :calendar and assigns.meeting_active
    }
  end

  attr :dest, :map, required: true
  attr :icon, :string, required: true
  attr :icon_url, :string, default: nil
  attr :current?, :boolean, default: false
  attr :child?, :boolean, default: false
  attr :inbox_count, :any, default: nil
  attr :chat_badge, :any, default: nil
  attr :chat_unread_count, :any, default: 0
  attr :live_call?, :boolean, default: false

  defp nav_row(assigns) do
    ~H"""
    <.row
      dest={@dest}
      icon={@icon}
      icon_url={@icon_url}
      current?={@current?}
      child?={@child?}
      inbox_count={@inbox_count}
    >
      <span
        :if={@chat_badge}
        id="chat-badge"
        data-role="chat-badge"
        class="ml-auto inline-flex h-[18px] min-w-[18px] shrink-0 items-center justify-center rounded-full bg-primary px-[5px] text-xs font-bold leading-none tabular-nums text-primary-content"
        aria-label={"#{@chat_unread_count} unread messages"}
      >
        {@chat_badge}
      </span>
      <%!-- The live-call dot rode the Meetings row until that row was
           retired (task 01a1b8a5 stage 4); calls are Calendar events
           now, so it rides Calendar. --%>
      <span
        :if={@live_call?}
        data-role="live-call-dot"
        class="ml-auto size-[7px] shrink-0 rounded-full bg-success"
        title="live call"
      >
      </span>
    </.row>
    """
  end

  defp kbd_class, do: "rounded border border-edge px-[5px] font-mono text-xs text-subtle"

  attr :dest, :map, required: true
  attr :icon, :string, required: true
  attr :icon_url, :string, default: nil, doc: "a runtime plugin's own SVG (ADR 0065)"
  attr :current?, :boolean, default: false

  attr :child?, :boolean,
    default: false,
    doc: "drawn under the row before it: indented, smaller icon (`IconRail.child_keys/1`)"

  attr :inbox_count, :any,
    default: nil,
    doc: "set on the Inbox row only: its count badge and its 'Inbox, N need you' name"

  slot :inner_block

  defp row(assigns) do
    ~H"""
    <.link
      navigate={@dest.path}
      class={[
        "sidebar-row focus-visible-ring",
        @child? && "sidebar-row--child",
        if(@current?,
          do: "sidebar-row--current bg-base-300 text-base-content",
          else: "text-subtle lg:hover:bg-base-300 lg:hover:text-base-content"
        )
      ]}
      data-destination={@dest.key}
      data-module-id={@dest.key}
      data-nav-label={@dest.label}
      data-nav-child={@child? && "true"}
      aria-label={@inbox_count && IconRail.inbox_aria_label(@dest.label, @inbox_count)}
      aria-current={if @current?, do: "page"}
    >
      <span class="icon-badge-anchor">
        <IconRail.dest_icon
          dest={%{hero_icon: @icon, icon_url: @icon_url}}
          class={if @child?, do: "size-[14px] shrink-0", else: "size-[18px] shrink-0"}
        />
        <IconRail.inbox_badge :if={@inbox_count} id_prefix="inbox-badge" count={@inbox_count} />
      </span>
      <span class="min-w-0 truncate">{@dest.label}</span>
      {render_slot(@inner_block)}
    </.link>
    """
  end

  @doc """
  The sidebar's rows for an actor: `{top_group, more_rows}`, the person's
  first four and the rest (`IconRail.navigation/2`). With a Scope both are
  filtered through it; without one they are unfiltered, as the phone's are.
  `user` is the viewer's `%User{}`; nil is "nothing saved".
  """
  @spec rows(Platform.Access.Scope.t() | nil, boolean(), term()) :: {[map()], [map()]}
  def rows(scope, _root_user, user \\ nil) do
    %{four: four, rest: rest} = IconRail.navigation(scope, user)
    {four, rest}
  end

  @doc "The keys `rows/3` renders, in order (top group, then More rows)."
  @spec row_keys(Platform.Access.Scope.t() | nil, boolean(), term()) :: [atom()]
  def row_keys(scope, root_user, user \\ nil) do
    {tabs, more} = rows(scope, root_user, user)
    Enum.map(tabs ++ more, & &1.key)
  end

  @doc """
  The mode row's label for a resolved mode: it names the mode a click turns
  ON, so a dark page reads "Light mode".
  """
  @spec mode_label(String.t()) :: String.t()
  def mode_label("light"), do: "Dark mode"
  def mode_label(_dark), do: "Light mode"

  # The server cannot resolve "system"; it paints as dark, as the picker's
  # first frame does, and the ModeToggle hook repaints from the page's
  # resolved theme on mount and after every patch.
  @doc "The mode the server paints first: \"light\" or \"dark\" (system paints dark)."
  @spec resolved_mode(term()) :: String.t()
  def resolved_mode(user) do
    # Only the mode is read, and the mode never depends on which org presets
    # are visible, so no visible set is fetched (an empty one is passed).
    case Accounts.theme_preference(user, []) do
      %{"mode" => "light"} -> "light"
      _ -> "dark"
    end
  end

  defp display_name(name, _user) when is_binary(name) and name != "", do: name
  defp display_name(_, %{name: name}) when is_binary(name) and name != "", do: name
  defp display_name(_, _), do: "Account"
end
