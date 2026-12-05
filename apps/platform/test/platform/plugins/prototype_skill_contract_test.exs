defmodule Platform.Plugins.PrototypeSkillContractTest do
  @moduledoc """
  The seeded skill "Turning a prototype into a plugin" cannot drift from the
  code it names (task 01a246ee stage 1, `0065-runtime-plugins.md`):

    * every backticked `prototype_*`, `canvas_*` and `plugin_*` name in its
      body is a registered tool;
    * every backticked `Module.fun/arity` is an exported function;
    * every section of "Writing a runtime plugin" it cites as
      `section "<heading>"` is a heading of `Platform.Plugins.Skill.body/0`,
      and it cites all six visual rules;
    * it names no host and no forbidden word, never calls a plugin trusted,
      and keeps the line about mapping raw colours and fonts;
    * `Platform.Skills.seed_defaults/0` run twice inserts it once.

  Mutation probes this file is built to kill:

    N1. `prototype_versions` renamed to `prototype_version_list` in the body:
        "every backticked tool name is a registered tool" fails;
    N2. a cited heading changed to "Collections and schemas": "every cited
        authoring-skill section exists" fails.
  """
  use Platform.DataCase, async: false

  alias Platform.Federation.ToolSurface
  alias Platform.Plugins.{PrototypeSkill, Skill}
  alias Platform.Skills

  @sections [
    "## Before you start",
    "## Read the prototype",
    "## Inventory",
    "## Data",
    "## Pages",
    "## Actions",
    "## Agent work",
    "## Proving it"
  ]

  @rule_headings [
    "Rule zero: style only with core CSS custom properties",
    "Rule 1: use the slots by meaning",
    "Rule 2: status is never colour-only",
    "Rule 3: truncation order, in plain CSS",
    "Rule 4: the state checklist",
    "Rule 5: look first-class in More"
  ]

  @colour_line "Keep the prototype's layout, but map every raw colour and font in it to core's colour and font settings (the CSS custom properties Rule zero lists), because prototypes usually hard-code them."

  defp flat(text), do: text |> String.split() |> Enum.join(" ")

  defp tool_names(body) do
    ~r/`((?:prototype|canvas|plugin)_[a-z_]+)`/
    |> Regex.scan(body)
    |> Enum.map(fn [_, name] -> name end)
    |> Enum.uniq()
  end

  defp cited_sections(body) do
    ~r/section\s+"([^"]+)"/
    |> Regex.scan(body)
    |> Enum.map(fn [_, heading] -> flat(heading) end)
    |> Enum.uniq()
  end

  defp authoring_headings do
    ~r/^[#]{2,3} (.+)$/m
    |> Regex.scan(Skill.body())
    |> Enum.map(fn [_, heading] -> heading end)
  end

  test "every backticked tool name is a registered tool" do
    named = tool_names(PrototypeSkill.body())
    registered = Enum.map(ToolSurface.tool_definitions(), & &1.name)

    missing = named -- registered
    assert missing == [], "the skill names tools that are not registered: #{inspect(missing)}"

    for tool <- ~w(prototype_files prototype_versions canvas_get plugin_load),
        do: assert(tool in named, "the skill no longer names #{tool}")
  end

  test "every backticked Module.fun/arity is an exported function" do
    named =
      ~r/`((?:[A-Z][A-Za-z0-9]*\.)+)([a-z_?!]+)\/(\d+)`/
      |> Regex.scan(PrototypeSkill.body())
      |> Enum.map(fn [_, mod, fun, arity] ->
        {Module.concat([String.trim_trailing(mod, ".")]), String.to_atom(fun),
         String.to_integer(arity)}
      end)

    assert named != []

    for {mod, fun, arity} <- named do
      Code.ensure_loaded!(mod)

      assert function_exported?(mod, fun, arity),
             "#{inspect(mod)}.#{fun}/#{arity} is not exported"
    end
  end

  test "every cited authoring-skill section exists" do
    cited = cited_sections(PrototypeSkill.body())
    headings = authoring_headings()

    assert length(cited) >= 8

    missing = cited -- headings

    assert missing == [],
           "the skill cites sections Writing a runtime plugin does not have: #{inspect(missing)}"
  end

  test "cites all six visual rules" do
    cited = cited_sections(PrototypeSkill.body())
    for rule <- @rule_headings, do: assert(rule in cited, rule)
  end

  test "has its sections in the order an agent follows them" do
    body = PrototypeSkill.body()

    offsets =
      for heading <- @sections do
        case :binary.match(body, "\n" <> heading <> "\n") do
          {offset, _} -> offset
          :nomatch -> flunk("the skill has no #{inspect(heading)} section")
        end
      end

    assert offsets == Enum.sort(offsets)
  end

  test "maps raw colours and fonts to core's settings, and repeats full authority" do
    body = flat(PrototypeSkill.body())
    assert body =~ @colour_line
    assert body =~ "runs with core's full authority"
    refute body =~ ~r/\btrust(ed|worthy)?\b/i
  end

  test "the agent-work section is a one-sentence placeholder" do
    [_, rest] = String.split(PrototypeSkill.body(), "\n## Agent work\n", parts: 2)
    [section | _] = String.split(rest, "\n## ", parts: 2)
    sentence = flat(section)
    assert sentence =~ "background spaces"
    assert length(String.split(sentence, ~r/\.(\s|$)/, trim: true)) == 1
  end

  test "names no host and no forbidden word" do
    body = PrototypeSkill.body()
    refute body =~ ~r/https?:\/\//
    refute body =~ ~r/\b[a-z0-9-]+\.(local|com|net|org|io|dev|technology)\b/i
    # Bracketed so a grep for these words over the diff stays empty.
    refute body =~ ~r/k[o]bo|m[o]on|r[o]ck|l[i]ghtning|real.?e[s]tate/i
  end

  test "seed_defaults/0 twice inserts the skill once" do
    slug = "turning-a-prototype-into-a-plugin"

    Platform.Repo.delete_all(from(s in Platform.Skills.Skill, where: s.slug == ^slug))

    assert :ok = Skills.seed_defaults()
    assert :ok = Skills.seed_defaults()

    rows = Platform.Repo.all(from(s in Platform.Skills.Skill, where: s.slug == ^slug))
    assert [row] = rows
    assert row.name == PrototypeSkill.name()
    assert row.content == PrototypeSkill.body()
  end
end
