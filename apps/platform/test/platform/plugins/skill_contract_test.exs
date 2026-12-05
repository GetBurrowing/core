defmodule Platform.Plugins.SkillContractTest do
  @moduledoc """
  The seeded skill "Writing a runtime plugin" cannot drift from the code
  (`0065-runtime-plugins.md § 9. Contract stability`):

    * its `## Callbacks` section names no `name/arity` the behaviour lacks
      and omits none of `Platform.Plugins.Contract.plugin_callbacks/0`;
    * its worked example, written to a plugin folder, loads through the REAL
      loader and comes up on, visible in More by the rail pattern it teaches;
    * it carries the six visual-rule headings, and rule zero lists every
      CSS custom property the ADR records as core's contract.

  It also keeps the store section's return shapes true to
  `Platform.Plugins.Store` (task 01a241aa stage 6): every public store
  function a plugin calls is documented with each of its returns, and every
  error atom the section names is a real member of the store's error type.

  Mutation probes this file is built to kill:

    1. a fake `- \\`bogus/0\\`` line added to the skill's callbacks: "names no
       callback the behaviour lacks" fails;
    2. one callback line deleted from the skill: "omits no plugin callback"
       fails;
    3. a new optional callback added to `Platform.Extension` without a skill
       line: "omits no plugin callback" fails;
    4. one return shape deleted from a store item in the skill: "each
       function's item states each of its return shapes" fails.
  """
  use Platform.DataCase, async: false

  alias Platform.Plugins.{Contract, Loader, Registry, Skill}

  @adr Path.expand("../../../../../docs/decisions/0065-runtime-plugins.md", __DIR__)

  @visual_headings [
    "### Rule zero: style only with core CSS custom properties",
    "### Rule 1: use the slots by meaning",
    "### Rule 2: status is never colour-only",
    "### Rule 3: truncation order, in plain CSS",
    "### Rule 4: the state checklist",
    "### Rule 5: look first-class in More"
  ]

  # The body between `heading` and the next heading of the same or a higher level.
  defp section(body, heading) do
    level = heading |> String.split(" ") |> hd()

    case String.split(body, "\n" <> heading <> "\n", parts: 2) do
      [_, rest] ->
        stop = ~r/\n#{String.duplicate("#", String.length(level) - 1)}#{"#"}? /
        rest |> String.split(stop, parts: 2) |> hd()

      _ ->
        flunk("the skill has no #{inspect(heading)} section")
    end
  end

  defp named_callbacks(body) do
    ~r/^- `([a-z_?!]+)\/(\d+)`/m
    |> Regex.scan(section(body, "## Callbacks"))
    |> Enum.map(fn [_, name, arity] -> "#{name}/#{arity}" end)
  end

  defp as_names(callbacks), do: Enum.map(callbacks, fn {f, a} -> "#{f}/#{a}" end)

  defp code_block(text, lang) do
    case Regex.run(~r/```#{lang}\n(.*?)\n```/s, text) do
      [_, code] -> code
      nil -> flunk("no ```#{lang} block found")
    end
  end

  describe "## Callbacks" do
    test "names no callback the behaviour lacks" do
      known = as_names(Platform.Extension.behaviour_info(:callbacks))
      named = named_callbacks(Skill.body())
      assert named != []
      assert named -- known == []
    end

    test "omits no plugin callback" do
      named = named_callbacks(Skill.body())
      assert as_names(Contract.plugin_callbacks()) -- named == []
    end

    test "marks exactly the required callbacks as required" do
      lines = Regex.scan(~r/^- `([a-z_?!]+\/\d+)` \(\*\*required\*\*\)/m, Skill.body())
      required = for [_, name] <- lines, do: name
      assert Enum.sort(required) == Enum.sort(as_names(Contract.required_callbacks()))
    end
  end

  describe "the worked example" do
    setup do
      root = Path.join(System.tmp_dir!(), "skill-plugin-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)

      on_exit(fn ->
        Loader.unload("hello")
        Registry.forget("hello")
        File.rm_rf!(root)
      end)

      %{root: root}
    end

    test "loads through the real loader, comes up on and is visible in More", %{root: root} do
      example = section(Skill.body(), "## Worked example: a minimal plugin")

      files = %{
        "lib/hello/extension.ex" => code_block(example, "elixir"),
        "assets/plugin.js" => code_block(example, "js"),
        "assets/plugin.css" => code_block(example, "css")
      }

      for {path, source} <- files do
        full = Path.join([root, "hello", path])
        File.mkdir_p!(Path.dirname(full))
        File.write!(full, source)
      end

      assert {:ok, module} = Loader.reload(root, "hello")
      assert module == Module.concat(["Plugins", "Hello", "Extension"])
      assert Registry.status("hello").status == :on
      assert module in Platform.Extensions.list()

      # The More pattern the skill teaches: a rail item plus a registry rail
      # entry naming a permission every member holds.
      assert Enum.any?(Platform.Extensions.rail_items(), &(&1.key == :hello))
      assert %{permission: "inbox.read"} = Platform.Access.Registry.rail_entry(:hello)

      # The collection it declares is writable through the store.
      assert {:ok, _} =
               Platform.Plugins.Store.put("hello", "notes", "1", %{
                 "text" => "hi",
                 "pinned" => false
               })
    end

    test "styles itself without a raw hex colour" do
      example = section(Skill.body(), "## Worked example: a minimal plugin")
      refute Regex.match?(~r/#[0-9a-fA-F]{3,8}\b/, code_block(example, "css"))
    end
  end

  # What the store section must say each public `Platform.Plugins.Store`
  # function returns, read from store.ex (task 01a241aa stage 6). The tests
  # below keep this table honest against the code: every function in it is
  # public and documented, every error atom in it is a member of the store's
  # `error` type, and together the rows cover that whole type.
  @store_returns %{
    "put/4" => ["{:ok, record}", "{:invalid, messages}", "{:newer_version, v}"],
    "get/3" => ["{:ok, record}", ":not_found", "{:newer_version, v}", "{:upgrade_failed, text}"],
    "list/3" => [
      "{:ok, entries}",
      "newer_version?: true",
      "{:invalid, messages}",
      "{:upgrade_failed, text}"
    ],
    "delete/3" => ["`:ok`", ":not_found"]
  }
  @store_every_call [":unknown_collection", ":unknown_plugin", "{:invalid_collections, text}"]
  # Called by core, never by a plugin: the reserved `_core` name and the
  # loader's on-load upgrade.
  @store_core_only ["core_plugin/0", "upgrade_collections/2"]

  @store_heading "## Collections, schemas, versions and upgrade steps"

  defp store_section, do: section(Skill.body(), @store_heading)

  # The text of the `- \`name/arity\`: ...` (or `- Every call: ...`) item,
  # up to the next item or blank line.
  defp store_item(prefix) do
    case String.split(store_section(), "\n- " <> prefix, parts: 2) do
      [_, rest] -> rest |> String.split(~r/\n(- |\n)/, parts: 2) |> hd()
      _ -> flunk("the store section has no item starting #{inspect(prefix)}")
    end
  end

  defp store_documented_functions do
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Platform.Plugins.Store)

    for {{:function, name, arity}, _, _, doc, _} <- docs, doc != :hidden, do: "#{name}/#{arity}"
  end

  # The leading atom of every member of `Platform.Plugins.Store.error()`.
  defp store_error_atoms do
    {:ok, types} = Code.Typespec.fetch_types(Platform.Plugins.Store)
    [{:union, members}] = for {:type, {:error, {:type, _, u, m}, []}} <- types, do: {u, m}

    for member <- members do
      case member do
        {:atom, _, atom} -> atom
        {:type, _, :tuple, [{:atom, _, atom} | _]} -> atom
      end
    end
  end

  defp atoms_in(texts) do
    texts
    |> Enum.flat_map(&Regex.scan(~r/(?<![\w?]):([a-z_]+)\b/, &1))
    |> Enum.map(fn [_, a] -> String.to_atom(a) end)
    |> Enum.reject(&(&1 in [:ok, :error]))
    |> Enum.uniq()
  end

  describe "the store section" do
    test "documents every public store function a plugin calls, and no other" do
      assert Enum.sort(store_documented_functions() -- @store_core_only) ==
               Enum.sort(Map.keys(@store_returns))
    end

    test "the return table names only real store errors, and every one of them" do
      named = atoms_in(Enum.concat([@store_every_call | Map.values(@store_returns)]))
      real = store_error_atoms()
      assert real != []
      assert named -- real == []
      assert real -- named == []
    end

    test "each function's item states each of its return shapes" do
      for {function, shapes} <- @store_returns do
        item = store_item("`#{function}`:")
        for shape <- shapes, do: assert(item =~ shape, "#{function} omits #{shape}")
      end

      item = store_item("Every call:")
      for shape <- @store_every_call, do: assert(item =~ shape, "every-call omits #{shape}")
    end

    test "every error atom the section names is one the store really returns" do
      errors =
        ~r/\{:error, \{?:([a-z_]+)/
        |> Regex.scan(store_section())
        |> Enum.map(fn [_, a] -> String.to_atom(a) end)
        |> Enum.uniq()

      assert errors != []
      assert errors -- store_error_atoms() == []
    end

    test "the record shape lists the fields the store returns" do
      for field <- ~w(id body schema_version inserted_at updated_at newer_version?),
          do: assert(store_section() =~ "#{field}:", field)
    end

    test "says there is no atomic update" do
      assert store_section() =~ "There is no atomic update."
    end
  end

  describe "the visual rules" do
    test "carry the six headings" do
      for heading <- @visual_headings,
          do: assert(String.contains?(Skill.body(), "\n" <> heading <> "\n"), heading)
    end

    test "rule zero lists every CSS custom property ADR 0065 records" do
      adr = File.read!(@adr)

      [_, listed] = String.split(adr, "**CSS custom properties core exposes.**", parts: 2)
      [listed | _] = String.split(listed, "Tailwind palette variables", parts: 2)

      # `--color-edge` and `--color-subtle` are named only to say: read the bare names.
      variables =
        ~r/`(--[a-z0-9-]+)`/
        |> Regex.scan(listed)
        |> Enum.map(fn [_, v] -> v end)
        |> Enum.uniq()
        |> Kernel.--(["--color-edge", "--color-subtle"])

      assert length(variables) > 20

      rule_zero =
        section(Skill.body(), "### Rule zero: style only with core CSS custom properties")

      for v <- variables, do: assert(rule_zero =~ "`#{v}`", v)
    end
  end

  test "says runtime plugins are on by default and names the off value" do
    body = Skill.body()
    assert body =~ "Runtime plugins are **on by default**"
    assert body =~ "`PLATFORM_PLUGINS_DIR=off`"
    refute body =~ "unless the install sets"
  end

  test "names no host, and core code never names the example plugin as a module" do
    body = Skill.body()
    refute body =~ ~r/https?:\/\//
    refute body =~ "Plugins.Sheets"
    assert body =~ "examples/plugins/sheets"
  end
end
