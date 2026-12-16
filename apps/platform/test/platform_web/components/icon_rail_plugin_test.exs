defmodule PlatformWeb.Components.IconRailPluginTest do
  @moduledoc """
  A runtime plugin's rail item in More (ADR 0065, task 01a241aa stage 3).

  Measured: `IconRail.rail_filter/2` with a Scope keeps a destination only
  when `Platform.Access.module_access?/3` finds a registry rail entry for its
  key (`destinations/1`, fail closed). A plugin's `rail_items/0` alone is
  therefore invisible to everyone; a plugin that also declares
  `permissions/0` with a `:rail` entry naming a permission every internal
  built-in role carries is visible to an ordinary member with no grant, the
  way Social's is. Both halves are asserted below.

  POSITIVE CONTROL: the `counter` fixture's row is present for a member, so
  the absences (guest, no rail entry, plugin off) are refusals.

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import Platform.TenancyFixtures

  alias Platform.Access.Scope
  alias Platform.Accounts.User
  alias Platform.PluginFixtures
  alias Platform.Plugins.Loader
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.Components.{IconRail, MoreSheet}

  defp user!(role, org_id, external? \\ false) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "rail-plugin-#{n}@example.com",
        name: "Rail plugin #{n}",
        oidc_sub: "rail-plugin-#{n}"
      })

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

  defp scope(user), do: Scope.for_user(Platform.Accounts.get_user(user.id))

  defp sheet(scope) do
    assigns = %{scope: scope}

    rendered_to_string(~H"""
    <MoreSheet.more_sheet open={true} access_scope={@scope} current_user="X" />
    """)
    |> LazyHTML.from_fragment()
  end

  setup do
    root = PluginFixtures.load_counter!()
    %{root: root, member: user!("member", acme_org_id())}
  end

  test "an ordinary member sees the plugin's row in More, after Voice and Tasks, with no grant",
       %{member: member} do
    rows = IconRail.more_sheet_rows(scope(member), false)
    keys = Enum.map(rows, & &1.key)

    assert :counter in keys
    lead = Enum.take_while(keys, &(&1 in [:voice, :tasks]))
    assert Enum.at(keys, length(lead)) == :counter

    assert :counter in Enum.map(IconRail.desktop_more_rows(scope(member), false), & &1.key)

    row = Enum.find(rows, &(&1.key == :counter))
    # Stable data a later native placement can read.
    assert %{key: :counter, label: "Counter", path: "/m/counter", plugin: "counter"} = row
  end

  test "the row is the same markup as Play's or Social's, with the plugin's own icon as a mask",
       %{member: member} do
    doc = sheet(scope(member))
    row = LazyHTML.query(doc, ".more-sheet-list .more-sheet-row[data-destination='counter']")

    assert LazyHTML.attribute(row, "aria-label") == ["Counter"]
    assert LazyHTML.attribute(row, "href") == ["/m/counter"]
    assert LazyHTML.text(row) |> String.trim() == "Counter"

    [style] = row |> LazyHTML.query("[data-role='plugin-icon']") |> LazyHTML.attribute("style")
    assert style =~ ~r{--plugin-icon: url\('/plugin-assets/counter/icons/counter\.svg\?v=\d+'\)}

    [class] = row |> LazyHTML.query("[data-role='plugin-icon']") |> LazyHTML.attribute("class")
    assert class =~ "plugin-icon"
    assert class =~ "more-sheet-icon"
    # No badge or other marker of how the feature was installed.
    refute LazyHTML.text(row) =~ ~r/plugin/i
  end

  test "a guest never sees it", %{} do
    guest = user!("member", tenant_org_id("rail-plugin-guest"), true)
    refute :counter in Enum.map(IconRail.more_sheet_rows(scope(guest), false), & &1.key)
  end

  test "a plugin that is off is absent from More", %{member: member} do
    :ok = Loader.unload("counter")
    refute :counter in Enum.map(IconRail.more_sheet_rows(scope(member), false), & &1.key)

    # Positive control for the query: another row is found in the same render.
    doc = sheet(scope(member))
    assert LazyHTML.attribute(LazyHTML.query(doc, "[data-destination='tasks']"), "href") != []
    assert LazyHTML.attribute(LazyHTML.query(doc, "[data-destination='counter']"), "href") == []
  end

  test "a plugin with rail_items/0 but no permissions/0 rail entry is invisible to a member (fail closed)",
       %{root: root, member: member} do
    dir = PluginFixtures.copy_fixture!(root, "counter", "bare")

    for file <- Path.wildcard(Path.join(dir, "lib/**/*.ex")) do
      source =
        file
        |> File.read!()
        |> String.replace("Counter", "Bare")
        |> String.replace("counter", "bare")
        |> String.replace(~r/  @impl true\n  def permissions do\n.*?\n  end\n/s, "")

      File.write!(file, source)
    end

    refute File.read!(Path.join(dir, "lib/counter/extension.ex")) =~ "def permissions"
    assert {:ok, _} = Loader.load(root, "bare")

    assert Enum.any?(Platform.Extensions.rail_items(), &(&1.key == :bare))
    refute :bare in Enum.map(IconRail.more_sheet_rows(scope(member), false), & &1.key)
    # The positive control in the same scope.
    assert :counter in Enum.map(IconRail.more_sheet_rows(scope(member), false), & &1.key)
  end

  describe "dest_hero_icon/1" do
    test "a plugin's hero icon that core's CSS lacks falls back to a core icon" do
      assert IconRail.dest_hero_icon(%{plugin: "x", hero_icon: "hero-calculator"}) ==
               "hero-puzzle-piece"
    end

    test "a plugin's hero icon that core's own destinations use is kept" do
      assert "hero-beaker" in IconRail.core_icon_names()
      assert IconRail.dest_hero_icon(%{plugin: "x", hero_icon: "hero-beaker"}) == "hero-beaker"
    end

    test "a built-in destination keeps its own icon; none at all is the puzzle piece" do
      assert IconRail.dest_hero_icon(%{hero_icon: "hero-calculator"}) == "hero-calculator"
      assert IconRail.dest_hero_icon(%{}) == "hero-puzzle-piece"
    end
  end

  test "an icon_path that is not a plain .svg path, or is missing, gets no icon_url" do
    for path <- ["icons/../../x.svg", "icons/x.png", "icons/x'.svg", "icons/missing.svg", nil] do
      assert Platform.Plugins.Assets.icon_url("counter", path) == nil, inspect(path)
    end

    assert Platform.Plugins.Assets.icon_url("counter", "icons/counter.svg") =~
             "/plugin-assets/counter/icons/counter.svg?v="
  end
end
