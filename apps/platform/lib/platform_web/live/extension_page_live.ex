defmodule PlatformWeb.ExtensionPageLive do
  @moduledoc """
  The reader for `Platform.Extension.live_pages/0`: ONE generic route,
  `/m/:prefix`, inside the `:authenticated` live_session, so an extension's
  page gets core's shell (rail, layout) and core's sign-in. Core's router
  compiles before any module, so it cannot mount a module's LiveView by
  name; this page looks the prefix up per request
  (`Platform.Extensions.live_page_for/1`) instead.

  Answers 404, the way `PlatformWeb.EmailLive` does, for:

    * a prefix no registered extension claims (a without-modules build has
      none, so every `/m/...` is a 404 there);
    * an external user: extension pages are internal surfaces.

  Otherwise nests the claiming LiveView with `live_render/3`, id
  `"ext-page-<prefix>"`, passing `%{"user_id" => id}` plus, only when the
  URL carried any, a bounded `"query"`: the URL's query parameters (never
  `prefix`) as UNTRUSTED strings. Only string keys with string values are
  kept, at most 16 keys, each key at most 64 bytes and each value at most
  512 bytes; anything else (lists, maps, oversized entries) is dropped. A
  nested LiveView gets no `handle_params/3`, so this is the only way a
  child sees, e.g., a vendor's OAuth return parameters. The child runs no
  live_session `on_mount` hook and inherits no assign: it re-reads the user,
  shape-checks anything it reads from `query`, and authorizes every read and
  write itself.

  ## A runtime plugin's page (ADR 0065, task 01a241aa stage 3)

  A page a runtime plugin contributes is served through this same route
  (`Platform.Plugins.page_plugin/1` names the plugin). Four things differ:

    * when the plugin ships `assets/plugin.css`, a `<link rel="stylesheet">`
      to it (`/plugin-assets/<plugin>/plugin.css?v=<load time>`) renders
      ahead of the nested view;
    * a `<link rel="stylesheet">` to the plugin kit's stylesheet
      (`/plugin-kit/kit.css?v=<version>`, `Platform.Plugins.Kit`, task
      01a24f2c) renders first, ahead of the plugin's own, so the plugin's
      rules come later in the cascade. A page with no plugin links nothing
      new. The root layout also links the kit in the head on a plugins-on
      install (`Platform.Plugins.kit_in_head?/1`, task 01a25388), so it is
      already applied when a live navigation lands here; this body link
      stays because live navigation does not re-render the root layout, so
      a tab opened before a plugin was switched on has no head link. Same
      URL, so the browser reuses the stylesheet it already has;
    * the host element carries `data-plugin` and `data-plugin-v` (the load
      time), which the core `PluginHook` reads to cache-bust `plugin.js`;
    * the page subscribes to `Platform.Plugins.topic/0`. When ITS plugin is
      reloaded it shows one sticky line above the nested view,
      "<Title> was updated. Reload to keep editing." with a Reload button,
      and leaves the view running. Reload is a browser reload at the
      current URL (`assets/js/lib/plugin_page_reload.js`), never a server
      redirect to `/m/<prefix>`: a plugin's script may keep state in the
      query (`history.replaceState`) that the server never saw. When the plugin is switched off it shows
      "<Title> is unavailable right now." and stops rendering the nested
      view: its code is gone, so it could only crash on the next event.
      There is no admin detail here; members cannot act on it.

  ## Holding a plugin's content until its stylesheets apply (task 01a25388)

  A live navigation inserts the kit and plugin stylesheet links with a
  patch, which does not block rendering, so a plugin's content could paint
  as bare HTML until they arrived. On a plugin page the nested view sits in
  a wrapper, `data-role="plugin-hold"`, with `display: contents` (no box,
  no containing block, no scroller, so the host stays the plugin's scroller
  and a plugin root positioned absolutely keeps main as its containing
  block). On a live navigation mount, and on a full page load of a plugin
  that ships `plugin.css`, the wrapper carries `data-plugin-hold` and the
  host renders:

    * an inline style hiding the held wrapper (`visibility: hidden`, out of
      the paint, the accessibility tree and the tab order) and revealing it
      after 3 s by a CSS animation even if no script runs;
    * one still line, `Loading <Title>…`, shown after 400 ms and hidden
      again at 3 s by the same kind of animation, so it can never
      go stale.

  The `PluginStyleHold` hook (`assets/js/hooks/plugin_style_hold.js`)
  releases the hold as soon as both stylesheets have loaded (in the same
  task when they already have), or on a failure, or at the timeout, and
  pushes `"plugin_styles"` with one of `loaded | missing | error | slow |
  late`. `missing`, `error` and `slow` render one sticky line on base-200:
  "<Title> didn't load fully." (with a Reload button for `error` only) or
  "<Title> is still loading."; `loaded` and `late` clear it. The plugin
  notice above wins when both apply. A full page load holds too when the
  plugin ships `plugin.css`: on the dead render that link is `media="print"`
  with an inline `onload` that applies it and releases the hold, so a
  stalled stylesheet can no longer block the parser and leave the region
  blank with no bound (see `assign_hold/3`).

  The nested view runs in its own process, monitored by this one, so a
  nested view that crashes (its module purged mid-event, say) never takes
  this page down with it.
  """
  use PlatformWeb, :live_view

  alias Platform.Extensions
  alias Platform.Plugins
  alias Platform.Plugins.Assets
  alias Platform.Plugins.Kit
  alias Platform.Tenancy
  alias PlatformWeb.ExtensionPageLive.NotFoundError

  @impl true
  def mount(%{"prefix" => prefix} = params, _session, socket) do
    user = socket.assigns[:current_user_record]
    page = Extensions.live_page_for(prefix)

    if is_nil(page) or not match?(%{id: id} when is_binary(id), user) or
         Tenancy.external_user?(user) do
      raise NotFoundError
    end

    title = Map.get(page, :title) || prefix
    plugin = Plugins.page_plugin(prefix)

    if plugin && connected?(socket), do: Plugins.subscribe()

    # The shell's top bar names the surface from the LiveView module; this
    # one module serves every page, so it names the page instead.
    {:ok,
     socket
     |> assign(:plugin, plugin)
     |> assign(:plugin_stamp, plugin && Assets.stamp(plugin))
     |> assign(:plugin_css, plugin && Assets.exists?(plugin, "plugin.css") && plugin)
     |> assign(:plugin_notice, nil)
     |> assign_hold(plugin, socket)
     |> assign(:style_state, nil)
     |> assign(:title, title)
     |> assign(:page_title, title)
     |> assign(:active_module, title)
     |> assign(:current_path, "/m/" <> prefix)
     |> assign(:page_view, page.live_view)
     |> assign(:child_id, "ext-page-" <> prefix)
     |> assign(:child_session, child_session(user, params))}
  end

  # The hold's timings (task 01a25388). The hook carries the same values
  # (plugin_style_hold.js); a test pins that they match.
  @loading_line_ms 400
  @hold_ms 3_000
  @hold_bound_ms 15_000
  @style_states ~w(loaded missing error slow late)

  @doc false
  def hold_timings,
    do: %{loading_line_ms: @loading_line_ms, hold_ms: @hold_ms, hold_bound_ms: @hold_bound_ms}

  @max_query_keys 16
  @max_key_bytes 64
  @max_value_bytes 512

  defp child_session(user, params) do
    case forwarded_query(params) do
      query when map_size(query) == 0 -> %{"user_id" => user.id}
      query -> %{"user_id" => user.id, "query" => query}
    end
  end

  # The URL's query as untrusted data: string key => string value only,
  # bounded in count and size. `prefix` is the route's own segment.
  defp forwarded_query(params) do
    params
    |> Map.delete("prefix")
    |> Enum.filter(fn {key, value} ->
      is_binary(key) and is_binary(value) and byte_size(key) in 1..@max_key_bytes and
        byte_size(value) <= @max_value_bytes
    end)
    |> Enum.sort()
    |> Enum.take(@max_query_keys)
    |> Map.new()
  end

  # Which mounts hold the plugin's content (task 01a25388):
  #
  #   * a live navigation (`_live_referer` in the connect params): always,
  #     because its stylesheet links arrive in a patch, which never blocks
  #     rendering;
  #   * a full page load (the dead render and its connect): only when the
  #     plugin ships `plugin.css`. On the dead render that link is rendered
  #     `media="print"` so it cannot block the parser (an unbounded blank
  #     region when the stylesheet stalls); its inline `onload` applies it
  #     and releases the hold, the inline 3 s rule bounds it with no script,
  #     and once connected the hook times it from the navigation start. The
  #     kit itself is already applied by then: the root layout links it in
  #     the head, which blocks the first paint as any head stylesheet does.
  defp assign_hold(socket, plugin, mount_socket) do
    live? = live_navigation?(mount_socket)
    css? = plugin != nil and Assets.exists?(plugin, "plugin.css")

    socket
    |> assign(:plugin_hold, plugin != nil and (live? or css?))
    |> assign(:hold_entry, if(live?, do: "live", else: "load"))
    |> assign(:dead_render, not connected?(mount_socket))
  end

  # A live navigation's join carries `_live_referer`; a full page load's
  # (dead render, then connect) does not.
  defp live_navigation?(socket) do
    connected?(socket) and is_binary((get_connect_params(socket) || %{})["_live_referer"])
  end

  @impl true
  def handle_event("plugin_styles", %{"state" => state}, socket) when state in @style_states do
    style_state = Map.get(%{"missing" => :missing, "error" => :error, "slow" => :slow}, state)
    {:noreply, socket |> assign(:plugin_hold, false) |> assign(:style_state, style_state)}
  end

  def handle_event("plugin_styles", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:plugin_changed, name, change}, %{assigns: %{plugin: name}} = socket)
      when change in [:reloaded, :off] do
    {:noreply, assign(socket, :plugin_notice, change)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # The no-script backstop: the held wrapper reveals itself at @hold_ms and
  # the loading line shows from @loading_line_ms to @hold_ms, whatever the
  # hook does. Mirrors the kit's `pk-still` / `pk-still-reveal`.
  defp hold_css do
    """
    [data-plugin-hold]{visibility:hidden;animation:pk-hold-release 0s linear #{@hold_ms}ms forwards}
    @keyframes pk-hold-release{to{visibility:visible}}
    .plugin-loading-line{visibility:hidden;animation:pk-loading-show 0s linear #{@loading_line_ms}ms forwards,pk-loading-hide 0s linear #{@hold_ms}ms forwards}
    @keyframes pk-loading-show{to{visibility:visible}}
    @keyframes pk-loading-hide{to{visibility:hidden}}
    """
  end

  # The dead render's inline handlers on the body stylesheet links (task
  # 01a25388). `media="print"` keeps a link from blocking the parser;
  # `onload` applies it, records it for the hook (`window.__pkCss`, read when
  # the hook mounts after the socket connects) and, on the plugin's own
  # stylesheet, releases the hold. They run without app.js. The connected
  # render drops all three attributes (a link not yet loaded then simply
  # applies when it loads, watched by the hook).
  defp dead_onload(child_id, release?) do
    record = "this.media='all';(window.__pkCss=window.__pkCss||{})[this.href]='load'"

    if release? do
      ids = Jason.encode!(%{"hold" => child_id <> "-hold", "host" => child_id <> "-host"})

      # The wrapper follows the link in the document; if the sheet loads
      # before the parser has reached it, retry on the next frames.
      record <>
        ";var i=#{ids},n=0,f=function(){var w=document.getElementById(i.hold)," <>
        "h=document.getElementById(i.host);if(!w){if(n++<120)requestAnimationFrame(f);return}" <>
        "w.removeAttribute('data-plugin-hold');if(h){h.removeAttribute('aria-busy');" <>
        "var l=h.querySelector('[data-role=plugin-loading]');if(l)l.hidden=true}};f()"
    else
      record
    end
  end

  defp dead_onerror, do: "(window.__pkCss=window.__pkCss||{})[this.href]='error'"

  @impl true
  def render(assigns) do
    # A runtime plugin's page scrolls in this host, as every core page root
    # does: the shell's main area clips, and a plugin root is a direct flex
    # item of the host. Never `relative`: a plugin root positioned absolutely
    # keeps main as its containing block. Compiled extension pages bring
    # their own scrollers, so their host class stays byte-identical (a class
    # list would render a trailing space for them).
    ~H"""
    <div
      id={@child_id <> "-host"}
      class={
        if @plugin,
          do:
            "flex h-full min-h-0 flex-col overflow-y-auto overflow-x-hidden overscroll-contain clears-tab-bar",
          else: "flex h-full min-h-0 flex-col"
      }
      data-plugin={@plugin}
      data-plugin-v={@plugin_stamp}
      aria-busy={@plugin_hold && "true"}
    >
      <link
        :if={@plugin}
        rel="stylesheet"
        href={Kit.stylesheet_url()}
        data-role="plugin-kit-css"
        media={@dead_render && "print"}
        onload={@dead_render && dead_onload(@child_id, false)}
      />
      <link
        :if={@plugin_css}
        rel="stylesheet"
        href={Assets.url(@plugin_css, "plugin.css")}
        data-role="plugin-css"
        media={@dead_render && "print"}
        onload={@dead_render && dead_onload(@child_id, @plugin_hold)}
        onerror={@dead_render && dead_onerror()}
      />
      <style :if={@plugin_hold} data-role="plugin-hold-style">
        <%= Phoenix.HTML.raw(hold_css()) %>
      </style>
      <p
        :if={@plugin_hold}
        class="plugin-loading-line shrink-0 px-4 py-3 text-sm text-secondary"
        data-role="plugin-loading"
      >
        Loading {@title}…
      </p>
      <div
        :if={@plugin_notice}
        id="plugin-notice"
        role="status"
        class="sticky top-0 z-10 flex w-full shrink-0 items-center gap-3 border-b border-edge bg-base-200 px-4 py-2 text-sm text-base-content"
        data-role="plugin-notice"
        data-notice={@plugin_notice}
      >
        <span class="min-w-0 flex-1">
          {if @plugin_notice == :reloaded,
            do: "#{@title} was updated. Reload to keep editing.",
            else: "#{@title} is unavailable right now."}
        </span>
        <button
          :if={@plugin_notice == :reloaded}
          type="button"
          phx-click={JS.dispatch("plugin:reload")}
          class="btn btn-sm shrink-0 whitespace-nowrap"
          data-role="plugin-reload"
        >
          Reload
        </button>
      </div>
      <div
        :if={@style_state && !@plugin_notice}
        class="sticky top-0 z-10 flex w-full shrink-0 flex-wrap items-center gap-x-3 border-b border-edge bg-base-200 px-4 py-1 text-sm text-secondary"
        data-role="plugin-style-notice"
        data-state={@style_state}
      >
        <span class="min-w-0 flex-1 py-2">
          {if @style_state == :slow,
            do: "#{@title} is still loading.",
            else: "#{@title} didn't load fully."}
        </span>
        <button
          :if={@style_state == :error}
          type="button"
          phx-click={JS.dispatch("plugin:reload")}
          class="inline-flex min-h-11 shrink-0 items-center px-2 text-primary hover:underline focus-visible:underline focus-visible:outline-none"
          data-role="plugin-style-reload"
        >
          Reload
        </button>
      </div>
      <%= if @plugin_notice != :off do %>
        <%= if @plugin do %>
          <div
            id={@child_id <> "-hold"}
            data-role="plugin-hold"
            data-plugin-hold={@plugin_hold}
            data-hold-entry={@hold_entry}
            data-title={@title}
            phx-hook="PluginStyleHold"
            style="display:contents"
          >
            {live_render(@socket, @page_view, id: @child_id, session: @child_session)}
          </div>
        <% else %>
          {live_render(@socket, @page_view, id: @child_id, session: @child_session)}
        <% end %>
      <% end %>
    </div>
    """
  end
end
