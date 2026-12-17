defmodule Platform.Repo.Migrations.CreateInstallAgentSettings do
  @moduledoc """
  Task 01a285eb-5451 stage 1: the `install_agent_settings` singleton behind `Platform.Agents.AddPolicy`:
  who on this install may add agents (`who_can_add`, `everyone` or
  `admins`). Same shape as `install_link_unfurl_settings` (a CHECK on
  `singleton` plus a unique index), with one deliberate difference: NO row
  is seeded. `AddPolicy.get/0` reads an empty table as `everyone`, so every
  existing install keeps today's behaviour with no data step, and the first
  admin save inserts the row.
  """
  use Ecto.Migration

  # old-code-compatible: a new table that no earlier release reads or writes; its check constraints and unique index cover only its own rows.

  def up do
    create table(:install_agent_settings, primary_key: false) do
      add(:id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:singleton, :boolean, null: false, default: true)
      add(:who_can_add, :string, null: false, default: "everyone")

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:install_agent_settings, :install_agent_settings_singleton_true,
        check: "singleton"
      )
    )

    create(
      constraint(:install_agent_settings, :install_agent_settings_who_can_add_valid,
        check: "who_can_add IN ('everyone', 'admins')"
      )
    )

    create(unique_index(:install_agent_settings, [:singleton]))
  end

  def down do
    drop(table(:install_agent_settings))
  end
end
