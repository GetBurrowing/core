defmodule Platform.Repo.Migrations.CreateRollupEntries do
  use Ecto.Migration

  @moduledoc """
  Task 01a23287 stage 4 (ADR 0062): headquarters' rolled-up knowledge base
  and its curation queue (`Platform.Rollup.Curation`, `Platform.Rollup.Entries`).

    * `rollup_feed_items.curated_at`: the `received_at` of the version of an
      item the curator last accepted. An item is queued for curation while
      this is null or older than its `received_at`.
    * `rollup_entries`: one row per entry key the curator returned, with the
      `curator_version` that wrote it.
    * `rollup_entry_sections`: the entry's sections, one per location as the
      curator returned them: the location, the source item ids, the item
      URLs as headquarters received them, and the body.
    * `rollup_curation_state`: one row (`name = "curation"`): when curation
      paused, why, and when it last succeeded.

  Core stores what the curator returns; it holds no merge or grooming logic.
  """

  # old-code-compatible: new tables and one nullable column on a table that no
  # earlier release reads or writes.

  def change do
    alter table(:rollup_feed_items) do
      add(:curated_at, :utc_datetime_usec)
    end

    create table(:rollup_entries, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:key, :string, null: false)
      add(:title, :text)
      add(:curator_version, :string)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:rollup_entries, [:key]))

    create table(:rollup_entry_sections, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:entry_id, :binary_id, null: false)
      add(:position, :integer, null: false, default: 0)
      add(:location_install_id, :string)
      add(:location_name, :text)
      add(:location_url, :text)
      add(:source_item_ids, {:array, :string}, null: false, default: [])
      add(:sources, {:array, :map}, null: false, default: [])
      add(:body, :text)
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:rollup_entry_sections, [:entry_id]))
    create(index(:rollup_entry_sections, [:location_install_id]))

    create table(:rollup_curation_state, primary_key: false) do
      add(:name, :string, primary_key: true)
      add(:paused_since, :utc_datetime_usec)
      add(:paused_reason, :string)
      add(:failures, :integer, null: false, default: 0)
      add(:last_success_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end
  end
end
