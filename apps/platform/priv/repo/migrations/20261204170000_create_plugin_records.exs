defmodule Platform.Repo.Migrations.CreatePluginRecords do
  use Ecto.Migration

  @moduledoc """
  Task 01a241aa stage 2 (ADR 0065): the record store runtime plugins keep
  their data in (`Platform.Plugins.Store`). This is the ONE core migration of
  the runtime-plugins task; plugins ship no SQL migrations and nothing from a
  plugin ever enters `schema_migrations`.

    * `plugin_records`: one row per record, keyed by
      `(plugin, collection, record_id)`, with a JSON `body` and the
      `schema_version` of the collection that wrote it.
    * No org, space or owner column: every member sees every record a plugin
      stores (ADR 0065 section 7). No row-level security.

  After the table it calls `Platform.Skills.seed_defaults/0`, the existing
  insert-only seeding of built-in skills, so a default skill added to
  `Platform.Skills` by this task is seeded without a second migration.

  `down` drops the table only; seeded skill rows are not migration-owned.
  """

  # old-code-compatible: a new table that no earlier release reads or writes;
  # `down` drops only that table.

  def up do
    create table(:plugin_records, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:plugin, :text, null: false)
      add(:collection, :text, null: false)
      add(:record_id, :text, null: false)
      add(:body, :map, null: false, default: %{})
      add(:schema_version, :integer, null: false)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:plugin_records, [:plugin, :collection, :record_id]))
    create(index(:plugin_records, [:plugin, :collection]))
    create(index(:plugin_records, [:body], using: :gin))

    flush()

    Platform.Skills.seed_defaults()
  end

  def down do
    drop(table(:plugin_records))
  end
end
