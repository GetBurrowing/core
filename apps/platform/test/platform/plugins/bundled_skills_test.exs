defmodule Platform.Plugins.BundledSkillsTest do
  @moduledoc """
  Skills a runtime plugin ships in `skills/*.md` (task 01a246e2 stage 3,
  `Platform.Plugins.BundledSkills`), loaded, reloaded and removed through
  the real loader over real plugin folders, with the generic Summaries
  plugin.

  Mutation probes this file is built to kill:

    * M3 - dropping the owner check in `sync/2` so it upserts by slug: "an
      org skill with the same name is kept byte-for-byte" goes red.
    * M4 - removing the `BundledSkills.remove/1` call from `Loader.unload/1`:
      "unload removes the plugin's skills" goes red.

  NOT async: the plugins directory and the plugin registry are node-wide.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.PluginFixtures
  alias Platform.Plugins.{BundledSkills, Loader, Registry}
  alias Platform.Repo
  alias Platform.Skills
  alias Platform.Skills.{Skill, ToolHandlers}

  @summarising """
  ---
  name: Summarising documents
  description: How to summarise a document for the Summaries plugin.
  ---
  # Summarising documents

  Read the whole document before writing a word.
  """

  setup do
    %{root: PluginFixtures.plugins_dir!()}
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

  # Writes plugin `name` with `skills` (`[{file, text}]`) under `skills/`.
  defp plugin!(root, name, skills) do
    camel = Macro.camelize(name)
    files = for {file, text} <- skills, do: {"skills/" <> file, text}
    PluginFixtures.write_plugin!(root, name, [{"lib/extension.ex", extension(camel)} | files])
  end

  defp skill_md(name, body, description \\ "A skill.") do
    "---\nname: #{name}\ndescription: #{description}\n---\n#{body}\n"
  end

  defp row(slug), do: Skills.get_skill_by_slug(slug, owner: true)

  defp listed(name) do
    {:ok, %{skills: skills}} = ToolHandlers.list(%{}, %{})
    Enum.find(skills, &(&1.name == name))
  end

  describe "load, reload, remove" do
    test "a loaded plugin's skill is listed by skill_list with plugin: \"summaries\"", %{
      root: root
    } do
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      assert {:ok, _} = Loader.load(root, "summaries")

      assert %{plugin: "summaries", slug: "summarising-documents"} =
               listed("Summarising documents")

      assert {:ok, %{plugin: "summaries", content: content}} =
               ToolHandlers.get(%{"slug" => "summarising-documents"}, %{})

      assert content ==
               "# Summarising documents\n\nRead the whole document before writing a word."

      assert %Skill{owner: "plugin:summaries", description: description} =
               row("summarising-documents")

      assert description == "How to summarise a document for the Summaries plugin."
      assert Registry.status("summaries").skills_declared == ["Summarising documents"]
      assert Registry.status("summaries").skills_invalid == []
    end

    test "an org skill is listed with plugin: nil" do
      {:ok, _} = Skills.create_skill(%{name: "Weekly report", content: "Ours."})
      assert %{plugin: nil} = listed("Weekly report")
    end

    test "editing the file and reloading updates the body in place (S8)", %{root: root} do
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      {:ok, _} = Loader.load(root, "summaries")
      before = row("summarising-documents")

      plugin!(root, "summaries", [
        {"summarising-documents.md", skill_md("Summarising documents", "Version two.")}
      ])

      assert {:ok, _} = Loader.load(root, "summaries")

      after_reload = row("summarising-documents")
      assert after_reload.id == before.id
      assert after_reload.content == "Version two."
      assert after_reload.description == "A skill."
      assert after_reload.owner == "plugin:summaries"

      assert Repo.aggregate(from(s in Skill, where: s.slug == "summarising-documents"), :count) ==
               1
    end

    test "a file removed before a reload removes its row", %{root: root} do
      plugin!(root, "summaries", [
        {"summarising-documents.md", @summarising},
        {"writing-headlines.md", skill_md("Writing headlines", "Short and plain.")}
      ])

      {:ok, _} = Loader.load(root, "summaries")
      assert row("writing-headlines")

      File.rm!(Path.join([root, "summaries", "skills", "writing-headlines.md"]))
      assert {:ok, _} = Loader.load(root, "summaries")

      assert row("writing-headlines") == nil
      assert row("summarising-documents")
    end

    test "unload removes the plugin's skills and leaves the org's", %{root: root} do
      {:ok, org} = Skills.create_skill(%{name: "Weekly report", content: "Ours."})
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      {:ok, _} = Loader.load(root, "summaries")
      assert row("summarising-documents")

      assert :ok = Loader.unload("summaries")

      assert row("summarising-documents") == nil
      assert listed("Summarising documents") == nil
      assert Skills.get_skill(org.id).content == "Ours."
    end

    test "a load that ends a plugin Off leaves it no skills (S4)", %{root: root} do
      Repo.insert_all(Skill, [
        %{
          id: Platform.Types.UUIDv7.generate(),
          name: "Left behind",
          slug: "left-behind",
          content: "From an earlier load.",
          owner: "plugin:summaries",
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        }
      ])

      PluginFixtures.write_plugin!(root, "summaries", [
        {"lib/extension.ex", "defmodule Plugins.Summaries.Extension do"},
        {"skills/summarising-documents.md", @summarising}
      ])

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, _reason, _text} = Loader.load(root, "summaries")
      end)

      assert row("left-behind") == nil
      assert row("summarising-documents") == nil
    end

    test "remove/1 ignores a name that is not a plugin folder name" do
      assert BundledSkills.remove("Not A Name") == 0
      assert BundledSkills.remove(nil) == 0
    end
  end

  describe "precedence" do
    test "an org skill with the same name is kept byte-for-byte (S2)", %{root: root} do
      org_body = "The org's own way.\n\n  Indented, with trailing space. \n"

      {:ok, org} =
        Skills.create_skill(%{
          name: "Summarising documents",
          description: "Ours",
          content: org_body
        })

      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      assert {:ok, _} = Loader.load(root, "summaries")

      kept = row("summarising-documents")
      assert kept.id == org.id
      assert kept.content == org_body
      assert kept.description == "Ours"
      assert kept.owner == nil
      assert kept.updated_at == org.updated_at

      assert %{"summaries" => %{skills: [], warnings: [{:install, "Summarising documents"}]}} =
               BundledSkills.overview(Registry.statuses())

      assert :ok = Loader.unload("summaries")
      assert Skills.get_skill(org.id).content == org_body
    end

    test "two plugins shipping one name: the first loaded wins (S5)", %{root: root} do
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])

      plugin!(root, "digests", [
        {"summarising-documents.md", skill_md("Summarising documents", "The digests way.")}
      ])

      {:ok, _} = Loader.load(root, "summaries")
      {:ok, _} = Loader.load(root, "digests")

      held = row("summarising-documents")
      assert held.owner == "plugin:summaries"
      assert held.content =~ "Read the whole document"

      overview = BundledSkills.overview(Registry.statuses())

      assert overview["digests"] == %{
               skills: [],
               warnings: [{{:plugin, "summaries"}, "Summarising documents"}]
             }

      assert [%{name: "Summarising documents"}] = overview["summaries"].skills

      # Reloading the second plugin changes nothing.
      {:ok, _} = Loader.load(root, "digests")
      assert row("summarising-documents").content == held.content
    end

    test "an org write onto a plugin's skill makes it the org's (S6)", %{root: root} do
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      {:ok, _} = Loader.load(root, "summaries")
      plugin_row = row("summarising-documents")

      assert {:ok, converted} =
               Skills.update_skill(plugin_row, %{content: "The org's version."})

      assert converted.owner == nil
      assert row("summarising-documents").owner == nil

      # The plugin's next sync keeps the org's row and reports it.
      {:ok, _} = Loader.load(root, "summaries")
      assert row("summarising-documents").content == "The org's version."
      assert row("summarising-documents").owner == nil

      assert %{"summaries" => %{warnings: [{:install, "Summarising documents"}]}} =
               BundledSkills.overview(Registry.statuses())

      # And a switch-off leaves it alone.
      :ok = Loader.unload("summaries")
      assert row("summarising-documents").content == "The org's version."
    end

    test "creating an org skill with a plugin skill's name converts that row in place (S6)", %{
      root: root
    } do
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      {:ok, _} = Loader.load(root, "summaries")
      plugin_row = row("summarising-documents")

      assert Skills.plugin_holding("Summarising documents") == "summaries"

      assert {:ok, created} =
               Skills.create_skill(%{name: "Summarising documents", content: "Ours now."})

      assert created.id == plugin_row.id
      assert %Skill{owner: nil, content: "Ours now."} = row("summarising-documents")
      assert Skills.plugin_holding("Summarising documents") == nil
    end

    test "skill_upsert onto a plugin's skill makes it the org's (S6)", %{root: root} do
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      {:ok, _} = Loader.load(root, "summaries")

      assert {:ok, %{action: :updated, plugin: nil}} =
               ToolHandlers.upsert(
                 %{"name" => "Summarising documents", "content" => "Agent-written."},
                 %{}
               )

      assert %Skill{owner: nil, content: "Agent-written."} = row("summarising-documents")
    end

    test "renaming an org skill onto a plugin's skill replaces the plugin's row (S6)", %{
      root: root
    } do
      plugin!(root, "summaries", [{"summarising-documents.md", @summarising}])
      {:ok, _} = Loader.load(root, "summaries")
      {:ok, org} = Skills.create_skill(%{name: "Draft", content: "Ours."})

      assert {:ok, renamed} = Skills.update_skill(org, %{name: "Summarising documents"})
      assert renamed.id == org.id
      assert %Skill{id: id, owner: nil, content: "Ours."} = row("summarising-documents")
      assert id == org.id
    end
  end

  describe "invalid files (S3)" do
    test "a malformed front matter is reported and the plugin still loads", %{root: root} do
      plugin!(root, "summaries", [
        {"summarising-documents.md", @summarising},
        {"broken.md", "# No front matter at all\n"},
        {"unclosed.md", "---\nname: Unclosed\n\nBody without a closing line.\n"},
        {"nameless.md", "---\ndescription: No name here\n---\nBody.\n"},
        {"empty.md", "---\nname: Empty body\n---\n\n"},
        {"twice.md", skill_md("Summarising documents", "A second copy.")}
      ])

      assert {:ok, _} = Loader.load(root, "summaries")
      assert row("summarising-documents").owner == "plugin:summaries"

      assert Registry.status("summaries").skills_invalid == [
               {"skills/broken.md",
                "it doesn't start with a front-matter block (a line of three dashes)"},
               {"skills/empty.md", "it has no text after the front matter"},
               {"skills/nameless.md", "its front matter has no name"},
               {"skills/twice.md",
                "another file in this plugin already provides a skill named \"Summarising documents\""},
               {"skills/unclosed.md",
                "its front matter is never closed with a line of three dashes"}
             ]

      assert %{"summaries" => %{warnings: warnings}} =
               BundledSkills.overview(Registry.statuses())

      assert {:invalid, "skills/broken.md",
              "it doesn't start with a front-matter block (a line of three dashes)"} in warnings
    end

    test "parse/1 reads quoted values and a missing skills folder is empty", %{root: root} do
      dir =
        plugin!(root, "summaries", [
          {"quoted.md",
           "---\nname: \"Writing headlines\"\ndescription: 'Short ones'\n---\nBody\n"}
        ])

      assert {[%{name: "Writing headlines", description: "Short ones", file: "skills/quoted.md"}],
              []} = BundledSkills.parse(dir)

      assert BundledSkills.parse(Path.join(root, "nowhere")) == {[], []}
    end
  end

  test "delimit/1 groups thousands" do
    assert BundledSkills.delimit(1) == "1"
    assert BundledSkills.delimit(999) == "999"
    assert BundledSkills.delimit(1204) == "1,204"
    assert BundledSkills.delimit(1_234_567) == "1,234,567"
  end
end
