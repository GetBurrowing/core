defmodule Platform.Plugins.KitContractTest do
  @moduledoc """
  The kit's half of the authoring skills (task 01a24f2c stage 4): what
  `## Kit components` in "Writing a runtime plugin" (`Platform.Plugins.Skill`)
  and the kit example in "Turning a prototype into a plugin"
  (`Platform.Plugins.PrototypeSkill`) teach must match `Platform.Plugins.Kit`
  as it is, the way `skill_contract_test.exs` checks the store's shapes.

    (a) every fenced `elixir` example compiles as a plugin page through the
        REAL loader and comes up On. A kit diagnostic would switch it off
        (`Platform.Plugins.Loader.Checks`, stage 3), so On also means the
        example's calls match the kit;
    (b) the section names every kit component and every attribute of each,
        and no attribute a component lacks.

  NOT async: the plugins directory and the plugin registry are node-wide.
  """
  use ExUnit.Case, async: false

  alias Platform.PluginFixtures
  alias Platform.Plugins.{Kit, Loader, PrototypeSkill, Registry, Skill}

  defp section(body, heading) do
    [_, rest] = String.split(body, "\n" <> heading <> "\n", parts: 2)
    rest |> String.split(~r/\n## /, parts: 2) |> hd()
  end

  defp elixir_blocks(text) do
    ~r/```elixir\n(.*?)\n```/s
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn [code] -> code <> "\n" end)
  end

  defp kit_section, do: section(Skill.body(), "## Kit components")

  defp prototype_kit_text do
    [_, rest] = String.split(PrototypeSkill.body(), "**Show the answer with the kit.**", parts: 2)
    rest |> String.split(~r/\n## /, parts: 2) |> hd()
  end

  # A page example names its plugin: `Plugins.Notes.Page` is plugin "notes".
  # The test adds the extension module that declares the page.
  defp write_example!(root, code) do
    [_, camel] = Regex.run(~r/defmodule Plugins\.(\w+)\.Page do/, code)
    name = Macro.underscore(camel)

    PluginFixtures.write_plugin!(root, name, [
      {"lib/#{name}/page.ex", code},
      {"lib/#{name}/extension.ex", extension(camel, name)}
    ])

    name
  end

  defp extension(camel, name) do
    """
    defmodule Plugins.#{camel}.Extension do
      @moduledoc false
      @behaviour Platform.Extension
      @impl true
      def version, do: "1.0.0"
      @impl true
      def children, do: []
      @impl true
      def canvas_kinds, do: []
      @impl true
      def mcp_tool_bundles, do: []
      @impl true
      def runtime_channel_events, do: []
      @impl true
      def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
      @impl true
      def runtime_disconnected(_runtime_id), do: :ok
      @impl true
      def live_hooks, do: []
      @impl true
      def experiment_surfaces, do: []
      @impl true
      def experiment_metrics, do: %{}
      @impl true
      def migrations_path, do: nil
      @impl true
      def permissions, do: []
      @impl true
      def rail_items, do: []
      @impl true
      def live_pages do
        [%{prefix: "#{name}", live_view: Plugins.#{camel}.Page, title: "#{camel}", module: :skills, permission: "skills.read"}]
      end
    end
    """
  end

  describe "(a) every kit example loads On" do
    test "the examples under ## Kit components, one per component" do
      blocks = elixir_blocks(kit_section())
      assert length(blocks) == map_size(Kit.__components__())

      root = PluginFixtures.plugins_dir!()

      for code <- blocks do
        name = write_example!(root, code)

        assert {:ok, _module} = Loader.load(root, name),
               "the #{name} example did not load: #{inspect(Registry.status(name))}"

        assert Registry.status(name).status == :on
      end
    end

    test "the kit example in Turning a prototype into a plugin" do
      assert [code] = elixir_blocks(prototype_kit_text())
      root = PluginFixtures.plugins_dir!()
      name = write_example!(root, code)
      assert {:ok, _module} = Loader.load(root, name)
      assert Registry.status(name).status == :on
      assert code =~ "density={:reading}"
    end
  end

  describe "(b) the section names the kit as it is" do
    test "every component, and exactly its attributes" do
      section = kit_section()

      named =
        ~r/^### `(\w+)\/1`\n(.*?)(?=^### |\z)/ms
        |> Regex.scan(section, capture: :all_but_first)
        |> Map.new(fn [component, text] ->
          attrs =
            ~r/^- `(\w+)`/m
            |> Regex.scan(text, capture: :all_but_first)
            |> Enum.map(fn [attr] -> attr end)
            |> MapSet.new()

          {component, attrs}
        end)

      for {component, %{attrs: attrs}} <- Kit.__components__() do
        declared = attrs |> Enum.map(&Atom.to_string(&1.name)) |> MapSet.new()
        listed = Map.get(named, Atom.to_string(component))

        assert listed, "## Kit components has no ### `#{component}/1`"

        assert MapSet.difference(declared, listed) == MapSet.new(),
               "#{component}/1 attributes the section does not name"

        assert MapSet.difference(listed, declared) == MapSet.new(),
               "#{component}/1 attributes the section names but the kit lacks"
      end

      assert map_size(named) == map_size(Kit.__components__())
    end

    test "each component's default is the one the section states" do
      section = kit_section()

      for {_component, %{attrs: attrs}} <- Kit.__components__(),
          %{name: name, opts: opts} <- attrs,
          Keyword.has_key?(opts, :default),
          default = opts[:default],
          not is_nil(default) do
        assert section =~ "`#{name}` (default `#{inspect(default)}`",
               "the section does not state #{name}'s default #{inspect(default)}"
      end
    end
  end
end
