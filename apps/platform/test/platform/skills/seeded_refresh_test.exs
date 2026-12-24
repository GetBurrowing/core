defmodule Platform.Skills.SeededRefreshTest do
  @moduledoc """
  Both plugin skills ride core's one refresh (task 01a246ee stage 2,
  `0065-runtime-plugins.md § 9. Contract stability`): "Writing a runtime
  plugin" (`Platform.Plugins.Skill`) and "Turning a prototype into a
  plugin" (`Platform.Plugins.PrototypeSkill`) are `core`
  rows that `Platform.Skills.refresh_core_defaults/0` keeps current, an org
  edit is never overwritten and is reported as `seeded_update_available`,
  and a changed body cannot ship without a refresh migration (the hash guard
  at the bottom).

  The test database is migrated from zero, so every migration has already
  run; each test puts the rows into the state it needs.
  """
  use Platform.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Platform.Repo
  alias Platform.Skills
  alias Platform.Skills.Skill
  alias Platform.Skills.ToolHandlers

  @plugin_skills [
    {"writing-a-runtime-plugin", Platform.Plugins.Skill},
    {"turning-a-prototype-into-a-plugin", Platform.Plugins.PrototypeSkill}
  ]

  defp row(slug), do: Skills.get_skill_by_slug(slug, owner: true)

  defp set!(slug, fields) do
    from(s in Skill, where: s.slug == ^slug) |> Repo.update_all(set: fields)
  end

  test "both plugin skills are seeded defaults with the slugs this test names" do
    shipped = Skills.shipped_defaults() |> Map.new(&{&1.slug, &1})

    for {slug, mod} <- @plugin_skills do
      assert %{name: name, content: content} = Map.fetch!(shipped, slug)
      assert name == mod.name()
      assert content == mod.body()
    end
  end

  test "migrating from zero leaves both plugin skills owned by core with the shipped body" do
    # The stage 1 seed migration (20261205190000) runs before the owner column
    # (20261205210000), so this proves the later claim reached its row.
    for {slug, mod} <- @plugin_skills do
      assert %Skill{owner: "core"} = skill = row(slug)
      assert skill.content == mod.body()
      assert skill.description == mod.description()
    end
  end

  for {slug, mod} <- @plugin_skills do
    describe "#{slug}" do
      @slug slug
      @mod mod

      test "an unedited core row with an older body gets the shipped body" do
        set!(@slug, content: "An older body.", description: "Older.")

        assert Skills.refresh_core_defaults() >= 1

        refreshed = row(@slug)
        assert refreshed.owner == "core"
        assert refreshed.content == @mod.body()
        assert refreshed.description == @mod.description()
        refute Skills.seeded_update_available?(refreshed)
      end

      test "an unowned, never-edited row (the out-of-order seed) is claimed and refreshed" do
        # An install that ran 20261205210000 before 20261205190000 holds the
        # row with owner NULL and updated_at == inserted_at; migration
        # 20261205220000's refresh claims it.
        skill = row(@slug)
        set!(@slug, owner: nil, content: "An older body.", updated_at: skill.inserted_at)

        Skills.refresh_core_defaults()

        assert %Skill{owner: "core"} = refreshed = row(@slug)
        assert refreshed.content == @mod.body()
      end

      test "an org-edited row keeps its body byte for byte and reports an update" do
        edited_body = "Our own rules.\n\n  Trailing spaces stay.  \n"
        {:ok, edited} = Skills.update_skill(row(@slug), %{content: edited_body})
        assert edited.owner == nil

        Skills.refresh_core_defaults()

        kept = row(@slug)
        assert kept.owner == nil
        assert kept.content == edited_body
        assert Skills.seeded_update_available?(kept)

        assert {:ok, %{seeded_update_available: true, content: ^edited_body}} =
                 ToolHandlers.get(%{"slug" => @slug}, %{})

        assert {:ok, %{skills: skills}} = ToolHandlers.list(%{}, %{})
        assert %{seeded_update_available: true} = Enum.find(skills, &(&1.slug == @slug))
      end

      test "skill_upsert onto the core row makes it the org's and the refresh leaves it" do
        assert {:ok, %{action: :updated, seeded_update_available: true}} =
                 ToolHandlers.upsert(
                   %{"name" => @mod.name(), "content" => "Upserted by the org."},
                   %{}
                 )

        assert row(@slug).owner == nil

        Skills.refresh_core_defaults()

        assert %Skill{owner: nil, content: "Upserted by the org."} = row(@slug)
      end

      test "an org row that matches the shipped body reports no update" do
        {:ok, _} = Skills.update_skill(row(@slug), %{content: @mod.body()})

        kept = row(@slug)
        assert kept.owner == nil
        refute Skills.seeded_update_available?(kept)

        assert {:ok, %{seeded_update_available: false}} =
                 ToolHandlers.get(%{"slug" => @slug}, %{})
      end
    end
  end

  test "core rows and rows that are not seeded defaults never report an update" do
    assert {:ok, %{seeded_update_available: false}} =
             ToolHandlers.get(%{"slug" => "writing-a-runtime-plugin"}, %{})

    {:ok, own} = Skills.create_skill(%{name: "An org playbook", content: "Ours."})
    refute Skills.seeded_update_available?(row(own.slug))

    assert {:ok, %{skills: skills}} = ToolHandlers.list(%{}, %{})
    assert %{seeded_update_available: false} = Enum.find(skills, &(&1.slug == own.slug))
  end

  # ── The refresh-only-from-migrations guard ───────────────────────────────
  #
  # The refresh runs only from migrations, so a seeded default whose text
  # changes reaches an existing install only when a NEW migration calls
  # `Platform.Skills.refresh_core_defaults()`. Every default is pinned here:
  # slug => {sha256 of its shipped text, version of the migration that last
  # refreshed it}. Change a default's description or content and this fails
  # until you add that migration and record its version with the new hash.

  @refreshed %{
    "meeting-triage-officer" =>
      {"fe67fdc8e257c506dd39d54b1ee7a5e782cbc3d901b489008d5e6ffdb4cd9b42", "20261205210000"},
    "writing-a-runtime-plugin" =>
      {"0c64f32bc01c1c783442178bf7c84c843c8c9aded3302d180228664eae309bf3", "20261212070000"},
    "turning-a-prototype-into-a-plugin" =>
      {"b340eb329efb2d4c5f0f4f21f363719fc7a33d47dead5661548547092a9e49bb", "20261212070000"},
    "working-on-a-schedule" =>
      {"0c339a713545228dbdb66459557442ef36b9679821f11515f2a7a4864e3440be", "20261224190000"}
  }

  @migrations_dir Path.expand("../../../priv/repo/migrations", __DIR__)
  # The refresh needs the owner column, added by this migration.
  @owner_column_version "20261205210000"

  defp shipped_hash(%{description: d, content: c}),
    do: :crypto.hash(:sha256, d <> "\n\n" <> c) |> Base.encode16(case: :lower)

  defp migration_versions do
    @migrations_dir
    |> File.ls!()
    |> Enum.flat_map(fn f ->
      case Regex.run(~r/^(\d{14})_.*\.exs$/, f) do
        [_, v] -> [{v, Path.join(@migrations_dir, f)}]
        _ -> []
      end
    end)
    |> Enum.sort()
  end

  defp add_migration_hint do
    {latest, _} = List.last(migration_versions())

    "add a migration under priv/repo/migrations with a version after #{latest} " <>
      "whose up/0 calls Platform.Skills.refresh_core_defaults()"
  end

  test "every seeded default is pinned by the guard, and nothing else is" do
    shipped = Skills.shipped_defaults() |> Enum.map(& &1.slug) |> MapSet.new()
    pinned = @refreshed |> Map.keys() |> MapSet.new()

    for slug <- MapSet.difference(shipped, pinned) do
      flunk(
        "seeded default #{inspect(slug)} is not in @refreshed. Existing installs " <>
          "gain a new default only from a migration: #{add_migration_hint()}, then add " <>
          "#{inspect(slug)} => {\"<sha256>\", \"<that version>\"} to @refreshed."
      )
    end

    for slug <- MapSet.difference(pinned, shipped) do
      flunk("@refreshed pins #{inspect(slug)}, which is no longer a seeded default; remove it.")
    end
  end

  test "no seeded default's text changed without a refresh migration" do
    changed =
      for %{slug: slug} = skill <- Skills.shipped_defaults(),
          {pinned_hash, version} <- [Map.get(@refreshed, slug)],
          hash = shipped_hash(skill),
          hash != pinned_hash do
        "the shipped text of seeded skill #{inspect(slug)} changed (sha256 is now " <>
          "#{hash}, @refreshed pins #{pinned_hash}, last refreshed by migration " <>
          "#{version}); set @refreshed[#{inspect(slug)}] to " <>
          "{#{inspect(hash)}, \"<the new version>\"}"
      end

    assert changed == [],
           Enum.join(changed, "\n") <>
             "\nExisting installs never see a changed seeded skill unless a migration " <>
             "refreshes it: #{add_migration_hint()}, and record its version above."
  end

  test "every recorded migration exists and calls the refresh" do
    files = Map.new(migration_versions())

    for {slug, {_hash, version}} <- @refreshed do
      path = Map.get(files, version)
      assert path, "@refreshed[#{inspect(slug)}] names migration #{version}, which does not exist"

      assert version >= @owner_column_version,
             "migration #{version} (#{inspect(slug)}) is older than the owner column " <>
               "(#{@owner_column_version}); the refresh cannot run there"

      assert File.read!(path) =~ "Platform.Skills.refresh_core_defaults()",
             "migration #{version}, recorded for #{inspect(slug)}, does not call " <>
               "Platform.Skills.refresh_core_defaults()"
    end
  end
end
