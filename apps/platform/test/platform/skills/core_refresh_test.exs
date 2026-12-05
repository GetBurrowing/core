defmodule Platform.Skills.CoreRefreshTest do
  @moduledoc """
  Core-seeded skills are refreshed when core's body changes, and never when
  the org edited them (task 01a246e2 stage 3): `Platform.Skills.seed_defaults/0`,
  `claim_unedited/1` and `refresh_core_defaults/0`.

  The test database is migrated from zero, so migration
  `20261205210000_add_owner_to_skills.exs` has already claimed the seeded
  defaults; each test sets the rows up the way it needs.
  """
  use Platform.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Platform.Repo
  alias Platform.Skills
  alias Platform.Skills.Skill

  @plugin_skill_slug "writing-a-runtime-plugin"

  defp row(slug), do: Skills.get_skill_by_slug(slug, owner: true)

  defp set!(slug, fields) do
    from(s in Skill, where: s.slug == ^slug) |> Repo.update_all(set: fields)
  end

  test "the migration claimed the never-edited seeded defaults as core" do
    assert %Skill{owner: "core"} = row(@plugin_skill_slug)
    assert %Skill{owner: "core"} = row("meeting-triage-officer")
  end

  test "a core row whose body differs from the code's is refreshed" do
    set!(@plugin_skill_slug, content: "An older body.", description: "Older.")

    assert Skills.refresh_core_defaults() >= 1

    refreshed = row(@plugin_skill_slug)
    assert refreshed.content == Platform.Plugins.Skill.body()
    assert refreshed.description == Platform.Plugins.Skill.description()
    assert refreshed.owner == "core"
    assert Skills.refresh_core_defaults() == 0
  end

  test "an org edit makes the row the org's, and a refresh never overwrites it" do
    {:ok, edited} =
      Skills.update_skill(row(@plugin_skill_slug), %{content: "Our own plugin rules."})

    assert edited.owner == nil
    assert row(@plugin_skill_slug).owner == nil

    Skills.refresh_core_defaults()

    assert %Skill{owner: nil, content: "Our own plugin rules."} = row(@plugin_skill_slug)
  end

  test "claim_unedited/1 claims only rows nobody edited" do
    set!(@plugin_skill_slug, owner: nil)
    set!("meeting-triage-officer", owner: nil)

    # An edited row: updated_at moved past inserted_at.
    row = row("meeting-triage-officer")
    set!("meeting-triage-officer", updated_at: DateTime.add(row.inserted_at, 60, :second))

    assert Skills.claim_unedited([@plugin_skill_slug, "meeting-triage-officer"]) == 1
    assert row(@plugin_skill_slug).owner == "core"
    assert row("meeting-triage-officer").owner == nil

    # Claiming never touches updated_at.
    claimed = row(@plugin_skill_slug)
    assert claimed.updated_at == claimed.inserted_at
  end

  test "seed_defaults/0 re-inserts a missing default unedited, and refresh claims it" do
    Repo.delete!(row(@plugin_skill_slug))
    assert row(@plugin_skill_slug) == nil

    assert :ok = Skills.seed_defaults()
    seeded = row(@plugin_skill_slug)
    assert seeded.owner == nil
    assert seeded.updated_at == seeded.inserted_at
    assert seeded.content == Platform.Plugins.Skill.body()

    assert :ok = Skills.seed_defaults()
    assert Repo.aggregate(from(s in Skill, where: s.slug == ^@plugin_skill_slug), :count) == 1

    Skills.refresh_core_defaults()
    assert row(@plugin_skill_slug).owner == "core"
  end

  test "a plain schema read does not select the owner column" do
    assert %Skill{owner: nil} = Skills.get_skill_by_slug(@plugin_skill_slug)
    assert %Skill{owner: "core"} = Skills.get_skill_by_slug(@plugin_skill_slug, owner: true)
  end

  # Task 01a246e2 stage 4: the body that teaches background spaces reaches an
  # install that already has the skill through the migration's refresh. The
  # rows are put back into the state the previous release leaves them in
  # (owner NULL, the older body), then the migration's call runs.
  describe "the stage 4 body on an existing install" do
    defp previous_body do
      [before, _] = String.split(Platform.Plugins.Skill.body(), "## Background spaces", parts: 2)
      before
    end

    test "an unedited row with the previous body is claimed and brought up to date" do
      row = row(@plugin_skill_slug)
      set!(@plugin_skill_slug, owner: nil, content: previous_body(), updated_at: row.inserted_at)

      Skills.refresh_core_defaults()

      refreshed = row(@plugin_skill_slug)
      assert refreshed.owner == "core"
      assert refreshed.content == Platform.Plugins.Skill.body()
      assert refreshed.content =~ "## Background spaces"
      assert refreshed.content =~ "## Worked example: a Summaries plugin with background spaces"
    end

    test "an edited row with the previous body keeps it" do
      row = row(@plugin_skill_slug)

      set!(@plugin_skill_slug,
        owner: nil,
        content: previous_body(),
        updated_at: DateTime.add(row.inserted_at, 60, :second)
      )

      Skills.refresh_core_defaults()

      kept = row(@plugin_skill_slug)
      assert kept.owner == nil
      assert kept.content == previous_body()
      refute kept.content =~ "## Background spaces"
    end
  end
end
