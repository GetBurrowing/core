defmodule PlatformWeb.PluginKitIsolationTest do
  @moduledoc """
  The plugin kit leaves every page without a plugin byte-identical (task
  01a24f2c stage 1, design canvas 01a24f33 "Byte-identical constraint").

    (a) `/admin` and an extension page that is not a plugin's carry no kit
        link and no kit class;
    (b) core's main stylesheet cannot pick the kit up: no Tailwind `@source`
        covers the kit module's own source file, and app.css does not import
        the kit stylesheet;
    (c) a plugin's page links the kit stylesheet exactly once, and the
        `kit_probe` fixture, loaded through the real loader, renders a kit
        block in reading density.

  POSITIVE CONTROL for (a): the same assertions find the kit on (c)'s page.

  NOT async: the extensions list, the plugins directory and the active
  plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.FixtureExtension
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Kit, Loader}
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @app_css Path.expand("../../assets/css/app.css", __DIR__)

  defp user!(org_id, role) do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "plugin-kit-iso-#{n}@example.com",
        name: "Plugin kit iso #{n}",
        oidc_sub: "plugin-kit-iso-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: role})
    |> Repo.insert!()

    user
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  # Classes, never raw text: a random token in the page could hold "pk-".
  defp kit_classes(html) do
    html |> LazyHTML.from_document() |> LazyHTML.query("[class*='pk-']") |> Enum.count()
  end

  defp kit_links(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("link[data-role='plugin-kit-css']")
    |> Enum.count()
  end

  describe "(a) pages without a plugin" do
    test "/admin carries no kit link and no kit class", %{conn: conn} do
      admin = user!(Tenancy.get_org_by_slug!("acme").id, "admin")
      conn = conn |> login(admin) |> get("/admin")

      html = html_response(conn, 200)
      assert html =~ "/assets/css/app"
      refute html =~ "plugin-kit"
      assert kit_links(html) == 0
      assert kit_classes(html) == 0
      # Stage 2: the canvas block never reaches a page without a plugin.
      refute html =~ "pk-canvas"
    end

    test "an extension page that is not a plugin's carries no kit link", %{conn: conn} do
      FixtureExtension.register()

      member =
        user!(
          Platform.TenancyFixtures.tenant_org_id("kit-iso-#{System.unique_integer([:positive])}"),
          "member"
        )

      conn = login(conn, member)

      html = conn |> get("/m/fixture") |> html_response(200)
      assert html =~ "ext-page-fixture-host"
      refute html =~ "plugin-kit"
      assert kit_classes(html) == 0
      refute html =~ "pk-canvas"

      {:ok, view, live_html} = live(conn, "/m/fixture")
      refute live_html =~ "plugin-kit"
      refute has_element?(view, "[data-role='plugin-kit-css']")
    end
  end

  describe "(b) core's main stylesheet" do
    test "no @source covers the kit module's source, and app.css never imports kit.css" do
      css = File.read!(@app_css)
      css_dir = Path.dirname(@app_css)

      sources =
        ~r/@source\s+(?:not\s+)?"([^"]+)"/
        |> Regex.scan(css, capture: :all_but_first)
        |> Enum.map(fn [path] -> Path.expand(path, css_dir) end)

      assert sources != [], "the positive control: app.css names its Tailwind sources"
      assert Enum.any?(sources, &String.ends_with?(&1, "lib/platform_web"))

      kit_source = Kit.module_info(:compile)[:source] |> to_string() |> Path.expand()
      assert File.exists?(kit_source)

      covering =
        Enum.filter(sources, fn dir ->
          kit_source == dir or String.starts_with?(kit_source, dir <> "/")
        end)

      assert covering == [], "a Tailwind @source covers #{kit_source}: #{inspect(covering)}"

      stylesheet = Application.app_dir(:platform, "priv/plugin_kit/kit.css")
      assert File.exists?(stylesheet)

      covering_css =
        Enum.filter(sources, fn dir ->
          String.starts_with?(Path.expand(stylesheet), dir <> "/")
        end)

      assert covering_css == []
      refute css =~ "kit.css"
      refute css =~ "plugin_kit"
      refute css =~ "pk-markdown"
    end
  end

  describe "(c) a plugin's page" do
    setup %{conn: conn} do
      root = PluginFixtures.plugins_dir!()
      PluginFixtures.copy_fixture!(root, "kit_probe")
      {:ok, _module} = Loader.load(root, "kit_probe")

      member =
        user!(
          Platform.TenancyFixtures.tenant_org_id("kit-iso-#{System.unique_integer([:positive])}"),
          "member"
        )

      %{conn: login(conn, member)}
    end

    test "links the kit stylesheet exactly once, ahead of the plugin's own", %{conn: conn} do
      html = conn |> get("/m/kit_probe") |> html_response(200)
      assert kit_links(html) == 1
      assert html =~ ~s(href="#{Kit.stylesheet_url()}")

      {kit_at, _} = :binary.match(html, ~s(data-role="plugin-kit-css"))
      {plugin_at, _} = :binary.match(html, ~s(data-role="plugin-css"))
      assert kit_at < plugin_at

      {:ok, view, _html} = live(conn, "/m/kit_probe")

      assert has_element?(
               view,
               "link[rel='stylesheet'][data-role='plugin-kit-css'][href='#{Kit.stylesheet_url()}']"
             )
    end

    test "kit_probe renders a kit block in reading density and one in compact", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/m/kit_probe")
      child = find_live_child(view, "ext-page-kit_probe")
      assert child
      assert has_element?(child, "#kit-probe-md-reading.pk-markdown.pk-reading")
      assert has_element?(child, "#kit-probe-md-compact.pk-markdown.pk-compact.chat-markdown")
      # The page's own h1 is the only h1: the agent's # became an h2.
      html = render(child)
      assert html |> LazyHTML.from_fragment() |> LazyHTML.query("h1") |> Enum.count() == 1
      assert has_element?(child, "#kit-probe-md-reading h2", "Keeping bees")
      refute html =~ "<script"
      assert has_element?(child, "#kit-probe-md-reading .pk-scroll[role='region'] table")
    end
  end
end
