defmodule PlatformWeb.SkillsLivePluginTest do
  @moduledoc """
  The skills list and viewer for a skill a runtime plugin bundles (task
  01a246e2 stage 3; design canvas S6, S7): the "From <Plugin>" tag, the
  read-only viewer with its line and no Edit or delete, and the create and
  edit forms' warning before taking a plugin skill's name. Copy is asserted
  verbatim.

  NOT async: the plugins directory and the plugin registry are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.PluginFixtures
  alias Platform.Plugins.Loader
  alias Platform.Repo
  alias Platform.Skills
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @s6 "Summaries provides a skill with this name. " <>
        "Saving yours will replace the plugin's skill for this install's agents."

  @s7 "This skill comes from the Summaries plugin and updates when the plugin does."

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "skills-plugin-#{n}@example.com",
        name: "Skills plugin #{n}",
        oidc_sub: "skills-plugin-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Tenancy.get_org_by_slug!("acme").id,
      role: "admin"
    })
    |> Repo.insert!()

    root = PluginFixtures.plugins_dir!()

    PluginFixtures.write_plugin!(root, "summaries", [
      {"lib/extension.ex",
       """
       defmodule Plugins.Summaries.Extension do
         @moduledoc false
         @behaviour Platform.Extension
         @impl true
         def canvas_kinds, do: []
         @impl true
         def mcp_tool_bundles, do: []
         @impl true
         def runtime_channel_events, do: []
         @impl true
         def handle_runtime_event(_e, _r, _p), do: :ok
         @impl true
         def runtime_disconnected(_r), do: :ok
         @impl true
         def live_hooks, do: []
         @impl true
         def experiment_surfaces, do: []
         @impl true
         def experiment_metrics, do: %{}
         @impl true
         def migrations_path, do: nil
       end
       """},
      {"skills/summarising-documents.md",
       "---\nname: Summarising documents\ndescription: How to summarise a document.\n---\n" <>
         "# Summarising documents\n\nRead the whole document first.\n"}
    ])

    {:ok, _} = Loader.load(root, "summaries")
    {:ok, _} = Skills.create_skill(%{name: "Weekly report", content: "The org's own."})

    %{conn: init_test_session(conn, %{"current_user_id" => user.id})}
  end

  defp text(html) do
    html
    |> String.replace(~r/<[^>]*>/, "")
    |> String.replace("&#39;", "'")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  # Task 01a25b38 stage 5: the S7 "From <Plugin>" text became the source
  # tag (canvas 01a265ab, signature element), the same mark inbox items carry.
  test "S7: the list tags the plugin's skill with its source tag, and not the org's",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/skills")
    html = render(view)

    tags = html |> Floki.parse_document!() |> Floki.find("[data-role='plugin-source-tag']")
    assert Enum.map(tags, &(&1 |> Floki.raw_html() |> text())) == ["Summaries"]
    assert Floki.raw_html(tags) =~ "bg-base-200"
    assert Floki.raw_html(tags) =~ "whitespace-nowrap"
    refute html =~ "From Summaries"
    refute html =~ "skill-plugin-tag"
  end

  test "S7: the viewer is read-only, with its line and no Edit or delete", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/skills/summarising-documents")

    assert view |> element("[data-role='skill-plugin-note']") |> render() |> text() == @s7
    assert render(view) =~ "Read the whole document first."
    refute has_element?(view, "form[phx-submit='save_skill']")
    refute has_element?(view, "[phx-click='delete_skill']")
    refute has_element?(view, "textarea[name='skill[content]']")

    # A crafted event changes nothing.
    render_click(view, "confirm_delete", %{})
    render_submit(view, "save_skill", %{"skill" => %{"content" => "Changed."}})
    skill = Skills.get_skill_by_slug("summarising-documents", owner: true)
    assert skill.owner == "plugin:summaries"
    assert skill.content =~ "Read the whole document first."
  end

  test "an org skill keeps its editor and Delete", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/skills/weekly-report")

    assert has_element?(view, "form[phx-submit='save_skill']")
    assert has_element?(view, "[phx-click='delete_skill']")
    refute has_element?(view, "[data-role='skill-plugin-note']")
  end

  test "S6: the create form warns before taking a plugin skill's name, and saving takes it", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/skills")
    render_click(view, "toggle_skill_sheet", %{})
    refute has_element?(view, "[data-role='skill-plugin-warning']")

    view
    |> form("form[phx-submit='create_skill']", %{
      "skill" => %{"name" => "Summarising documents", "content" => "Ours."}
    })
    |> render_change()

    assert view |> element("[data-role='skill-plugin-warning']") |> render() |> text() == @s6

    view
    |> form("form[phx-submit='create_skill']", %{
      "skill" => %{"name" => "Summarising documents", "content" => "Ours."}
    })
    |> render_submit()

    skill = Skills.get_skill_by_slug("summarising-documents", owner: true)
    assert skill.owner == nil
    assert skill.content == "Ours."
    refute has_element?(view, "[data-role='skill-plugin-tag']")
  end

  test "S6: the edit form warns before renaming onto a plugin skill's name", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/skills/weekly-report")

    view
    |> form("form[phx-submit='save_skill']", %{"skill" => %{"name" => "Summarising documents"}})
    |> render_change()

    assert view |> element("[data-role='skill-plugin-warning']") |> render() |> text() == @s6
  end
end
