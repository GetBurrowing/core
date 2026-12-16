defmodule Platform.Repo.Migrations.CreateUpdateHolds do
  use Ecto.Migration

  @moduledoc """
  Task 01a24683 stage 1: `update_holds`, one row per release the host updater
  held because it crosses an irreversible migration
  (`Platform.Updates.Holds`).

    * `release_digest` is UNIQUE: it is the once-per-release key, so the same
      held status observed on every sweep stays one row.
    * `held_since` is core's first observation of the hold, not the
      updater's.
    * `last_try` records a failed Update now (`backup_failed` when the
      database dump failed, `update_failed` when the switch failed after the
      crossing); `resolution` is `applied` or `replaced`.
    * `notified_at` is written by the notices that read this table.

  Additive only, and deliberately NOT in
  `deployment/release/irreversible-migrations.txt`: dropping the table loses
  nothing an earlier release reads.
  """

  # old-code-compatible: a new table that no earlier release reads or writes;
  # `down` drops only that table.

  def up do
    create table(:update_holds, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:release_digest, :text, null: false)
      add(:pending_irreversible, {:array, :text}, null: false, default: [])
      add(:held_since, :utc_datetime_usec, null: false)
      add(:auto_update, :boolean)
      add(:last_try, :text)
      add(:last_try_at, :utc_datetime_usec)
      add(:resolution, :text)
      add(:resolved_at, :utc_datetime_usec)
      add(:notified_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:update_holds, [:release_digest]))

    create(
      constraint(:update_holds, :update_holds_last_try_check,
        check: "last_try IS NULL OR last_try IN ('backup_failed', 'update_failed')"
      )
    )

    create(
      constraint(:update_holds, :update_holds_resolution_check,
        check: "resolution IS NULL OR resolution IN ('applied', 'replaced')"
      )
    )
  end

  def down do
    drop(table(:update_holds))
  end
end
