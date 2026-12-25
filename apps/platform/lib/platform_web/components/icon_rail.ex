defmodule PlatformWeb.Components.IconRail do
  @moduledoc """
  The shell's canonical destination list and the phone tab bar.

  One render function and the list every navigation surface reads:

    * `bottom_rail/1` — mobile tab bar (<`lg` breakpoint). Link tabs for
                       the person's first four destinations (`navigation/2`;
                       Chat, Calendar, Inbox, Tasks with nothing saved,
                       filtered by Scope) plus a More button that fires
                       `phx-click="open_more_sheet"` (`close_more_sheet`
                       while the sheet is open). The Inbox tab carries
                       the count badge, `inbox_badge/1`: 1-9, then 9+, and
                       nothing at 0; when Inbox is one of the More rows
                       instead, the More tab carries the same badge.
    * `inbox_badge/1` — the one Inbox count badge, drawn on Inbox wherever
                       it is: a phone tab, a More row, a desktop sidebar
                       row (design canvas 01a1b674).
    * `navigation/2` — the person's lists: what they may see (the Scope
      filter, the module switches) put through `Platform.Navigation.resolve/2`
      with what they saved. Every surface draws from it.
    * `tab_destinations/2` and `more_sheet_rows/3` — the bar's link tabs (the
      person's first four) and the More sheet's rows (the rest).
    * `desktop_rail_destinations/2` and `desktop_more_rows/3` — the desktop
      sidebar's (`PlatformWeb.Components.Sidebar`) rows: the same four as
      its top group, then the same rest under "More". Phone and desktop
      draw one order.

  Active state uses segment-boundary longest-prefix matching against
  `current_path` (`active_destination_key/2`), so a nested route
  (`/chat/:slug`, `/tasks/:id`, `/org_memory/*file_key`) lights its parent;
  among overlapping prefixes the longest path wins (`/admin/prompts` is
  Prompts, not Admin).

  No navigation surface carries `push_permission` state: `ShellLive`'s
  `:push_permission` assign feeds `/inbox` (`PlatformWeb.Components.NotificationState`)
  and the chat banner.

  ## Single-source-of-truth architecture

  Every surface consumes the same `destinations/1` list. The list carries the
  hero icon name, label, path, cluster, and a `root_only?` flag. Admin and
  Prompts are `root_only?: true`; consumers filter through `rail_filter/2`.
  `:cluster` is descriptive data an extension's rail item also carries
  (`Platform.Extension`); no render reads it since the icon rail went.
  """

  use Phoenix.Component
  use PlatformWeb, :verified_routes

  import PlatformWeb.CoreComponents, only: [icon: 1]

  alias Platform.Access
  alias Platform.Access.Scope

  @doc """
  Mobile tab bar. Hidden at the `lg` breakpoint and above.

  Link tabs for the person's first four destinations (`tab_destinations/2`:
  Chat, Calendar, Inbox, Tasks with nothing saved; with fewer than four
  there are fewer cells, and they stay equal width), then a More button.
  An extension's item can be one of the four; it draws its own icon
  (`tab_glyph/1`).

  Active state (task 01a1557a-7a71 stage 2, Saru rules 3 and 4): the winner
  is computed over the link tabs by `current_path`. More is active instead
  when `more_open` is true, or when no link tab matches and `current_path`
  is on a destination the More sheet lists (`more_sheet_destinations/2`).
  Active tabs render the `-solid` icon; inactive tabs the outline one.

  A tinted pill sits behind the current tab and slides when it changes
  (the `TabPill` hook, `assets/js/hooks/tab_pill.js`; prototype t1). Its
  layer is `phx-update="ignore"` so a patch keeps the hook's geometry.

  When `inbox_unread_count` is above 0, the Inbox tab's icon carries the
  count badge (`inbox_badge/1`, `data-role="inbox-badge"`: "1".."9", then
  "9+") and the tab's aria-label reads "Inbox, N need you" with the real
  count. At 0 the badge is absent from the DOM and the label is "Inbox".
  There is no bare dot: the badge is a count or nothing. When Inbox is not
  one of the four but is one of the More rows, the More tab carries the
  badge (`data-role="inbox-badge"` inside `[data-destination="more"]`) and
  reads "More, N need you in Inbox". A person who hid Inbox sees no badge
  in the navigation at all.
  """
  attr(:current_path, :string, default: "/")
  attr(:root_user, :boolean, default: false)

  attr(:access_scope, :any,
    default: nil,
    doc: "the actor's Scope; when set the link tabs and the More test are filtered through it"
  )

  attr(:more_open, :boolean,
    default: false,
    doc: "true while the More sheet is open; lights More and nothing else"
  )

  attr(:inbox_unread_count, :integer,
    default: 0,
    doc: "the viewer's unread inbox count; above 0 puts the count badge on the Inbox tab"
  )

  attr(:more_href, :string,
    default: nil,
    doc:
      "on a dead view (no ShellLive to take `open_more_sheet`), More is a link here " <>
        "instead, e.g. `/chat?more=1`, which ShellLive opens with the sheet up"
  )

  attr(:gaming, :boolean, default: false)
  attr(:project_id, :string, default: nil)

  attr(:user, :any,
    default: nil,
    doc: "the viewer's `%User{}`; its saved navigation order decides the four tabs"
  )

  def bottom_rail(assigns) do
    current_path = assigns |> Map.get(:current_path, "/") |> nav_path()
    scope = assigns[:access_scope]
    user = assigns[:user]

    primary =
      if assigns[:gaming],
        do: gaming_destinations(scope, assigns[:project_id]),
        else: tab_destinations(scope, user)

    link_winner =
      active_destination_key(
        if(assigns[:gaming],
          do: Enum.map(primary, &Map.update!(&1, :path, fn path -> URI.parse(path).path end)),
          else: primary
        ),
        current_path
      )

    more_destinations =
      if assigns[:gaming],
        do:
          gaming_more_sheet_rows(scope, Map.get(assigns, :root_user, false), user) ++
            settings_destinations(),
        else: more_sheet_destinations(scope, Map.get(assigns, :root_user, false), user)

    # `/more` is the More tab's own page (task 01a1fc7f stage 2, the open
    # iPhone Duo), so More is selected there, here and in the native strip.
    more_active? =
      assigns[:more_open] == true or current_path == "/more" or
        (link_winner == nil and
           more_destinations |> active_destination_key(current_path) != nil)

    # The badge follows Inbox. In the bar it sits on the Inbox tab; among the
    # More rows it sits on More; hidden by the person (in neither list), it
    # is nowhere in the navigation and the native bar is told there is none.
    # The game dock is as it was: its own tabs, no badge on More, and the
    # count still sent to the native bar.
    gaming? = assigns[:gaming] == true
    inbox_in_bar? = Enum.any?(primary, &(&1.key == :inbox))

    inbox_in_more? =
      not gaming? and not inbox_in_bar? and Enum.any?(more_destinations, &(&1.key == :inbox))

    inbox_count =
      if gaming? or inbox_in_bar? or inbox_in_more?,
        do: assigns[:inbox_unread_count],
        else: 0

    unread? = is_integer(inbox_count) and inbox_count > 0

    active_key = if(more_active?, do: :more, else: link_winner)

    # What the native bar is told is selected. An app build with the first
    # catalog cannot select a tab it cannot draw, and reaches such an item
    # through More (its `data-native-fallback` row), so More is selected
    # for it there. `data-active-key-any` carries the real key for a build
    # that can draw any item.
    native_active_key =
      if gaming? or is_nil(active_key) or active_key in [:more | native_catalog_keys()],
        do: active_key,
        else: :more

    assigns =
      assigns
      |> assign(:mobile_destinations, primary)
      |> assign(:native_active_key, native_active_key)
      |> assign(:nav_inbox_count, inbox_count)
      |> assign(:more_inbox_count, if(inbox_in_more?, do: inbox_count, else: 0))
      |> assign(:active_key, active_key)
      |> assign(:more_active?, more_active?)
      |> assign(:inbox_unread?, unread?)

    ~H"""
    <nav
      id="bottom-nav"
      class="bottom-nav lg:hidden"
      role="navigation"
      aria-label="Main navigation"
      data-bottom-rail
      data-web-tabs={if @gaming, do: "true"}
      phx-hook="TabPill"
    >
      <div
        id="bottom-nav-pill-layer"
        class="bottom-nav-pill-layer"
        phx-update="ignore"
        aria-hidden="true"
      >
        <span class="bottom-nav-pill" data-tab-pill></span>
      </div>
      <.link
        :for={dest <- @mobile_destinations}
        navigate={dest.path}
        class={["bottom-nav-tab", mobile_active_class(dest, @active_key)]}
        data-destination={dest.key}
        data-module-id={if !@gaming, do: dest.key}
        data-nav-label={dest.label}
        aria-label={tab_aria_label(dest, @inbox_unread_count)}
        aria-current={aria_current_for(dest, @active_key)}
      >
        <span class="icon-badge-anchor">
          <.tab_glyph dest={dest} active?={dest.key == @active_key} />
          <.inbox_badge
            :if={dest.key == :inbox}
            id_prefix="bottom-nav-inbox-badge"
            count={@inbox_unread_count}
          />
        </span>
        <span class="bottom-nav-label">{dest.label}</span>
      </.link>

      <a
        :if={@more_href}
        href={@more_href}
        class={["bottom-nav-tab", @more_active? && "bottom-nav-tab--active"]}
        data-destination="more"
        aria-label={more_aria_label(@more_inbox_count)}
      >
        <span class="icon-badge-anchor">
          <.icon name={tab_icon(:more, @more_active?)} class="bottom-nav-icon size-5" />
          <.inbox_badge id_prefix="bottom-nav-more-inbox-badge" count={@more_inbox_count} />
        </span>
        <span class="bottom-nav-label">More</span>
      </a>
      <button
        :if={!@more_href}
        type="button"
        phx-click={if @more_open, do: "close_more_sheet", else: "open_more_sheet"}
        class={["bottom-nav-tab press-hold", @more_active? && "bottom-nav-tab--active"]}
        data-destination="more"
        aria-label={more_aria_label(@more_inbox_count)}
        aria-expanded={to_string(@more_open)}
        aria-haspopup="dialog"
      >
        <span class="icon-badge-anchor">
          <.icon name={tab_icon(:more, @more_active?)} class="bottom-nav-icon size-5" />
          <.inbox_badge id_prefix="bottom-nav-more-inbox-badge" count={@more_inbox_count} />
        </span>
        <span class="bottom-nav-label">More</span>
      </button>

      <%!-- Bridge to the iOS app's native tab bar (task 01a1557b stage 3, the
           NativeTabBar hook). Inert outside a native build that has the bar.
           data-items is the bar's own tab keys in order (the person's four),
           More last. An app build draws the keys its catalog knows and drops
           the rest; a dropped item stays reachable inside the app through
           its `data-native-fallback` row in More (`native_fallback_rows/1`).
           The two ink probes (task
           01a174e8 stage 1) resolve the bar's selected and unselected inks
           through app.css, so the hook can send them as plain colours. They
           are NOT .bottom-nav-tab: tab_pill.js and other selectors match that.
           data-inbox-badge (task 01a1b673 stage 3) is badge_text/1 of the
           count ("1".."9", then "9+"), so the native bar shows the same label
           as the web badge; at 0 it is nil and the attribute is absent.
           data-inbox-unread stays for app builds that only read the dot. --%>
      <span
        id="native-tab-bridge"
        phx-hook="NativeTabBar"
        hidden
        data-web-tabs={if @gaming, do: "true"}
        data-items={Enum.map_join(@mobile_destinations, ",", &to_string(&1.key)) <> ",more"}
        data-active-key={@native_active_key}
        data-active-key-any={@active_key}
        data-inbox-unread={to_string(@inbox_unread?)}
        data-inbox-badge={badge_text(@nav_inbox_count)}
        data-more-open={to_string(@more_open)}
      >
        <span data-native-ink="selected"></span>
        <span data-native-ink="unselected"></span>
      </span>
    </nav>
    """
  end

  @doc """
  The bar's link-tab keys with nothing saved, in order: the default's first
  four (`Platform.Navigation.default_four/0`). A person's own four come
  from `tab_destinations/2`. At most four (the product lead, 2026-10-30:
  "we can have at most 4 items on the lower rail on mobile"). More is not a
  key here; it is the button after the links.

  Meetings left the bar, the desktop rail and the More sheet in task
  01a1b8a5 stage 4 (calendar consolidation, prototype 01a178d2 v7
  `#tab-meetings` absent): calls are Calendar events now, and a call room
  is reached from its event's details or a direct `/meetings/:slug` link.
  Calendar keeps its own `calendar.read` rail permission, so it stays
  whether or not the video-call module is on. The `:meetings` destination
  itself stays in `canonical_destinations/0` for Access labels and the
  module gate; no navigation surface lists it.
  """
  @spec mobile_tab_keys() :: [atom()]
  def mobile_tab_keys, do: Platform.Navigation.default_four()

  @doc """
  The desktop sidebar's top-group keys with nothing saved, in order: the
  same default four as the phone bar. The More group follows
  (`desktop_more_rows/3`).
  """
  @spec desktop_rail_keys() :: [atom()]
  def desktop_rail_keys, do: Platform.Navigation.default_four()

  @doc """
  The keys every app build's native tab bar can draw. A bar item outside
  them is also listed in More inside such an app (`native_fallback_rows/1`).
  """
  @spec native_catalog_keys() :: [atom()]
  def native_catalog_keys, do: [:chat, :calendar, :inbox]

  @doc """
  The bar items an app build with the first native catalog cannot draw: the
  More lists render each again as a `data-native-fallback` row, hidden by
  app.css everywhere except inside such an app, so no item is lost there.
  """
  @spec native_fallback_rows([map()]) :: [map()]
  def native_fallback_rows(four), do: Enum.reject(four, &(&1.key in native_catalog_keys()))

  @doc """
  Keys no navigation surface lists (task 01a1b8a5 stage 4): Meetings is
  retired from the bar, the desktop rail and both More lists. The More
  rows filter on this too, so a later `@more_sheet_order` edit cannot bring
  it back by accident.
  """
  @spec retired_nav_keys() :: [atom()]
  def retired_nav_keys, do: [:meetings]

  defp tab_aria_label(%{key: :inbox} = dest, count), do: inbox_aria_label(dest.label, count)
  defp tab_aria_label(dest, _), do: dest.label

  defp more_aria_label(count) when is_integer(count) and count > 0,
    do: "More, #{count} need you in Inbox"

  defp more_aria_label(_), do: "More"

  @doc """
  The Inbox destination's accessible name: "Inbox, N need you" with the real
  count (12 reads "12", not the badge's "9+") when the count is above 0, and
  the plain label at 0 or for a non-integer. The phone tab and the desktop
  sidebar row both use it; the badge itself is `aria-hidden`.
  """
  @spec inbox_aria_label(String.t(), term()) :: String.t()
  def inbox_aria_label(label, count) when is_integer(count) and count > 0,
    do: "#{label}, #{count} need you"

  def inbox_aria_label(label, _), do: label

  @doc """
  The Inbox count badge (design canvas 01a1b674): one node shape for the
  phone tab bar and the desktop sidebar's Inbox row.

  Renders `<span class="inbox-badge" data-role="inbox-badge"
  aria-hidden="true">` holding `badge_text/1` of `count` ("1".."9", then
  "9+"), and renders nothing at all when `badge_text/1` is nil (0 or less):
  no dot, no "0". Place it inside an `.icon-badge-anchor` wrapper around the
  icon; app.css anchors it on the icon's top-right corner and cuts it out of
  the glyph with a 2px `--color-base-100` ring. Fill and number are the
  `--color-error` / `--color-error-content` slot pair, never primary or info.

  The id carries the label, so a changed label is a new node and its 120ms
  scale-in runs again (none under reduced motion); a removed node vanishes
  with no animation.
  """
  attr(:count, :any, default: 0, doc: "the viewer's unread inbox count")
  attr(:id_prefix, :string, required: true, doc: "unique per surface; the label is appended")

  def inbox_badge(assigns) do
    assigns = assign(assigns, :label, badge_text(assigns.count))

    ~H"""
    <span
      :if={@label}
      id={"#{@id_prefix}-#{String.replace(@label, "+", "-plus")}"}
      class="inbox-badge"
      data-role="inbox-badge"
      aria-hidden="true"
    >
      {@label}
    </span>
    """
  end

  # Bar-only icon mapping (task 01a1557a-7a71 stage 2): outline at rest,
  # `-solid` when active (Saru rule 3). Chosen against the masters'
  # master-mobile.html v3 glyphs; the shared destinations' `hero_icon` (the
  # More sheet's) is deliberately not touched. The desktop sidebar's module
  # rows use the outline set too. Literal class names, so the
  # heroicons plugin generates every one of them.
  #   chat     round speech bubble with three dots -> chat-bubble-oval-left-ellipsis
  #   voice    microphone                           -> microphone
  #   tasks    three check-mark rows                -> list-bullet (Heroicons has no
  #            checklist-rows glyph; three rows is the nearer half of the shape)
  #   meetings video camera                         -> video-camera
  #   calendar v4 tabbar calendar (box, two rings)   -> calendar (task 01a18d9f stage 5)
  #   inbox    v4 tabbar tray                       -> inbox
  #   more     three dots                           -> ellipsis-horizontal
  @tab_icons %{
    chat: {"hero-chat-bubble-oval-left-ellipsis", "hero-chat-bubble-oval-left-ellipsis-solid"},
    voice: {"hero-microphone", "hero-microphone-solid"},
    tasks: {"hero-list-bullet", "hero-list-bullet-solid"},
    meetings: {"hero-video-camera", "hero-video-camera-solid"},
    calendar: {"hero-calendar", "hero-calendar-solid"},
    inbox: {"hero-inbox", "hero-inbox-solid"},
    studio: {"hero-cube", "hero-cube-solid"},
    playtest: {"hero-play", "hero-play-solid"},
    discover: {"hero-squares-2x2", "hero-squares-2x2-solid"},
    more: {"hero-ellipsis-horizontal", "hero-ellipsis-horizontal-solid"}
  }

  @doc """
  The bar's icon class for a destination (or its key): the bar's own glyph,
  outline at rest and solid when active. A destination outside the bar's
  set (an extension's item, or a core row a person moved into their four)
  falls back to its own icon (`dest_hero_icon/1`) and never raises.
  """
  @spec tab_icon(map() | atom(), boolean()) :: String.t()
  def tab_icon(%{key: key} = dest, active?) do
    if tab_icon?(key), do: tab_icon(key, active?), else: dest_hero_icon(dest)
  end

  def tab_icon(key, active?) do
    case Map.fetch(@tab_icons, key) do
      {:ok, {outline, solid}} -> if active?, do: solid, else: outline
      :error -> dest_hero_icon(%{})
    end
  end

  @doc "Does the bar have its own glyph for this key?"
  @spec tab_icon?(term()) :: boolean()
  def tab_icon?(key), do: Map.has_key?(@tab_icons, key)

  @doc """
  A bar tab's icon, in the bar's icon box: the bar's own glyph when it has
  one for the destination, else the destination's own icon (`dest_icon/1`,
  which paints a plugin's SVG).
  """
  attr(:dest, :map, required: true)
  attr(:active?, :boolean, default: false)
  attr(:class, :string, default: "bottom-nav-icon size-5")

  def tab_glyph(assigns) do
    ~H"""
    <.icon :if={tab_icon?(@dest.key)} name={tab_icon(@dest.key, @active?)} class={@class} />
    <.dest_icon :if={!tab_icon?(@dest.key)} dest={@dest} class={@class} />
    """
  end

  # The order itself is `Platform.Navigation`'s default (ONE list): a key
  # the actor may not see, or one switched off, is skipped and leaves no
  # gap. Games opens the Files browser filtered to games (rung 21), only
  # while the game_stream kind is registered, and only for a person who
  # turned it on. There is no Canvases row: the Files browser's own
  # Canvases filter is the way to that list. Skills comes directly after
  # Agents in the default, which is what lets the lists draw it as Agents'
  # child (`child_keys/1`). There is no Experiments row: that page is
  # reached from Settings > Admin (see `@settings_paths`).

  # A row drawn as the child of another: indented, with a smaller icon, on
  # the desktop sidebar, the phone More sheet and the /more page. It stays
  # its own destination with its own key and permission.
  @child_rows %{skills: :agents}

  # The Settings row is pinned in the sheet's footer, not in the list. It is
  # current on /settings and on the pages it now carries (Usage, Admin and
  # everything under it, Prompts), so those paths join the same longest-prefix
  # match as the rows: /control/usage resolves to Settings, not to Agents'
  # /control. `/access` joined with the Settings Admin sheet (task
  # 01a1557a-e538 stage 3), which links it; `/tasks/pipeline`, also in that
  # sheet, stays under Tasks by the same longest-prefix rule.
  #
  # Experiments (`/control/experiments`, ADR-0048) is no longer a row of its
  # own: it is a row of Settings > Admin, so Settings is the current row on
  # it and on every page under it, not Agents' /control. The page itself is
  # unchanged: its routes sit in `live_session :authenticated`, so a member
  # holding experiments.read may read it, and writes (start, stop, conclude)
  # stay admin-gated inside the LiveView. Hiding the way in from such a
  # member would make an approved member-readable page unreachable, so the
  # Settings row is shown by the page's own gate (`ModuleGate.mounts?/2` in
  # `SettingsLive.visible_admin_rows/1`), never by an admin check.
  @settings_paths [
    "/settings",
    "/control/usage",
    "/control/experiments",
    "/admin",
    "/admin/prompts",
    "/access"
  ]

  @doc """
  The More rows' key order with nothing saved: the default order after its
  first four (see `more_sheet_rows/3`). Extension rows are not keys here;
  they come right after Voice.
  """
  @spec more_sheet_order() :: [atom()]
  def more_sheet_order,
    do: Platform.Navigation.default_order() -- Platform.Navigation.default_four()

  @doc """
  The keys of `rows` that are drawn as a child of the row before them.

  A row is a child only when the row DIRECTLY before it in the list being
  drawn is its parent: Skills under Agents. A person who may open Skills
  but not Agents has no Agents row, so Skills is an ordinary row for them
  and nobody loses the way in. The rule reads the rendered order, so it
  holds wherever a list puts the two.
  """
  @spec child_keys([map()]) :: [atom()]
  def child_keys(rows) do
    rows
    |> Enum.map(& &1.key)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn [before, key] ->
      if Map.get(@child_rows, key) == before, do: [key], else: []
    end)
  end

  @doc "The paths on which the More sheet's pinned Settings row is current."
  @spec settings_paths() :: [String.t()]
  def settings_paths, do: @settings_paths

  @doc """
  The person's navigation: `Platform.Navigation.resolve/2` over what they may
  see and what they saved (`%{four:, rest:, hidden:, available:}`).

  What they may see is decided first and exactly as before: the canonical
  list through `rail_filter/2` (`Platform.Access.module_access?/3` with a
  Scope) and `enabled?/1`, minus the retired keys and minus the entries no
  navigation list carries (Admin and Prompts live in Settings). A saved
  order only arranges that list; it cannot add to it.

  `user` is the viewer's `%User{}` (or anything `Platform.Navigation.get/1`
  reads); nil is "nothing saved", which gives the default.
  """
  @spec navigation(Scope.t() | nil, term()) :: %{
          four: [map()],
          rest: [map()],
          hidden: [map()],
          available: [map()]
        }
  def navigation(scope, user \\ nil) do
    scope |> navigable() |> Platform.Navigation.resolve(user)
  end

  @doc """
  The destinations a person may see that a navigation list can carry, in
  canonical order: the input to `Platform.Navigation.resolve/2` and to
  `Platform.Navigation.change/3`.
  """
  @spec navigable(Scope.t() | nil) :: [map()]
  def navigable(scope) do
    extension_keys = Enum.map(Platform.Extensions.rail_items(), & &1.key)

    scope
    |> rail_filter(false)
    |> destinations()
    |> drop_retired()
    |> Enum.filter(&(Platform.Navigation.core_key?(&1.key) or &1.key in extension_keys))
  end

  @doc """
  The More rows for an actor, on the phone sheet and the `/more` page: the
  person's destinations after their first four (`navigation/2`).

  With nothing saved that is Voice, then every extension row the actor may
  see (in `Platform.Extensions.rail_items/0` order), then Email, Files,
  Agents, Skills, Org memory, Locations, Changelog. Extension rows lead the
  long tail rather than trailing it: the list can be taller than the sheet
  on a phone browser, and a module appended after Changelog was the row
  nobody scrolled to.

  Every row has been through the same `rail_filter/2` and `enabled?/1` as
  the tabs, so a module the actor may not open, or one switched off (Email
  with Mail off), is absent. Admin, Prompts and sign out are not rows: they
  live on `/settings`, reached from the sheet's pinned Settings row.
  `root_user` is kept for callers; no row depends on it.
  """
  @spec more_sheet_rows(Scope.t() | nil, boolean(), term()) :: [map()]
  def more_sheet_rows(scope, _root_user, user \\ nil), do: navigation(scope, user).rest

  @doc "The game dock keeps the workspace's original tabs and tools reachable in More."
  def gaming_more_sheet_rows(scope, _root_user, user \\ nil) do
    %{four: four, rest: rest} = navigation(scope, user)

    workspace_tabs =
      Enum.map(four, fn
        %{key: :chat} = destination -> %{destination | label: "All conversations"}
        destination -> destination
      end)

    workspace_tabs ++ rest
  end

  @doc """
  The desktop sidebar's top group for an actor: the person's first four,
  the same destinations as the bar's tabs (`tab_destinations/2`).
  """
  @spec desktop_rail_destinations(Scope.t() | nil, term()) :: [map()]
  def desktop_rail_destinations(access_scope, user \\ nil),
    do: navigation(access_scope, user).four

  @doc """
  The desktop sidebar's More group for an actor: the person's destinations
  after their first four, the same rows as `more_sheet_rows/3`. So
  `desktop_rail_destinations/2 ++ desktop_more_rows/3` and
  `tab_destinations/2 ++ more_sheet_rows/3` are one list.
  """
  @spec desktop_more_rows(Scope.t() | nil, boolean(), term()) :: [map()]
  def desktop_more_rows(scope, _root_user, user \\ nil), do: navigation(scope, user).rest

  @doc """
  Every path the More sheet answers for: its module rows plus the Settings
  row's paths (`settings_paths/0`), as `%{key, path}` entries. The bar lights
  More on any of them (`bottom_rail/1`).
  """
  @spec more_sheet_destinations(Scope.t() | nil, boolean(), term()) :: [map()]
  def more_sheet_destinations(scope, root_user, user \\ nil) do
    more_sheet_rows(scope, root_user, user) ++ settings_destinations()
  end

  @doc """
  The More sheet row that is current for `current_path`: a row key, `:settings`,
  or nil. The rails' own matcher (`active_destination_key/2`, longest prefix
  at a segment boundary) over the rows plus the Settings paths.
  """
  @spec more_sheet_current_key([map()], String.t() | nil) :: atom() | nil
  def more_sheet_current_key(rows, current_path) when is_binary(current_path),
    do: active_destination_key(rows ++ settings_destinations(), current_path)

  def more_sheet_current_key(_rows, _current_path), do: nil

  @doc """
  The heroicon class a destination's row paints (ADR 0065, task 01a241aa
  stage 3). A core or build-time destination's own `hero_icon`, else
  `hero-puzzle-piece`. A runtime plugin's (`:plugin` set) `hero_icon` is
  kept only when core's own destinations use that class: Tailwind emits only
  the icons it scanned in core's source, and a plugin is compiled after the
  CSS is, so any other class would paint nothing.
  """
  @spec dest_hero_icon(map()) :: String.t()
  def dest_hero_icon(dest) do
    icon = Map.get(dest, :hero_icon)

    cond do
      not is_binary(icon) -> "hero-puzzle-piece"
      Map.has_key?(dest, :plugin) and icon not in core_icon_names() -> "hero-puzzle-piece"
      true -> icon
    end
  end

  @doc """
  Every heroicon class core's own destinations name, so present in core's CSS.

  `hero-beaker` was the Experiments row's icon until that row moved into
  Settings > Admin. It stays in this list, named here so core's CSS keeps
  the class, because a plugin's item may already use it.
  """
  @spec core_icon_names() :: [String.t()]
  def core_icon_names do
    Enum.uniq(
      ["hero-puzzle-piece", "hero-beaker"] ++ Enum.map(core_destinations(), & &1.hero_icon)
    )
  end

  @doc """
  A destination row's icon: the plugin's own SVG (`:icon_url`) painted as a
  `currentColor` mask, so it takes the row's ink like a heroicon does, else
  `dest_hero_icon/1`. Same box either way.
  """
  attr :dest, :map, required: true
  attr :class, :any, default: nil

  def dest_icon(%{dest: %{icon_url: url}} = assigns) when is_binary(url) do
    ~H"""
    <span
      class={["plugin-icon", @class]}
      style={"--plugin-icon: url('#{@dest.icon_url}')"}
      data-role="plugin-icon"
      aria-hidden="true"
    />
    """
  end

  def dest_icon(assigns) do
    ~H"""
    <.icon name={dest_hero_icon(@dest)} class={@class} />
    """
  end

  defp drop_retired(destinations),
    do: Enum.reject(destinations, &(&1.key in retired_nav_keys()))

  defp settings_destinations, do: Enum.map(@settings_paths, &%{key: :settings, path: &1})

  @doc """
  Returns the canonical destination list for the icon rail.

  Each entry has:

    * `:key` — atom slug, unique
    * `:label` — display text
    * `:path` — string nav target (some destinations don't have routes
      yet; those are flagged with a TODO in the source. Stage 3 wires
      navigation and will reconcile any missing routes.)
    * `:hero_icon` — heroicon class name (rendered in Stage 2)
    * `:cluster` — `:live | :working | :admin | :sheet`, descriptive only
    * `:root_only?` — boolean; today `:admin` and `:prompts` are `true`

  With `opts[:scope]` (a `%Platform.Access.Scope{}`, task 01a1386d-fb6e
  stage 1) an entry is kept when `Platform.Access.module_access?/3` admits
  its key for that scope, and `root_only?` is not consulted: the registry's
  install-level and module-admin rail permissions replace it. An entry whose
  key no registry rail entry declares is dropped (fail closed).

  Without `:scope`, the legacy path: when `opts[:root_user]` is `false`
  (default), all `root_only?: true` entries are omitted from the returned
  list. Production callers pick the path through `rail_filter/2`.
  """
  def destinations(opts \\ []) do
    case Keyword.fetch(opts, :scope) do
      {:ok, scope} ->
        canonical_destinations()
        |> Enum.filter(&Access.module_access?(scope, &1.key))
        |> Enum.filter(&enabled?/1)

      :error ->
        root_user = Keyword.get(opts, :root_user, false)

        canonical_destinations()
        |> Enum.reject(fn dest -> dest.root_only? and not root_user end)
        |> Enum.filter(&enabled?/1)
    end
  end

  @doc """
  The `destinations/1` options for a render: `[scope: scope]` when the
  caller has the actor's `%Platform.Access.Scope{}`, else the legacy
  `[root_user: root_user]` (task 01a1386d-fb6e stage 1). The one place the
  bottom rail, the More sheet and the desktop sidebar choose between the two,
  so they cannot disagree. The shell always assigns a Scope
  (`PlatformWeb.LiveAuth.on_mount(:default)`, pinned for every `:shell`
  live_session by `icon_rail_scope_test.exs`); the legacy path remains for
  component renders that pass only `root_user`.
  """
  @spec rail_filter(Scope.t() | nil, term()) :: keyword()
  def rail_filter(%Scope{} = scope, _root_user), do: [scope: scope]
  def rail_filter(_scope, root_user), do: [root_user: root_user]

  @doc """
  Is this destination switched on right now?

  An entry may carry `:enabled?`, a zero-arity predicate for an env-gated
  module (Email reads `Platform.Mail.Config.enabled?/0`, task 01a0cf21
  stage 4). An entry without one is always on. Applied in `destinations/1`
  and `tab_destinations/1`, so the bottom rail, the More sheet and the
  desktop sidebar all drop a disabled module from one place — DOM-absent,
  not hidden.
  """
  @spec enabled?(map()) :: boolean()
  def enabled?(dest) do
    case Map.get(dest, :enabled?) do
      nil -> true
      fun when is_function(fun, 0) -> fun.() == true
    end
  end

  # ------------------------------------------------------------------
  # Internals
  # ------------------------------------------------------------------

  @doc "Game navigation shares the shell's docked bar, safe areas and native bridge."
  def gaming_destinations(scope, project_id \\ nil) do
    suffix = if project_id, do: "?project=" <> URI.encode_www_form(project_id), else: ""

    studio =
      if Platform.Access.module_access?(scope, :chat),
        do: [
          %{key: :studio, label: "Studio", path: "/studio" <> suffix},
          %{key: :chat, label: "Chat", path: "/studio/chat" <> suffix},
          %{key: :playtest, label: "Playtest", path: "/studio/playtest" <> suffix}
        ],
        else: []

    studio ++ [%{key: :discover, label: "Discover", path: "/play?mode=discover"}]
  end

  @doc """
  The tab bar's link tabs for an actor: the person's first four destinations
  (`navigation/2`), `mobile_tab_keys/0` with nothing saved. With a Scope
  they are filtered through it (task 01a1386d-fb6e stage 1); without one
  they render unfiltered. The phone tab bar (`bottom_rail/1`) reads this;
  the desktop sidebar reads `desktop_rail_destinations/2`, the same four.
  """
  @spec tab_destinations(Scope.t() | nil, term()) :: [map()]
  def tab_destinations(access_scope, user \\ nil), do: navigation(access_scope, user).four

  # Resolve the single active destination for a path. A destination matches
  # when current_path is the destination path itself OR a descendant of it at a
  # segment boundary (current_path starts with `path <> "/"`). Among matches the
  # longest path wins, so `/admin/prompts` activates Prompts rather than its
  # `/admin` prefix. Returns the winning `:key`, or nil when nothing matches.
  #
  # Why segment-boundary (`path <> "/"`) rather than a bare String.starts_with?:
  # a bare prefix would let `/tasksy` match `/tasks`. Why longest-wins rather
  # than first-match: the canonical list order must not silently decide
  # overlapping prefixes.
  @doc false
  def active_destination_key(destinations, current_path) do
    destinations
    |> Enum.filter(&path_matches?(&1.path, current_path))
    |> Enum.sort_by(&String.length(&1.path), :desc)
    |> case do
      [winner | _] -> winner.key
      [] -> nil
    end
  end

  @doc """
  The path the navigation surfaces light their current row for (task
  01a1b8a5 stage 4). A call room (`/meetings/:slug`) and the old listing
  path light Calendar: the Meetings destination is retired and a call is a
  Calendar event. Only that segment is rewritten (`/meetingsx` is left
  alone), and only for highlighting: `TabSwitchCache` still files a room's
  snapshot under its own key, so tapping Calendar never flashes a call room.
  """
  @spec nav_path(term()) :: term()
  def nav_path("/meetings"), do: "/calendar"
  def nav_path("/meetings/" <> _), do: "/calendar"
  def nav_path("/meetings?" <> _), do: "/calendar"
  def nav_path(path), do: path

  # A destination whose path carries a query (More > Games,
  # `/files?tab=browse&type=game`) matches only that exact URL; FilesLive
  # passes it through as `:current_path` in one canonical form. Every other
  # destination is compared against the path with any query dropped, at a
  # segment boundary, so `/files?tab=browse&type=game` still matches Files
  # and the longer Games path wins. The Files browser filtered to canvases
  # (`/files?tab=browse&type=canvas`) has no row of its own, so Files is
  # current there.
  defp path_matches?(path, current_path) do
    if String.contains?(path, "?") do
      current_path == path
    else
      bare = current_path |> String.split("?", parts: 2) |> hd()
      bare == path or String.starts_with?(bare, path <> "/")
    end
  end

  # Active-state class for the bottom bar's tabs (no bar since task
  # 01a1557a-7a71; ink, weight and the solid icon carry it). The active tab is
  # the precomputed `active_key` winner (see active_destination_key/2).
  defp mobile_active_class(dest, active_key) do
    if dest.key == active_key, do: "bottom-nav-tab--active", else: nil
  end

  defp aria_current_for(dest, active_key) do
    if dest.key == active_key, do: "page", else: nil
  end

  @doc """
  Inbox unread-badge label.

  Returns nil at 0 or below (badge node omitted from the DOM), the integer
  as a string for 1..9, and "9+" for anything above 9 (design canvas
  01a1b674, the product lead's ask of 2026-11-07; it was "99+" under the
  ADR-0022 DM-badge grammar until then). Non-integer inputs are treated as 0.

  Public because the rail is no longer the only surface showing this count:
  `PlatformWeb.ShellLive` pushes the same label to the `AppBadge` JS hook
  for the document-title prefix (task 019ffb7b stage 6). One definition of
  the cap, so the rail pill and the title prefix cannot disagree.
  """
  @spec badge_text(term()) :: String.t() | nil
  def badge_text(count) when is_integer(count) do
    cond do
      count <= 0 -> nil
      count > 9 -> "9+"
      true -> Integer.to_string(count)
    end
  end

  def badge_text(_), do: nil

  @doc """
  Chat unread-badge label.

  Returns nil at or below 0 (badge node omitted from the DOM), the integer as
  a string for 1..99, and "99+" above 99. Task 01a02491 stage 2 matched this
  to `badge_text/1`'s grammar at the time; the Inbox badge moved to "9+" on
  2026-11-07 (design canvas 01a1b674), and this one deliberately did not.

  The cap used to be 9+, matched to `ChatLive`'s `unread_label/1` on the
  reasoning that the rail total and a per-channel pill were one quantity seen
  at two zoom levels. They are not the same quantity. The rail total is a sum
  over every channel, DM and group the viewer participates in, so it is not
  equal to any single pill, and stage 1 narrowed the summed set to exactly
  those three kinds, which makes the mismatch explicit. The badge's real
  sibling is the Inbox badge in the same sidebar column. Two badges in one
  column with two different overflow grammars read as a rendering fault
  rather than as a distinction. That held while both were inline pills at the
  row's right end; since 2026-11-07 the Inbox badge is a cut-out count on the
  row's icon (canvas 01a1b674), a different shape, so the grammars may differ.

  `ChatLive.unread_label/1` deliberately stays at 9+. A per-channel pill
  counts a different thing from the rail total and is allowed its own
  grammar; changing it would be a change to the Chat sidebar, not to this
  rail.

  Kept as its own function rather than delegating to `badge_text/1`, which
  is what let the Inbox cap move to "9+" without moving this one.
  `badge_text/1` is public and also feeds ShellLive's `AppBadge`
  document-title label, so a change to either cap must not be able to move
  the other. The Chat badge is a different quantity (a sum over channels)
  and keeps its own grammar.
  """
  @spec chat_badge_text(term()) :: String.t() | nil
  def chat_badge_text(count) when is_integer(count) do
    cond do
      count <= 0 -> nil
      count > 99 -> "99+"
      true -> Integer.to_string(count)
    end
  end

  def chat_badge_text(_), do: nil

  # Canonical destination list: core's entries, then every build-time
  # module's (`Platform.Extensions.rail_items/0`, ADR 0055 section 5, read per
  # call). An
  # extension's item goes through the same `root_only?` and `enabled?`
  # filters as a core item.
  defp canonical_destinations do
    core_destinations() ++ Platform.Extensions.rail_items()
  end

  defp core_destinations do
    [
      # Live cluster — high-frequency, real-time surfaces
      %{
        key: :chat,
        label: "Chat",
        path: "/chat",
        hero_icon: "hero-chat-bubble-left-right",
        cluster: :live,
        root_only?: false
      },
      %{
        # The Voice tab (task 01a1557a-eab7 stage 2): a 1:1 hold-to-talk
        # conversation with an agent. Gated with Meetings (`meetings.join`):
        # it rides the same LiveKit + transcription pipeline.
        key: :voice,
        label: "Voice",
        path: "/voice",
        hero_icon: "hero-microphone",
        cluster: :live,
        root_only?: false
      },
      %{
        key: :tasks,
        label: "Tasks",
        path: "/tasks",
        hero_icon: "hero-rectangle-stack",
        cluster: :live,
        root_only?: false
      },
      %{
        # Inbox is a future "My Notifications" surface (stack 019e389b-53b9-...).
        # Today the route renders a "Coming Soon" placeholder LV so the tile
        # doesn't 404.
        key: :inbox,
        label: "Inbox",
        path: "/inbox",
        hero_icon: "hero-inbox",
        cluster: :live,
        root_only?: false
      },

      # Working cluster — reference / configuration surfaces
      %{
        key: :agents,
        label: "Agents",
        path: "/control",
        hero_icon: "hero-cpu-chip",
        cluster: :working,
        root_only?: false
      },
      %{
        key: :skills,
        label: "Skills",
        path: "/skills",
        hero_icon: "hero-book-open",
        cluster: :working,
        root_only?: false
      },
      %{
        # ADR-0042 stage 5: project-scoped document store (FilesLive).
        # Lives next to Skills/Memory in the Working cluster; available
        # to every authenticated user (not root-gated).
        key: :files,
        label: "Files",
        path: "/files",
        hero_icon: "hero-document-text",
        cluster: :working,
        root_only?: false
      },
      %{
        # More > Games (rung 21, task 01a1557a-efdd stage 1): the Files
        # browser at All, filtered to games, listed after Files. Present
        # only while an extension registers the game_stream kind; core never
        # names that extension. Its path carries a query, which
        # `path_matches?/2` compares whole.
        key: :games,
        label: "Games",
        path: "/files?tab=browse&type=game",
        hero_icon: "hero-puzzle-piece",
        cluster: :sheet,
        root_only?: false,
        enabled?: &Platform.Files.Browser.games_enabled?/0
      },
      %{
        # T7 stage 2 (2026-05-20): renamed surface from "Context + Memory"
        # to "Org Memory" and route from `/org-context` to `/org_memory`.
        # The OrgMemoryLive LiveView owns both the Files and Memory tabs.
        # Old `/org-context[/:file_key]` paths 301-redirect to the new
        # canonical paths via PageController.
        key: :context,
        label: "Org memory",
        path: "/org_memory",
        hero_icon: "hero-building-library",
        cluster: :working,
        root_only?: false
      },
      %{
        # Task 01a23287 stage 5: headquarters' franchise rollup (`/rollup`).
        # Present only on a rollup headquarters install
        # (`Platform.Rollup.Link.role/0` is `:parent`); everywhere else it is
        # DOM-absent, so a never-linked install's rail is unchanged.
        key: :locations,
        label: "Locations",
        path: "/rollup",
        hero_icon: "hero-building-storefront",
        cluster: :working,
        root_only?: false,
        enabled?: &Platform.Rollup.Link.parent?/0
      },
      %{
        key: :prompts,
        # Prompts is admin-only per the route gate (live_session :admin /
        # ensure_admin). Rail entry was previously root_only?: false which
        # rendered the tile for members but redirected on click — fixed
        # 2026-05-20. Kept in working cluster (vs admin cluster) because
        # Prompts is the most-frequently-used admin surface for admins.
        label: "Prompts",
        path: "/admin/prompts",
        hero_icon: "hero-command-line",
        cluster: :working,
        root_only?: true
      },
      %{
        key: :calendar,
        label: "Calendar",
        path: "/calendar",
        hero_icon: "hero-calendar-days",
        cluster: :working,
        root_only?: false
      },
      %{
        key: :meetings,
        label: "Meetings",
        path: "/meetings",
        hero_icon: "hero-video-camera",
        cluster: :working,
        root_only?: false
      },
      %{
        # Task 01a0cf21 stage 4: the Email module. Its own module in the
        # Working cluster (not an admin screen), gated by MAIL_ENABLED
        # through `Platform.Mail.Config.enabled?/0` — the only env-gated
        # destination, hence the `:enabled?` predicate. Account management
        # inside it is org-admin-only, enforced in `Platform.Mail`.
        key: :email,
        label: "Email",
        path: "/email",
        hero_icon: "hero-envelope",
        cluster: :working,
        root_only?: false,
        enabled?: &Platform.Mail.Config.enabled?/0
      },
      %{
        # Task 01a1557a-807f stage 2: a More-sheet destination (and so a
        # row in the desktop sidebar's More group). Its registry rail entry sits in the `activity` module
        # with `activity.read`, which is exactly what ModuleGate asks of
        # ChangelogLive.
        key: :changelog,
        label: "Changelog",
        path: "/changelog",
        hero_icon: "hero-newspaper",
        cluster: :sheet,
        root_only?: false
      },

      # Admin cluster — root-admin-only, gated by `root_user`
      %{
        key: :admin,
        label: "Admin",
        path: "/admin",
        hero_icon: "hero-cog-6-tooth",
        cluster: :admin,
        root_only?: true
      }
    ]
  end
end
