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
end
