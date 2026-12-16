defmodule PlatformWeb.PluginPageScrollTest do
  @moduledoc """
  A runtime plugin's page scrolls in the ExtensionPageLive host (task
  01a24fcc stage 1). The shell's main area clips, and LiveView renders a
  nested view's container with `display: contents`, so a plugin root taller
  than the host overflows into main and is cut off unless the host scrolls.

    (1) `/m/tall_page` (a fixture with no scroll or height styling of its
        own): the host carries `overflow-y-auto overflow-x-hidden
        overscroll-contain clears-tab-bar`, never `relative`, and the last
        row renders inside it;
    (2) `/m/kit_probe` (a plugin whose root scrolls itself): the same host;
    (3) `/m/fixture` (a compiled extension page, not a plugin's): the host
        class is exactly what it was, `flex h-full min-h-0 flex-col`;
    (4) `/admin`: no plugin host and no scrolling host, with plugins loaded;
    (5) the hold wrapper (task 01a25388 stage 2) adds no box: it is
        `display:contents` with no class, so it is never positioned and
        never scrolls, and `#kit-probe-root` / `#tall-page-end` stay inside
        the scrolling host, on a full load and on a live navigation.

  MUTATION: reverting only the host class turns (1) and (2) red while (3)
  and (4) stay green.

  NOT async: the extensions list, the plugins directory and the active
  plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.FixtureExtension
  alias Platform.PluginFixtures
  alias Platform.Plugins.Loader
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @scroll_tokens ~w(overflow-y-auto overflow-x-hidden overscroll-contain clears-tab-bar)
  @compiled_host_class "flex h-full min-h-0 flex-col"

  defp user!(org_id, role) do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "plugin-scroll-#{n}@example.com",
        name: "Plugin scroll #{n}",
        oidc_sub: "plugin-scroll-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: role})
    |> Repo.insert!()

    user
  end

  defp member!, do: user!(Platform.TenancyFixtures.tenant_org_id("plugin-scroll-org"), "member")

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  # The host's class attribute, read from a whole document.
  defp host_class(html, selector) do
    nodes = html |> LazyHTML.from_document() |> LazyHTML.query(selector)
    assert Enum.count(nodes) == 1, "expected exactly one #{selector}"
    [class] = LazyHTML.attribute(nodes, "class")
    class
  end

  defp count(html, selector) do
    html |> LazyHTML.from_document() |> LazyHTML.query(selector) |> Enum.count()
  end

  defp assert_scrolling_host(class) do
    tokens = String.split(class)

    for token <- ["flex", "h-full", "min-h-0", "flex-col" | @scroll_tokens] do
      assert token in tokens, "host class #{inspect(class)} lacks #{token}"
    end

    refute "relative" in tokens, "host class #{inspect(class)} must not be relative"
  end

  setup %{conn: conn} do
    root = PluginFixtures.plugins_dir!()

    for name <- ["tall_page", "kit_probe"] do
      PluginFixtures.copy_fixture!(root, name)
      {:ok, _module} = Loader.load(root, name)
    end

    %{conn: conn}
  end

  test "(1) /m/tall_page: the host scrolls and holds the last row", %{conn: conn} do
    conn = login(conn, member!())

    html = conn |> get("/m/tall_page") |> html_response(200)
    assert_scrolling_host(host_class(html, "#ext-page-tall_page-host"))
    assert count(html, "#ext-page-tall_page-host #tall-page-end") == 1
    assert count(html, "#ext-page-tall_page-host #tall-row-150") == 1
    assert count(html, "#ext-page-tall_page-host #tall-page-wide") == 1

    {:ok, view, _html} = live(conn, "/m/tall_page")
    live_html = render(view)
    assert_scrolling_host(host_class(live_html, "#ext-page-tall_page-host"))
    assert count(live_html, "#ext-page-tall_page-host #tall-page-end") == 1

    child = find_live_child(view, "ext-page-tall_page")
    assert child
    assert has_element?(child, "#tall-page-end", "End of page")
    # The fixture's root carries no scroll or height styling of its own.
    root = child |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#tall-page-root")
    assert LazyHTML.attribute(root, "class") == []
    assert LazyHTML.attribute(root, "style") == []
  end

  test "(2) /m/kit_probe: a self-scrolling plugin gets the same host", %{conn: conn} do
    conn = login(conn, member!())

    html = conn |> get("/m/kit_probe") |> html_response(200)
    assert_scrolling_host(host_class(html, "#ext-page-kit_probe-host"))
    assert count(html, "#ext-page-kit_probe-host #kit-probe-root") == 1

    {:ok, view, _html} = live(conn, "/m/kit_probe")
    assert_scrolling_host(host_class(render(view), "#ext-page-kit_probe-host"))
  end

  test "(3) /m/fixture: a compiled extension page's host is unchanged", %{conn: conn} do
    FixtureExtension.register()
    conn = login(conn, member!())

    html = conn |> get("/m/fixture") |> html_response(200)
    assert host_class(html, "#ext-page-fixture-host") == @compiled_host_class
    assert count(html, "#ext-page-fixture-host[data-plugin]") == 0

    {:ok, view, _html} = live(conn, "/m/fixture")
    assert host_class(render(view), "#ext-page-fixture-host") == @compiled_host_class
  end

  test "(4) /admin: no plugin host and no scrolling host", %{conn: conn} do
    admin = user!(Tenancy.get_org_by_slug!("acme").id, "admin")
    html = conn |> login(admin) |> get("/admin") |> html_response(200)

    assert html =~ "/assets/css/app"
    assert count(html, "[id$='-host'][data-plugin]") == 0
    assert count(html, "[id$='-host'].overflow-x-hidden.overscroll-contain") == 0
  end

  test "(5) the hold wrapper is not positioned, has no overflow, and keeps content in the host",
       %{conn: conn} do
    conn = login(conn, member!())

    for {prefix, inner} <- [{"tall_page", "#tall-page-end"}, {"kit_probe", "#kit-probe-root"}] do
      hold = "#ext-page-#{prefix}-host > #ext-page-#{prefix}-hold"

      html = conn |> get("/m/#{prefix}") |> html_response(200)
      assert_contents_only(html, hold)
      assert count(html, "#{hold} #{inner}") == 1

      {:ok, view, _html} =
        conn
        |> put_connect_params(%{"_live_referer" => "http://www.example.com/tasks"})
        |> live("/m/#{prefix}")

      live_html = render(view)
      assert count(live_html, "#{hold}[data-plugin-hold]") == 1
      assert_contents_only(live_html, hold)
      assert_scrolling_host(host_class(live_html, "#ext-page-#{prefix}-host"))
      assert count(live_html, "#ext-page-#{prefix}-host #{inner}") == 1
    end
  end

  defp assert_contents_only(html, selector) do
    nodes = html |> LazyHTML.from_document() |> LazyHTML.query(selector)
    assert Enum.count(nodes) == 1, "expected exactly one #{selector}"
    assert LazyHTML.attribute(nodes, "style") == ["display:contents"]
    assert LazyHTML.attribute(nodes, "class") == []
  end
end
