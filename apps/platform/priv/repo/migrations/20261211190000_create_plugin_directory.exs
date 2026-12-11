defmodule Platform.Repo.Migrations.CreatePluginDirectory do
  use Ecto.Migration

  @moduledoc """
  Task 01a26674 stage 1: the versioned plugin directory
  (`Platform.Plugins.Directory`), the store the `plugin` deploy strategy
  publishes into. It is NOT an install's on-disk plugins folder (ADR 0065,
  `Platform.Plugins.Config.plugins_dir/0`); nothing here touches that folder.

    * `plugin_directory_versions`: one immutable row per published
      `(name, version)`, holding the plugin's files (relative path => UTF-8
      text), their digest (`Platform.Plugins.Peer.fingerprint_files/1`) and
      where they came from. The unique index on `(name, version)` is the
      no-overwrite guarantee: no code path updates or deletes a row here.
    * `plugin_directory_entries`: one row per plugin name, whose
      `current_version` says which version is the published one. Moving it
      is the only mutable act (publish, or a republish for rollback). A
      composite foreign key `(name, current_version)` ->
      `plugin_directory_versions (name, version)` means the pointer can only
      name a published version.
    * `plugin_directory_publishes`: the publish requests a plugin deploy
      stage queues and the publisher drains after commit.

  `down` drops the three tables.
  """

  # old-code-compatible: three new tables that no earlier release reads or writes; `down` drops only those tables.

  def up do
    create table(:plugin_directory_versions, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:name, :text, null: false)
      add(:version, :text, null: false)
      add(:digest, :text, null: false)
      add(:files, :map, null: false)
      add(:byte_size, :integer, null: false)
      add(:source_repo, :text)
      add(:source_sha, :text)
      add(:source_path, :text)
      add(:task_id, :uuid)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:plugin_directory_versions, [:name, :version]))

    create table(:plugin_directory_entries, primary_key: false) do
      add(:name, :text, primary_key: true)
      add(:current_version, :text, null: false)
      add(:updated_by_task_id, :uuid)
      timestamps(type: :utc_datetime_usec, inserted_at: false)
    end

    # The pointer can only name a published version: (name, current_version)
    # must be a (name, version) row, backed by the unique index above.
    execute("""
    ALTER TABLE plugin_directory_entries
      ADD CONSTRAINT plugin_directory_entries_current_version_fkey
      FOREIGN KEY (name, current_version)
      REFERENCES plugin_directory_versions (name, version)
    """)

    create table(:plugin_directory_publishes, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:task_id, :uuid)
      add(:stage_id, :uuid)
      add(:validation_id, :uuid)
      add(:kind, :text, null: false)
      add(:name, :text, null: false)
      add(:source_repo, :text)
      add(:source_sha, :text)
      add(:source_path, :text)
      add(:branch, :text)
      add(:republish_version, :text)
      add(:status, :text, null: false, default: "queued")
      add(:result_version, :text)
      add(:result_digest, :text)
      add(:reason, :text)
      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:plugin_directory_publishes, :plugin_directory_publishes_kind_check,
        check: "kind IN ('publish', 'republish')"
      )
    )

    create(
      constraint(:plugin_directory_publishes, :plugin_directory_publishes_status_check,
        check: "status IN ('queued', 'running', 'published', 'failed')"
      )
    )

    create(index(:plugin_directory_publishes, [:status, :inserted_at]))
    create(index(:plugin_directory_publishes, [:task_id]))
  end

  def down do
    drop(table(:plugin_directory_publishes))
    drop(table(:plugin_directory_entries))
    drop(table(:plugin_directory_versions))
  end
end
