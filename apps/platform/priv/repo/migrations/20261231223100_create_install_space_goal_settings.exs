defmodule Platform.Repo.Migrations.CreateInstallSpaceGoalSettings do
  @moduledoc """
  Task 01a2cdeb-95e6 stage 1: the `install_space_goal_settings` singleton
  behind `Platform.SpaceGoals.Policy`: which people may set a space's goal
  (`who_can_set`, `admins` or `everyone`). Same shape as
  `install_agent_settings`, with no row seeded: an empty table reads as
  `admins`, and the first save inserts the row.
  """
  use Ecto.Migration

  # old-code-compatible: a new table that no earlier release reads or writes; its check constraints and unique index cover only its own rows.

  def up do
    create table(:install_space_goal_settings, primary_key: false) do
      add(:id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:singleton, :boolean, null: false, default: true)
      add(:who_can_set, :string, null: false, default: "admins")

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:install_space_goal_settings, :install_space_goal_settings_singleton_true,
        check: "singleton"
      )
    )

    create(
      constraint(:install_space_goal_settings, :install_space_goal_settings_who_can_set_valid,
        check: "who_can_set IN ('admins', 'everyone')"
      )
    )

    create(unique_index(:install_space_goal_settings, [:singleton]))
  end

  def down do
    drop(table(:install_space_goal_settings))
  end
end
