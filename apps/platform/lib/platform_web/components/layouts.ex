defmodule PlatformWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use PlatformWeb, :html

  # Imported so the embedded shell.html.heex can call `<.sidebar .../>` and
  # `<.bottom_rail .../>` directly. The desktop sidebar replaced the icon rail
  # and the utility bar at lg (Burrow redesign 22 stage 1).
  import PlatformWeb.Components.IconRail, only: [bottom_rail: 1]
  import PlatformWeb.Components.Sidebar, only: [sidebar: 1]
  import PlatformWeb.Components.InstallSwitch, only: [install_switch: 1]
  import PlatformWeb.Components.MoreSheet
  import PlatformWeb.Components.ThemePicker
  import PlatformWeb.Components.MaskNamesChip
  import PlatformWeb.Components.SupportAccessComponents, only: [support_banner: 1]

  # Server-rendered <style> block carrying each active org's scope colour as
  # CSS custom properties — the runtime replacement for build-time per-slug
  # utilities. Rendered once from shell.html.heex.
  import PlatformWeb.Components.ScopeColorStyles

  alias Platform.Accounts.ThemePreference

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates("layouts/*")

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr(:flash, :map, required: true, doc: "the map of flash messages")

  attr(:current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"
  )

  attr(:embedded, :boolean, default: false, doc: "Render within the existing application shell")

  slot(:inner_block, required: true)

  def app(%{embedded: true} = assigns) do
    ~H"""
    {render_slot(@inner_block)}
    """
  end

  def app(assigns) do
    ~H"""
    <header class="navbar px-4 sm:px-6 lg:px-8">
      <div class="flex-1">
        <a href="/" class="flex-1 flex w-fit items-center gap-2">
          <img src={~p"/images/burrow-mark.svg"} width="36" />
          <span class="text-sm font-semibold">v{Application.spec(:phoenix, :vsn)}</span>
        </a>
      </div>
      <div class="flex-none">
        <ul class="flex flex-column px-1 space-x-4 items-center">
          <li>
            <a href="https://phoenixframework.org/" class="btn btn-ghost">Website</a>
          </li>
          <li>
            <a href="https://github.com/phoenixframework/phoenix" class="btn btn-ghost">GitHub</a>
          </li>
          <li>
            <a href="https://hexdocs.pm/phoenix/overview.html" class="btn btn-primary">
              Get Started <span aria-hidden="true">&rarr;</span>
            </a>
          </li>
        </ul>
      </div>
    </header>

    <main class="px-4 py-20 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-2xl space-y-4">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Root layout for the guest meeting ingress (task 019f2483 stage 3).

  Purpose-built stripped-down `<html>` document for the `meet.` host
  scope. Compared with `root.html.heex` this omits the theme-boot
  script, the PWA manifest hook, the `webmcp-enabled` meta, and the VAPID
  key — none of which are meaningful to an unauthenticated guest.

  We DO keep:

    * the viewport meta with `viewport-fit=cover` + safe-area handling
      (guests hit this from mobile share sheets constantly);
    * the CSRF meta so the name-entry form's `phx-submit` works;
    * the same `app.css` / `app.js` bundle so hero-icons and LiveView
      hooks (notably `MeetingClient`) load unchanged.

  There is intentionally no sidebar / icon-rail / bottom-nav / auth
  affordance in this document — it is a single-purpose ingress page,
  not the app shell.
  """
  def guest_root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <%!-- Same install-identity wiring as root.html.heex (task 01a0879a
         stage 7): a guest landing on `meet.` must see the same favicon
         and tab suffix as the app shell, or the install has two
         identities. One row read per render, no literals. The inline
         background is the pre-stylesheet first-paint colour, as on the
         app-shell root (stage 8). --%>
    <% branding = Platform.Branding.get() %>
    <html lang="en" style={"background-color: #{branding.background_color}"}>
      <head>
        <meta charset="utf-8" />
        <meta
          name="viewport"
          content="width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover, interactive-widget=resizes-content"
        />
        <meta name="csrf-token" content={get_csrf_token()} />
        <.live_title default="Guest meeting" suffix={" · " <> branding.app_name}>
          {assigns[:page_title]}
        </.live_title>
        <link
          rel="icon"
          type="image/x-icon"
          href={Platform.Branding.icon_url(branding, :favicon_ico)}
        />
        <link
          rel="icon"
          type="image/png"
          sizes="32x32"
          href={Platform.Branding.icon_url(branding, :favicon_32)}
        />
        <link
          rel="icon"
          type="image/png"
          sizes="16x16"
          href={Platform.Branding.icon_url(branding, :favicon_16)}
        />
        <link
          rel="apple-touch-icon"
          sizes="180x180"
          href={Platform.Branding.icon_url(branding, :apple_touch)}
        />
        <meta name="theme-color" content={branding.theme_color} />
        <link phx-track-static rel="stylesheet" href={~p"/assets/css/app.css"} />
        <script defer phx-track-static type="text/javascript" src={~p"/assets/js/app.js"}>
        </script>
      </head>
      <body>
        {@inner_content}
      </body>
    </html>
    """
  end

  @doc """
  Application layout for the guest meeting ingress (task 019f2483 stage 3).

  Null-ish outer wrapper — deliberately does NOT render `<.shell_layout>`,
  `<.sidebar>`, `<.bottom_rail>`, or any auth-side chrome.

  ## Definite viewport height

  Uses `h-dvh` (definite `height: 100dvh`), NOT `min-h-dvh`. The previous
  `min-h-dvh` looked equivalent for the name-entry / expired card states
  (which just center their content in whatever space they get), but broke
  the in-meeting Gallery layout hard: MeetingLive's outer wrapper is
  `flex h-full flex-col` and the gallery cell CSS uses
  `container-type: size` with an `@container gallery-cell` query to size
  each 16:9 video tile against its cell's aspect ratio.

  `h-full` on a `min-height`-only ancestor is indeterminate — the CSS
  spec resolves it to `auto`, which cascades down the flex chain so
  `[data-gallery-cell]` has no definite size. `container-type: size`
  needs a definite size to establish a size query context; without one,
  none of the `@container` rules match, and the tile falls back to just
  `aspect-ratio: 16/9; max-width: 100%; max-height: 100%` — with no
  explicit width/height, the browser renders it at its intrinsic
  ~300×150 size, floating as a thumbnail regardless of how large the
  cell tracks are. That's the "shockingly small camera views" bug the operator
  hit on prod on 2026-07-10 after the guest-consolidation deploy.

  The auth shell (`shell.html.heex`) uses `h-[100dvh]` for the same
  reason — definite viewport height so percentages propagate cleanly to
  every leaf that cares (gallery cells, canvas surfaces, screen-share
  fits). Guest surface needs to match.

  The name-entry / expired / invalid card states already center their
  content in a `flex items-center justify-center` block, so they were
  unaffected by the wrong height and are still unaffected by the fix.
  """
  def guest(assigns) do
    ~H"""
    <main class="h-dvh bg-base-100 text-base-content">
      {@inner_content}
    </main>

    <.flash_group flash={assigns[:flash] || %{}} />
    """
  end

  @doc """
  INERT external-chat app layout (rbac-external-users M4 scaffold, task
  019f8837).

  Ships DARK: this layout is only selected by the `:external_chat`
  live_session on the `chat.` host scope wired in the router, and no
  environment declares a `chat.` host until the M14 subdomain go-live. So
  in every currently-reachable environment this function is never rendered
  — it exists so M5 has a shell-less wrapper to mount the external ChatLive
  branch (filtered rails / DM picker) into, and so M6/M7 have a surface to
  attach scope enforcement to.

  Structurally identical to the guest-meeting `guest/1` layout above (which
  the `meet.` guest scope pairs with `chrome_mode: "none"`): a null-ish
  outer wrapper that deliberately does NOT render `<.shell_layout>`,
  `<.sidebar>`, `<.bottom_rail>`, or any auth-side chrome — that chrome
  lives in `shell.html.heex`, and omitting the `:shell` layout is exactly
  what makes the external surface chrome-less.

  Uses `h-dvh` (definite `height: 100dvh`), NOT `min-h-dvh`, matching the
  guest layout's documented gallery-sizing fix (see `guest/1`): a definite
  viewport height so `h-full` percentages propagate cleanly to every leaf
  that establishes a size-query / flex context.

  ## Why no `:external_root` root layout (a divergence from `meet.`)

  The `meet.` guest scope added a stripped `guest_root/1` (see above) that
  drops the PWA manifest + VAPID push key, because unauthenticated meeting
  guests get no push. External chat users are authenticated real OIDC
  accounts and DO get PWA push (design canvas §10-8), so the `chat.` scope
  reuses the existing full `:root` document head unchanged — only the APP
  layout is swapped to `:external`. Hence this module adds exactly one
  function and no root layout.
  """
  def external(assigns) do
    ~H"""
    <main class="h-dvh bg-base-100 text-base-content">
      {@inner_content}
    </main>

    <.flash_group flash={assigns[:flash] || %{}} />
    <.app_badge_mount />
    """
  end

  @doc """
  Unread-count badge mirror (task 019ffb7b stage 6). Singleton hook: one
  instance covers every surface that renders the layout it sits in.
  `PlatformWeb.ShellLive` pushes an `app_badge` event on mount and on every
  inbox change (its `:inbox_count_refresh` attach); the hook paints
  `navigator.setAppBadge` in an installed window and a `(3) `
  document-title prefix in a plain tab. Nothing renders here — the marker
  is on the app icon and in the title bar, both outside the document. See
  `apps/platform/assets/js/hooks/app_badge.js`.

  Mounted by BOTH the `:shell` layout (`layouts/shell.html.heex`) and the
  `:external` layout (`external/1` above). `ShellLive` runs for the
  `chat.`-host `:external_chat` live_session too (`router.ex:324-334`), so
  the event was already being pushed to external users and silently
  discarded for want of a hook on the page — task 01a00161 extracted this
  component so exactly one definition of the markup serves both layouts.
  """
  def app_badge_mount(assigns) do
    ~H"""
    <div id="app-badge" phx-hook="AppBadge" class="hidden"></div>
    """
  end

  @doc """
  Minimal, chrome-less layout for the external HOLDING landing
  (rbac-external-users M3 stage 2, task 019f8837).

  Selected only by the `:external_holding` live_session, which serves
  `PlatformWeb.ExternalHoldingLive` at `/welcome` to an incompletely-
  provisioned external user. Structurally mirrors the guest-meeting
  `guest/1` layout above: a null-ish outer wrapper that deliberately does
  NOT render `<.shell_layout>`, `<.sidebar>`, `<.bottom_rail>`, or any
  auth-side chrome. Omitting the `:shell` layout is exactly what makes the
  holding surface zero-access by construction — no space list, no
  discovery, no path to another surface (the brand chip + logout are the
  only affordances, carried in the LiveView template).

  Uses `h-dvh` (definite `height: 100dvh`), NOT `min-h-dvh`, matching the
  documented guest/external height posture — external users hit this from
  mobile, so the card centers cleanly and `env(safe-area-inset-*)` padding
  in the template keeps content clear of the notch / home indicator.

  BOUNDARY: M4 (task 019f8837-2722) introduces a SEPARATE `:external`
  layout (above) for the authenticated `chat.` host surface. `holding/1`
  is kept independent (different name, no collision); the two may be
  unified later, but M3 does not depend on M4.
  """
  def holding(assigns) do
    ~H"""
    <main class="h-dvh bg-base-100 text-base-content">
      {@inner_content}
    </main>

    <.flash_group flash={assigns[:flash] || %{}} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  The two connection toasts (#client-error, #server-error) are NOT bound to
  the stock `phx-disconnected` / `phx-connected` attributes. LiveView runs
  those 500 ms into any drop, which turned every routine reconnect red
  (task 01a12b10). The app.js reconnect controller decides when a drop
  deserves the toast (assets/js/lib/reconnect_escalation.js) and runs the
  `data-escalate` / `data-clear` JS commands through `liveSocket.execJS/2`,
  so the shown/hidden state stays sticky across LiveView patches the way the
  stock bindings did.

  `connection_status` renders the window-wide quiet reconnect slot
  (`connection_status/1`, fixed variant). The shell layout passes `false`
  and renders the pane variant inside `<main>` instead, so every page has
  exactly one slot.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr(:flash, :map, required: true, doc: "the map of flash messages")
  attr(:id, :string, default: "flash-group", doc: "the optional id of flash container")

  attr(:connection_status, :boolean,
    default: true,
    doc: "render the window-wide quiet reconnect slot (the shell renders its own in <main>)"
  )

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title="We can't find the internet"
        data-escalate={show("#client-error") |> JS.remove_attribute("hidden")}
        data-clear={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title="Something went wrong!"
        data-escalate={show("#server-error") |> JS.remove_attribute("hidden")}
        data-clear={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        Attempting to reconnect
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    <.connection_status :if={@connection_status} variant={:window} />
    """
  end

  @doc """
  The quiet reconnect slot (task 01a12b10): a 2px `bg-primary` line along the
  top edge plus a centred `bg-base-300` pill reading "Reconnecting…" or
  "Up to date". It is an overlay with no layout footprint, never uses error
  or warning tokens, and is announced politely (`role="status"`).

  The app.js reconnect controller owns its state through `data-state`
  (idle | pending | reconnecting | up_to_date | escalated) and the pill text.
  `phx-update="ignore"` keeps the JS-applied children (the pill text) across
  the rejoin re-render, because the shell layout renders inside the
  LiveView. It does NOT protect `data-*` attributes on the container itself:
  LiveView 1.1 still merges those from the server on every patch
  (`DOM.mergeAttrs/3` with `isIgnored`), so the server-rendered
  `data-state="idle"` would reset the JS state on any patch. The controller
  re-asserts its state when that happens (assets/js/lib/connection_status_view.js).

  Variants: `:pane` sits at the top of the shell's `<main>` (which is
  `relative`); `:window` is fixed to the viewport for the non-shell layouts.
  """
  attr(:variant, :atom, values: [:pane, :window], default: :window)

  def connection_status(assigns) do
    ~H"""
    <div
      id="connection-status"
      phx-update="ignore"
      role="status"
      aria-live="polite"
      data-state="idle"
      class={[
        "connection-status inset-x-0 top-0 pointer-events-none z-40",
        @variant == :pane && "absolute",
        @variant == :window && "fixed pt-[env(safe-area-inset-top)]"
      ]}
    >
      <div class="reconnect-track h-0.5 overflow-hidden" aria-hidden="true">
        <div class="reconnect-line h-full bg-primary"></div>
      </div>
      <div class="reconnect-pill-wrap flex justify-center pt-2">
        <span class="reconnect-pill inline-flex items-center gap-1.5 rounded-full bg-base-300 text-base-content px-3 py-1 text-xs font-medium shadow-sm">
          <span
            class="reconnect-spinner hero-arrow-path size-3 text-subtle motion-safe:animate-spin"
            aria-hidden="true"
          >
          </span>
          <span data-connection-status-text></span>
        </span>
      </div>
    </div>
    """
  end

  @doc """
  What the root layout needs to paint the person's theme before first paint
  (task 01a1557a stage 3). Read once per dead render of `root.html.heex`.

  For a signed-in request (a `%User{}` under `assigns[:current_user]`, set by
  `PlatformWeb.Plugs.RequireAuth`, or under `assigns[:current_user_record]`
  on a ShellLive route; see `signed_in_user/1`) the stored preference from
  `Platform.Accounts.theme_preference/1` becomes:

    * `html_theme`: `"light"` or `"dark"` for `<html data-theme>`; nil for
      `"system"`, which only the client can resolve.
    * `html_preset`: the preset id for `<html data-preset>`; nil for the base
      preset, which app.css paints with no attribute.
    * `server_preset` / `server_mode`: the full stored pair, handed to the
      `data-role="theme-boot"` script. The `<html>` attributes alone cannot
      tell a Burrow + System person (no attributes) from a signed-out page,
      and the script must treat the server value as authoritative over its
      localStorage cache for both.

  A signed-out request gets nil for all four. The registry fields always
  come from `Platform.Accounts.ThemePreference`, so the script carries no
  second list of ids.

  Org themes (task 01a1557a-fe9b stage 3). For a signed-in viewer the
  published themes they can see (`Platform.Theming.list_published_for_user/1`,
  read once here) add their `"org-<id>"` ids to `presets`, so the boot script
  accepts a stored org preset and the first paint is right, and
  `org_theme_css` is `Platform.Theming.OrgThemeCss.render/1` of the same list
  for `<style id="org-themes">`. A stored org preset that is no longer in
  that list reads as the default. Signed out: no org ids and nil css.

  This is read on the dead render only: LiveView live navigation does not
  re-render the root layout, so a newly published theme reaches a member on
  their next full page load, and an already-open tab keeps what it loaded.
  """
  @spec theme_boot(map(), map()) :: map()
  def theme_boot(assigns, branding) do
    # The install theme block's css (`Platform.Branding.ThemeCss.render/1`),
    # computed here rather than in its own template statement so the root
    # layout's head keeps the same text lines as before the plugin kit link
    # (task 01a25388): an install without plugins renders byte-identically.
    assigns
    |> theme_boot()
    |> Map.put(:install_theme_css, Platform.Branding.ThemeCss.render(branding))
  end

  @spec theme_boot(map()) :: map()
  def theme_boot(assigns) do
    registry = %{
      presets: Enum.join(ThemePreference.preset_ids(), " "),
      modes: Enum.join(ThemePreference.modes(), " "),
      base_preset: ThemePreference.base_preset(),
      default_preset: ThemePreference.default()["preset"],
      default_mode: ThemePreference.default()["mode"]
    }

    case signed_in_user(assigns) do
      %Platform.Accounts.User{} = user ->
        themes = Platform.Theming.list_published_for_user(user)
        visible = Platform.Theming.OrgThemeCss.preset_ids(themes)

        %{"preset" => preset, "mode" => mode} =
          Platform.Accounts.theme_preference(user, visible)

        Map.merge(registry, %{
          presets: Enum.join(ThemePreference.preset_ids() ++ visible, " "),
          html_theme: if(mode in ["light", "dark"], do: mode),
          html_preset: if(preset != ThemePreference.base_preset(), do: preset),
          server_preset: preset,
          server_mode: mode,
          org_theme_css: Platform.Theming.OrgThemeCss.render(themes)
        })

      _ ->
        Map.merge(registry, %{
          html_theme: nil,
          html_preset: nil,
          server_preset: nil,
          server_mode: nil,
          org_theme_css: nil
        })
    end
  end

  @doc """
  Whether the root layout's head links the plugin kit stylesheet for this
  render (task 01a25388): `Platform.Plugins.kit_in_head?/1` for the
  signed-in person, read the same way as `theme_boot/1`.
  """
  def plugin_kit_in_head?(assigns), do: Platform.Plugins.kit_in_head?(signed_in_user(assigns))

  @doc """
  The root layout head's plugin kit link (task 01a25388): the `<link>` when
  `plugin_kit_in_head?/1`, else nothing at all, not even whitespace.
  """
  def plugin_kit_head_link(assigns) do
    if plugin_kit_in_head?(assigns) do
      assigns = %{href: Platform.Plugins.Kit.stylesheet_url()}

      ~H"""
      <link rel="stylesheet" href={@href} data-role="plugin-kit-css-head" />
      """
    else
      ""
    end
  end

  # The BRIDGE for LiveView routes (task 01a1557a stage 3). A LiveView's dead
  # render hands the root layout conn.assigns merged with the socket's
  # assigns, and `PlatformWeb.ShellLive.on_mount/4` overwrites
  # `:current_user` with the person's DISPLAY NAME (a string). The `%User{}`
  # survives as `:current_user_record`, from the same `Accounts.get_user/1`
  # read. Controller pages keep RequireAuth's `%User{}` under `:current_user`.
  defp signed_in_user(assigns) do
    case assigns[:current_user] do
      %Platform.Accounts.User{} = user ->
        user

      _ ->
        case assigns[:current_user_record] do
          %Platform.Accounts.User{} = user -> user
          _ -> nil
        end
    end
  end

  # The sidebar user row's small line (Burrow redesign 22 stage 1): the
  # viewer's org name when LiveAuth's `:current_user_org_membership` carries
  # one, else nil and the line is omitted.
  @doc false
  def sidebar_org_name(assigns) do
    case assigns[:current_user_org_membership] do
      %{org: %{name: name}} when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end
end
