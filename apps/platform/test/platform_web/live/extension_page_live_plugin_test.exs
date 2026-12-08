defmodule PlatformWeb.ExtensionPageLivePluginTest do
  @moduledoc """
  A runtime plugin's page at `/m/:prefix` (task 01a241aa stage 3,
  `0065-runtime-plugins.md § 6. Pages, assets, the rail entry and admin status (stage 3)`): served through the existing seam with no new route, its CSS
  linked, and the live notices (design canvas G11 and G12) when the plugin
  is reloaded or switched off under an open page.

  POSITIVE CONTROL: the `counter` fixture's page renders inside the shell
  for a member, so each notice and each absence below is measured on a page
  that really is the plugin's.

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Assets, Loader}
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  defp member! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "plugin-page-#{n}@example.com",
        name: "Plugin page #{n}",
        oidc_sub: "plugin-page-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.tenant_org_id("plugin-page-#{n}"),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  setup %{conn: conn} do
    root = PluginFixtures.load_counter!()
    %{root: root, conn: login(conn, member!())}
  end

  test "the plugin's page is served at /m/<prefix> inside the shell, with its CSS linked",
       %{conn: conn} do
    {:ok, view, html} = live(conn, "/m/counter")

    assert html =~ "data-bottom-rail"
    child = find_live_child(view, "ext-page-counter")
    assert child
    assert has_element?(child, "#counter-root[phx-hook='PluginHook'][data-plugin='counter']")

    stamp = Assets.stamp("counter")
    assert stamp > 0

    assert has_element?(
             view,
             "#ext-page-counter-host[data-plugin='counter'][data-plugin-v='#{stamp}']"
           )

    assert has_element?(
             view,
             "link[rel='stylesheet'][data-role='plugin-css'][href='/plugin-assets/counter/plugin.css?v=#{stamp}']"
           )

    refute has_element?(view, "[data-role='plugin-notice']")
  end

  test "the plugin kit stylesheet is linked once, ahead of the plugin's own (task 01a24f2c)",
       %{conn: conn} do
    {:ok, view, html} = live(conn, "/m/counter")

    assert has_element?(
             view,
             "link[rel='stylesheet'][data-role='plugin-kit-css'][href='#{Platform.Plugins.Kit.stylesheet_url()}']"
           )

    assert length(String.split(html, ~s(data-role="plugin-kit-css"))) == 2
    {kit_at, _} = :binary.match(html, ~s(data-role="plugin-kit-css"))
    {plugin_at, _} = :binary.match(html, ~s(data-role="plugin-css"))
    assert kit_at < plugin_at
  end

  test "no stylesheet link when the plugin ships no plugin.css", %{conn: conn, root: root} do
    File.rm!(Path.join(root, "counter/assets/plugin.css"))
    {:ok, view, _html} = live(conn, "/m/counter")

    assert find_live_child(view, "ext-page-counter")
    refute has_element?(view, "[data-role='plugin-css']")
  end

  test "a reload shows the updated line with a Reload button and keeps the page running",
       %{conn: conn, root: root} do
    {:ok, view, _html} = live(conn, "/m/counter")

    {:ok, _} = Loader.reload(root, "counter")

    assert render(view) =~ "Counter was updated. Reload to keep editing."

    assert has_element?(
             view,
             "[data-role='plugin-notice'][data-notice='reloaded'][role='status']"
           )

    assert has_element?(view, "[data-role='plugin-reload']", "Reload")

    # The nested view still answers: an edit already typed is not dropped.
    child = find_live_child(view, "ext-page-counter")
    assert child |> element("#counter") |> render_click() =~ ">1<"

    # Reload is the browser's own reload at the current URL (the plugin may
    # keep state in the query, e.g. `?sheet=`), never a server push that
    # redirects to the bare `/m/counter`.
    button = view |> element("[data-role='plugin-reload']") |> render()
    assert button =~ ~s(&quot;dispatch&quot;)
    assert button =~ ~s(&quot;plugin:reload&quot;)
    refute button =~ ~s(&quot;push&quot;)

    # The click sends nothing to the server: LiveViewTest finds no push.
    assert_raise ArgumentError, ~r/no push or navigation command/, fn ->
      view |> element("[data-role='plugin-reload']") |> render_click()
    end

    assert Process.alive?(view.pid)
    assert render(view) =~ "Counter was updated. Reload to keep editing."
  end

  test "switching the plugin off shows the unavailable line, drops the nested view, and the host survives",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m/counter")
    child = find_live_child(view, "ext-page-counter")
    ref = Process.monitor(child.pid)

    :ok = Loader.unload("counter")

    html = render(view)
    assert html =~ "Counter is unavailable right now."
    refute html =~ "Reload to keep editing"
    refute has_element?(view, "[data-role='plugin-reload']")
    # No admin detail for a member.
    refute html =~ "Switched off"
    refute find_live_child(view, "ext-page-counter")
    assert Process.alive?(view.pid)
    assert_receive {:DOWN, ^ref, :process, _, _reason}, 2_000
  end

  # LiveViewTest's client proxy stops the WHOLE test view when any nested
  # view exits abnormally (a harness rule; the browser client rejoins the
  # child instead), so a crash cannot be staged here. What keeps the host
  # alive in production is that the nested view is its own process and is
  # not linked to the host (LiveView's channel monitors its parent); that is
  # what this asserts. The purge path itself is the "switched off" test above.
  test "the nested view is its own process, not linked to the host", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m/counter")
    child = find_live_child(view, "ext-page-counter")

    refute child.pid == view.pid
    {:links, host_links} = Process.info(view.pid, :links)
    {:links, child_links} = Process.info(child.pid, :links)
    refute child.pid in host_links
    refute view.pid in child_links
  end

  test "another plugin's change, or a stray message, leaves the page alone", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m/counter")

    send(view.pid, {:plugin_changed, "other", :off})
    send(view.pid, :stray)

    refute render(view) =~ "unavailable right now"
    assert find_live_child(view, "ext-page-counter")
  end

  test "a built-in module's page carries no plugin attributes and no stylesheet", %{conn: conn} do
    Platform.FixtureExtension.register()
    {:ok, view, _html} = live(conn, "/m/fixture")

    assert has_element?(view, "#ext-page-fixture-host")
    refute has_element?(view, "#ext-page-fixture-host[data-plugin]")
    refute has_element?(view, "[data-role='plugin-css']")
  end

  @hook_js Path.expand("../../../assets/js/hooks/plugin_style_hold.js", __DIR__)

  # LiveView sends `_live_referer` in the connect params of a live navigation
  # only; a full page load's connect does not carry it.
  defp live_navigated(conn, path) do
    conn
    |> put_connect_params(%{"_live_referer" => "http://www.example.com/tasks"})
    |> live(path)
  end

  describe "holding the content until its stylesheets apply (task 01a25388 stage 2)" do
    test "a live-navigated mount holds the nested view and shows the loading line",
         %{conn: conn} do
      {:ok, view, _html} = live_navigated(conn, "/m/counter")

      assert has_element?(
               view,
               "#ext-page-counter-host > #ext-page-counter-hold[data-role='plugin-hold'][data-plugin-hold][phx-hook='PluginStyleHold'][style='display:contents']"
             )

      assert has_element?(view, "#ext-page-counter-hold #ext-page-counter")
      assert has_element?(view, "#ext-page-counter-host[aria-busy='true']")

      assert has_element?(
               view,
               "#ext-page-counter-host > [data-role='plugin-loading']",
               "Loading Counter…"
             )

      assert has_element?(view, "#ext-page-counter-host > style[data-role='plugin-hold-style']")
      refute has_element?(view, "[data-role='plugin-style-reload']")
      refute has_element?(view, "[data-role='plugin-style-notice']")

      html = render(view)

      assert html =~
               "[data-plugin-hold]{visibility:hidden;animation:pk-hold-release 0s linear 3000ms forwards}"

      assert html =~
               "pk-loading-show 0s linear 400ms forwards,pk-loading-hide 0s linear 3000ms forwards"
    end

    for {state, copy, reload?} <- [
          {"missing", "Counter didn&#39;t load fully.", false},
          {"error", "Counter didn&#39;t load fully.", true},
          {"slow", "Counter is still loading.", false}
        ] do
      test "the #{state} state ends the hold and shows its line", %{conn: conn} do
        {:ok, view, _html} = live_navigated(conn, "/m/counter")

        html =
          view
          |> element("#ext-page-counter-hold")
          |> render_hook("plugin_styles", %{"state" => unquote(state)})

        assert html =~ unquote(copy)

        assert has_element?(
                 view,
                 "[data-role='plugin-style-notice'][data-state='#{unquote(state)}']"
               )

        assert has_element?(
                 view,
                 "[data-role='plugin-style-notice'].sticky.bg-base-200.text-secondary"
               )

        assert has_element?(view, "[data-role='plugin-style-reload']") == unquote(reload?)
        refute has_element?(view, "[data-plugin-hold]")
        refute has_element?(view, "[data-role='plugin-loading']")
        refute has_element?(view, "[data-role='plugin-hold-style']")
        refute has_element?(view, "#ext-page-counter-host[aria-busy]")
        assert has_element?(view, "#ext-page-counter-hold #ext-page-counter")
      end
    end

    test "the Reload button dispatches the existing plugin:reload", %{conn: conn} do
      {:ok, view, _html} = live_navigated(conn, "/m/counter")

      element(view, "#ext-page-counter-hold")
      |> render_hook("plugin_styles", %{"state" => "error"})

      [click] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-role='plugin-style-reload']")
        |> LazyHTML.attribute("phx-click")

      assert click =~ "plugin:reload"

      assert has_element?(
               view,
               "[data-role='plugin-style-reload'].text-primary.min-h-11",
               "Reload"
             )
    end

    test "loaded and late clear the hold and any line", %{conn: conn} do
      {:ok, view, _html} = live_navigated(conn, "/m/counter")
      hold = element(view, "#ext-page-counter-hold")

      render_hook(hold, "plugin_styles", %{"state" => "loaded"})
      refute has_element?(view, "[data-plugin-hold]")
      refute has_element?(view, "[data-role='plugin-style-notice']")

      render_hook(hold, "plugin_styles", %{"state" => "slow"})
      assert has_element?(view, "[data-role='plugin-style-notice']")
      render_hook(hold, "plugin_styles", %{"state" => "late"})
      refute has_element?(view, "[data-role='plugin-style-notice']")
    end

    test "an unknown state is ignored", %{conn: conn} do
      {:ok, view, _html} = live_navigated(conn, "/m/counter")
      hold = element(view, "#ext-page-counter-hold")

      render_hook(hold, "plugin_styles", %{"state" => "exploded"})
      render_hook(hold, "plugin_styles", %{"nope" => true})
      assert has_element?(view, "[data-plugin-hold]")
      refute has_element?(view, "[data-role='plugin-style-notice']")
    end

    test "the plugin notice wins over the style line", %{conn: conn} do
      {:ok, view, _html} = live_navigated(conn, "/m/counter")

      element(view, "#ext-page-counter-hold")
      |> render_hook("plugin_styles", %{"state" => "slow"})

      send(view.pid, {:plugin_changed, "counter", :reloaded})

      assert has_element?(view, "[data-role='plugin-notice']")
      refute has_element?(view, "[data-role='plugin-style-notice']")
    end

    # Stage 4 (review round 1, row 13): a full load is bounded too. The dead
    # render's body links are `media="print"`, so a stalled plugin.css can no
    # longer block the parser; the hold, its inline 3 s rule and the loading
    # line are there, and the plugin link's inline onload applies it and
    # releases the hold.
    test "a full page load holds when the plugin ships plugin.css, with links that cannot block the parser",
         %{conn: conn} do
      html = conn |> get("/m/counter") |> html_response(200)
      doc = LazyHTML.from_document(html)

      hold =
        LazyHTML.query(doc, "#ext-page-counter-hold[data-role='plugin-hold'][data-plugin-hold]")

      assert Enum.count(hold) == 1
      assert LazyHTML.attribute(hold, "data-hold-entry") == ["load"]

      assert html =~
               "[data-plugin-hold]{visibility:hidden;animation:pk-hold-release 0s linear 3000ms forwards}"

      assert doc |> LazyHTML.query("#ext-page-counter-host[aria-busy='true']") |> Enum.count() ==
               1

      assert doc |> LazyHTML.query("[data-role='plugin-loading']") |> Enum.count() == 1

      for role <- ["plugin-kit-css", "plugin-css"] do
        link = LazyHTML.query(doc, "link[data-role='#{role}']")
        assert LazyHTML.attribute(link, "media") == ["print"], "#{role} must not block the parser"
        [onload] = LazyHTML.attribute(link, "onload")
        assert onload =~ "this.media='all'"
        assert onload =~ "window.__pkCss"
      end

      [plugin_onload] =
        doc |> LazyHTML.query("link[data-role='plugin-css']") |> LazyHTML.attribute("onload")

      assert plugin_onload =~ "removeAttribute('data-plugin-hold')"
      assert plugin_onload =~ "ext-page-counter-hold"

      [kit_onload] =
        doc |> LazyHTML.query("link[data-role='plugin-kit-css']") |> LazyHTML.attribute("onload")

      refute kit_onload =~ "data-plugin-hold"

      assert doc
             |> LazyHTML.query("link[data-role='plugin-css']")
             |> LazyHTML.attribute("onerror") == [
               "(window.__pkCss=window.__pkCss||{})[this.href]='error'"
             ]

      # The connected mount of the same load keeps the hold (the hook bounds
      # it from the navigation start) and renders plain links.
      {:ok, view, _html} = live(conn, "/m/counter")

      assert has_element?(
               view,
               "#ext-page-counter-hold[data-plugin-hold][data-hold-entry='load']"
             )

      assert has_element?(
               view,
               "link[data-role='plugin-css']:not([media]):not([onload]):not([onerror])"
             )

      assert has_element?(view, "link[data-role='plugin-kit-css']:not([media]):not([onload])")
    end

    test "a full load of a plugin with no plugin.css is not held", %{conn: conn, root: root} do
      File.rm!(Path.join(root, "counter/assets/plugin.css"))
      html = conn |> get("/m/counter") |> html_response(200)
      doc = LazyHTML.from_document(html)

      assert doc |> LazyHTML.query("#ext-page-counter-hold") |> Enum.count() == 1
      assert doc |> LazyHTML.query("[data-plugin-hold]") |> Enum.count() == 0
      refute html =~ "plugin-hold-style"
      refute html =~ "Loading Counter"

      {:ok, view, _html} = live(conn, "/m/counter")
      refute has_element?(view, "[data-plugin-hold]")

      {:ok, live_view, _html} = live_navigated(conn, "/m/counter")
      assert has_element?(live_view, "[data-plugin-hold][data-hold-entry='live']")
    end

    test "a built-in module's page has no hold wrapper and no inline style", %{conn: conn} do
      Platform.FixtureExtension.register()
      {:ok, view, html} = live_navigated(conn, "/m/fixture")

      refute has_element?(view, "[data-role='plugin-hold']")
      refute has_element?(view, "[data-plugin-hold]")
      refute has_element?(view, "[data-role='plugin-loading']")
      refute html =~ "plugin-hold-style"
    end

    test "the hook's timings match the server's" do
      source = File.read!(@hook_js)

      js =
        for name <- ~w(LOADING_LINE_MS HOLD_MS HOLD_BOUND_MS), into: %{} do
          [_, value] = Regex.run(~r/export const #{name} = (\d+)/, source)
          {name, String.to_integer(value)}
        end

      timings = PlatformWeb.ExtensionPageLive.hold_timings()

      assert js == %{
               "LOADING_LINE_MS" => timings.loading_line_ms,
               "HOLD_MS" => timings.hold_ms,
               "HOLD_BOUND_MS" => timings.hold_bound_ms
             }
    end
  end
end
