defmodule PlatformWeb.PluginKitHeadTest do
  @moduledoc """
  The plugin kit stylesheet in the root layout's head (task 01a25388 stage
  1): on an install with a runtime plugin on, a signed-in, non-external
  person's pages link `Platform.Plugins.Kit.stylesheet_url/0` once in the
  head, so a plugin page reached by live navigation paints with the kit
  already applied. Gated by `Platform.Plugins.kit_in_head?/1`.

    1. BYTE-IDENTICAL, differential: `/admin` with no plugin on, then with
       `kit_probe` loaded, differ by exactly the one head link line; the
       no-plugins render has no "plugin-kit" at all;
    2. plugins on: exactly one head link, after the app.css link and before
       the app.js script;
    3. a signed-out page and an external user's page carry no head link with
       a plugin on (the stylesheet route redirects or 404s for them).

  MUTATION: with the condition forced to `true`, tests 1 and 3 fail.

  NOT async: the plugins directory and the active plugin list are
  node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [where: 2]

  alias Platform.Accounts.User
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Kit, Loader}
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @head_role ~s(data-role="plugin-kit-css-head")

  defp user!(org_id, role, external? \\ false) do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "plugin-kit-head-#{n}@example.com",
        name: "Plugin kit head #{n}",
        oidc_sub: "plugin-kit-head-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: org_id,
      role: role,
      external: external?
    })
    |> Repo.insert!()

    user
  end

  defp tenant_org! do
    Platform.TenancyFixtures.tenant_org_id("kit-head-#{System.unique_integer([:positive])}")
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp load_kit_probe! do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "kit_probe")
    {:ok, _module} = Loader.load(root, "kit_probe")
    :ok
  end

  # Per-response values only: the CSRF token, and LiveView's signed session
  # and static tokens and generated view id, which change on every request
  # whatever the install. Nothing else is touched.
  defp normalise(html) do
    html
    |> String.replace(~r/(name="csrf-token" content=")[^"]*"/, "\\1CSRF\"")
    |> String.replace(~r/(data-phx-session=")[^"]*"/, "\\1SESSION\"")
    |> String.replace(~r/(data-phx-static=")[^"]*"/, "\\1STATIC\"")
    |> String.replace(~r/\bphx-[A-Za-z0-9_-]{16,}\b/, "phx-ID")
  end

  defp head_links(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("head link[data-role='plugin-kit-css-head']")
    |> Enum.to_list()
  end

  defp admin_html(conn, admin) do
    conn |> recycle() |> login(admin) |> get("/admin") |> html_response(200)
  end

  test "1. /admin differs by exactly the one head link line once a plugin is on",
       %{conn: conn} do
    admin = user!(Tenancy.get_org_by_slug!("acme").id, "admin")

    # The plugins directory is set before the first render, with no plugin in
    # it: /admin shows its Plugins card whenever runtime plugins are switched
    # on (`Platform.Plugins.Config.enabled?/0`), so setting the directory
    # between the renders would add that card to the difference. What is
    # measured is loading one plugin, nothing else.
    root = PluginFixtures.plugins_dir!()
    assert Platform.Plugins.Registry.active_entries() == []

    before = conn |> admin_html(admin) |> normalise()
    assert before =~ "/assets/css/app"
    refute before =~ "plugin-kit"

    PluginFixtures.copy_fixture!(root, "kit_probe")
    {:ok, _module} = Loader.load(root, "kit_probe")
    after_ = conn |> admin_html(admin) |> normalise()

    diff = List.myers_difference(String.split(before, "\n"), String.split(after_, "\n"))
    removed = for {:del, lines} <- diff, line <- lines, do: line
    added = for {:ins, lines} <- diff, line <- lines, do: line

    # With no plugin on, the `:if` link renders nothing and leaves its line's
    # indentation behind; that whitespace-only line is the only one replaced.
    assert Enum.all?(removed, &(String.trim(&1) == "")) and length(removed) <= 1,
           "lines removed or changed besides the head link: #{inspect(removed)}"

    # The link renders inside an EEx block, so it may bring its own
    # indentation lines; what matters is one non-blank line, the link.
    assert [line] = Enum.reject(added, &(String.trim(&1) == ""))
    assert String.trim(line) =~ ~r/^<link [^>]*#{Regex.escape(@head_role)}[^>]*>$/
    assert line =~ ~s(href="#{Kit.stylesheet_url()}")
  end

  test "2. plugins on: one head link to the kit, after app.css and before app.js",
       %{conn: conn} do
    load_kit_probe!()
    admin = user!(Tenancy.get_org_by_slug!("acme").id, "admin")
    html = admin_html(conn, admin)

    assert [link] = head_links(html)
    assert LazyHTML.attribute(link, "href") == [Kit.stylesheet_url()]
    assert LazyHTML.attribute(link, "rel") == ["stylesheet"]
    assert length(String.split(html, @head_role)) == 2

    {app_css, _} = :binary.match(html, "/assets/css/app")
    {head_link, _} = :binary.match(html, @head_role)
    {app_js, _} = :binary.match(html, "/assets/js/app")
    {head_end, _} = :binary.match(html, "</head>")
    assert app_css < head_link
    assert head_link < app_js
    assert head_link < head_end
  end

  describe "3. no head link where the stylesheet would not load, with a plugin on" do
    setup do
      load_kit_probe!()
    end

    # `/auth/sign-in` renders a full page signed out once email sign-in
    # setup is on (`PlatformWeb.SignInSetupController`).
    test "a signed-out page", %{conn: conn} do
      keys = [:sign_in_admin_enabled, :sign_in_admin_url, :sign_in_admin_api_key]
      saved = for key <- keys, do: {key, Application.fetch_env(:platform, key)}

      on_exit(fn ->
        for {key, old} <- saved do
          case old do
            {:ok, value} -> Application.put_env(:platform, key, value)
            :error -> Application.delete_env(:platform, key)
          end
        end
      end)

      Application.put_env(:platform, :sign_in_admin_enabled, true)
      Application.put_env(:platform, :sign_in_admin_url, "http://sign-in-admin.test")
      Application.put_env(:platform, :sign_in_admin_api_key, "test-key-not-a-secret")

      assert Platform.Plugins.Registry.active_entries() != []
      conn = get(conn, "/auth/sign-in")
      html = html_response(conn, 200)
      assert html =~ "<head>"
      assert html =~ "/assets/css/app"
      refute html =~ "plugin-kit"
    end

    test "an external user's page", %{conn: conn} do
      guest = user!(tenant_org!(), "member", true)

      assert Tenancy.external_user?(guest)
      refute Platform.Plugins.kit_in_head?(guest)

      conn = conn |> login(guest) |> get("/chat")
      html = html_response(conn, 200)
      assert html =~ "/assets/css/app"
      assert head_links(html) == []
      refute html =~ @head_role
    end
  end

  # The root layout's head text from the app.css link up to the app.js
  # script, as main renders it for a signed-in admin on an install without
  # plugins (fixture taken from origin/main by running this test there).
  @main_head_segment_path Path.expand("../fixtures/root_head_no_plugins_segment.html", __DIR__)
  @external_resource @main_head_segment_path

  defp head_segment(html) do
    {from, _} =
      :binary.match(html, ~s(<link phx-track-static rel="stylesheet" href="/assets/css/app))

    {to, _} = :binary.match(html, ~s(<script defer phx-track-static))
    binary_part(html, from, to - from)
  end

  test "4. no plugins: the head between app.css and app.js is byte-identical to main",
       %{conn: conn} do
    admin = user!(Tenancy.get_org_by_slug!("acme").id, "admin")
    segment = conn |> admin_html(admin) |> head_segment()

    # A false `:if` must add no text at all, whitespace included.
    assert segment == File.read!(@main_head_segment_path)
  end

  describe "kit_in_head?/1" do
    test "false for no user, and false for a member with no plugin on" do
      member = user!(tenant_org!(), "member")

      refute Platform.Plugins.kit_in_head?(nil)
      refute Platform.Plugins.kit_in_head?(member)

      load_kit_probe!()
      assert Platform.Plugins.kit_in_head?(member)
      refute Platform.Plugins.kit_in_head?(nil)
    end

    # Externality comes from the user's preloaded memberships (the root
    # layout's signed-in user is `Accounts.get_user/1`'s, which preloads
    # them), never from a query: the database is made to disagree with the
    # struct, and the struct wins.
    test "reads externality from the preloaded memberships, with no query" do
      load_kit_probe!()
      guest = user!(tenant_org!(), "member", true)
      member = user!(tenant_org!(), "member")

      guest_loaded = Repo.preload(guest, :org_memberships)
      member_loaded = Repo.preload(member, :org_memberships)
      refute Platform.Plugins.kit_in_head?(guest_loaded)
      assert Platform.Plugins.kit_in_head?(member_loaded)

      # Flip the rows under the structs: the answers do not move.
      Repo.update_all(OrgMembership |> where(user_id: ^guest.id), set: [external: false])
      Repo.update_all(OrgMembership |> where(user_id: ^member.id), set: [external: true])
      refute Platform.Plugins.kit_in_head?(guest_loaded)
      assert Platform.Plugins.kit_in_head?(member_loaded)

      # Without loaded memberships it falls back to the query.
      assert Platform.Plugins.kit_in_head?(%{
               guest
               | org_memberships: %Ecto.Association.NotLoaded{}
             })

      refute Platform.Plugins.kit_in_head?(%{
               member
               | org_memberships: %Ecto.Association.NotLoaded{}
             })
    end
  end
end
