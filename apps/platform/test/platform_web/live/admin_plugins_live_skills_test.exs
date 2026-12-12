defmodule PlatformWeb.AdminPluginsLiveSkillsTest do
  @moduledoc """
  `/admin/plugins` rows for bundled skills and background conversations
  (task 01a246e2 stage 3; design canvas states S1, S2, S3, S4, S5, B1, B2).
  Every copy string is asserted verbatim against the row's visible text.

  NOT async: the plugins directory and the plugin registry are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Spaces}
  alias Platform.Repo
  alias Platform.Skills
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.AdminPluginsLive

  defp admin_conn(conn) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "admin-plugin-skills-#{n}@example.com",
        name: "Admin plugin skills #{n}",
        oidc_sub: "admin-plugin-skills-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Tenancy.get_org_by_slug!("acme").id,
      role: "admin"
    })
    |> Repo.insert!()

    init_test_session(conn, %{"current_user_id" => user.id})
  end

  defp extension(camel) do
    """
    defmodule Plugins.#{camel}.Extension do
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
    """
  end

  defp skill_md(name), do: "---\nname: #{name}\ndescription: A skill.\n---\nHow to do it.\n"

  defp plugin!(root, name, skills) do
    files = for {file, text} <- skills, do: {"skills/" <> file, text}

    PluginFixtures.write_plugin!(root, name, [
      {"lib/extension.ex", extension(Macro.camelize(name))} | files
    ])
  end

  # Visible text: tags stripped, entities decoded, whitespace collapsed.
  defp text(html) do
    html
    |> String.replace(~r/<[^>]*>/, "")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
    |> String.replace(~r/\s+/, " ")
    |> String.replace(" ,", ",")
    |> String.trim()
  end

  defp texts(view, selector) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(selector)
    |> Enum.map(&(&1 |> Floki.raw_html() |> text()))
  end

  @s2 "Skill \"Notes\" wasn't loaded: this install already has its own skill with that name. " <>
        "The install's skill was kept."

  test "S1 + S2 + S3 + B1 on an On row", %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    {:ok, _} = Skills.create_skill(%{name: "Notes", content: "The install's own notes."})

    plugin!(root, "summaries", [
      {"a.md", skill_md("Summarising documents")},
      {"b.md", skill_md("Writing headlines")},
      {"c.md", skill_md("Checking facts")},
      {"d.md", skill_md("Quoting sources")},
      {"e.md", skill_md("Notes")},
      {"z-broken.md", "no front matter\n"}
    ])

    {:ok, _} = Loader.load(root, "summaries")
    {:ok, _} = Spaces.get_or_create("summaries", "doc-1")

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    # S1: the first three by name, then "and N more".
    assert texts(view, "#plugin-summaries [data-role='plugin-skills']") == [
             "Skills: Checking facts, Quoting sources, Summarising documents and 1 more"
           ]

    assert view
           |> element("#plugin-summaries a[data-role='plugin-skill']", "Checking facts")
           |> render() =~ ~s(href="/skills/checking-facts")

    # S2 and S3, verbatim, the file in mono.
    assert texts(view, "#plugin-summaries [data-role='plugin-skill-warning']") == [
             @s2,
             "Skill \"skills/z-broken.md\" wasn't loaded: " <>
               "it doesn't start with a front-matter block (a line of three dashes)."
           ]

    assert view
           |> element("#plugin-summaries [data-role='plugin-skill-warning'] .font-mono")
           |> render() =~ "skills/z-broken.md"

    # Warning, never colour-only: a bg-warning marker beside the words.
    marks =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find("#plugin-summaries [data-role='plugin-skill-warning-mark']")

    assert length(marks) == 2
    assert Enum.all?(marks, &(Floki.attribute(&1, "class") |> hd() =~ "bg-warning"))

    # B1: singular, quiet (text-subtle), plain text.
    assert texts(view, "#plugin-summaries [data-role='plugin-background-count']") == [
             "1 background conversation"
           ]

    count_html =
      view |> element("#plugin-summaries [data-role='plugin-background-count']") |> render()

    assert count_html =~ "text-subtle"
    assert count_html =~ ~r{<span class="shrink-0 whitespace-nowrap">\s*1\s*</span>}
    refute count_html =~ "<a "

    # Still read-only.
    refute render(view) =~ ~r/<form|type="file"|phx-submit/
  end

  test "S5: a skill another plugin already provides", %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    plugin!(root, "summaries", [{"a.md", skill_md("Summarising documents")}])
    plugin!(root, "digests", [{"a.md", skill_md("Summarising documents")}])
    {:ok, _} = Loader.load(root, "summaries")
    {:ok, _} = Loader.load(root, "digests")

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    assert texts(view, "#plugin-digests [data-role='plugin-skill-warning']") == [
             "Skill \"Summarising documents\" wasn't loaded: " <>
               "Summaries already provides a skill with that name."
           ]

    refute has_element?(view, "#plugin-digests [data-role='plugin-skills']")
    assert has_element?(view, "#plugin-summaries [data-role='plugin-skills']")
  end

  test "B1 plural and S0/B0: a plugin with no skills and no conversations shows neither", %{
    conn: conn
  } do
    root = PluginFixtures.plugins_dir!()
    plugin!(root, "summaries", [])
    plugin!(root, "digests", [])
    {:ok, _} = Loader.load(root, "summaries")
    {:ok, _} = Loader.load(root, "digests")
    for key <- ~w(doc-1 doc-2 doc-3), do: {:ok, _} = Spaces.get_or_create("summaries", key)
    {:ok, _} = Spaces.archive("summaries", "doc-3")

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    # Archived conversations are not counted.
    assert texts(view, "#plugin-summaries [data-role='plugin-background-count']") == [
             "2 background conversations"
           ]

    refute has_element?(view, "#plugin-digests [data-role='plugin-background-count']")
    refute has_element?(view, "#plugin-digests [data-role='plugin-skills']")
    refute has_element?(view, "#plugin-digests [data-role='plugin-skill-warning']")
  end

  test "B2 + S4: an Off row keeps its count, under the reason, and has no skills", %{conn: conn} do
    root = PluginFixtures.plugins_dir!()

    PluginFixtures.write_plugin!(root, "summaries", [
      {"lib/extension.ex", "defmodule Plugins.Summaries.Extension do"},
      {"skills/a.md", skill_md("Summarising documents")}
    ])

    {:ok, _} = Spaces.get_or_create("summaries", "doc-1")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, _, _} = Loader.load(root, "summaries")
    end)

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
    html = view |> element("#plugin-summaries") |> render()

    assert texts(view, "#plugin-summaries [data-role='plugin-background-count']") == [
             "1 background conversation"
           ]

    [reason_at, count_at] =
      for role <- ~w(plugin-reason plugin-background-count) do
        {at, _} = :binary.match(html, ~s(data-role="#{role}"))
        at
      end

    assert reason_at < count_at
    refute html =~ ~s(data-role="plugin-skills")
    refute html =~ ~s(data-role="plugin-skill-warning")
  end

  test "B1: the count uses a thousands separator and the number never wraps" do
    status = %{name: "summaries", status: :on, version: nil, loaded_at: nil}
    row = AdminPluginsLive.row(status, %{}, %{"summaries" => 1204})

    html =
      rendered_to_string(
        AdminPluginsLive.render(%{
          enabled?: true,
          env_var: "PLATFORM_PLUGINS_DIR",
          rows: [row],
          # Task 01a25b38 stage 4: the header's API line and live region.
          api_version: 1,
          announce: nil
        })
      )

    [count] =
      html
      |> Floki.parse_document!()
      |> Floki.find("[data-role='plugin-background-count']")

    assert count |> Floki.raw_html() |> text() == "1,204 background conversations"

    assert Floki.raw_html(count) =~
             ~r{<span class="shrink-0 whitespace-nowrap">\s*1,204\s*</span>}
  end
end
