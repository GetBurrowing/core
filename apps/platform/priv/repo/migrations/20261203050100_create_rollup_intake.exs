defmodule Platform.Repo.Migrations.CreateRollupIntake do
  use Ecto.Migration

  @moduledoc """
  Task 01a23287 stage 3 (ADR 0062): headquarters' store for what its
  locations push (`Platform.Rollup.Intake`).

    * `rollup_feed_items`: the raw feed items, one row per (child, item),
      upserted only when the item's `updated_at` moves forward. Purged
      after 90 days (`config :platform, :rollup_raw_retention_days`).
    * `rollup_child_limits`: the limits each location declared in its last
      feed header: category and target id, who set it and when. Never a
      space name.
    * `rollup_children`: per location, when its last batch arrived and the
      outcomes of its last three batches.
  """

  # old-code-compatible: new tables that no earlier release reads or writes.

  def change do
    create table(:rollup_feed_items, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:child_install_id, :string, null: false)
      add(:item_id, :string, null: false)
      add(:kind, :string, null: false)
      add(:source_path, :text)
      add(:space_id, :string)
      add(:title, :text)
      add(:body, :text)
      add(:author_name, :text)
      add(:url, :text)
      add(:item_created_at, :utc_datetime_usec)
      add(:updated_at, :utc_datetime_usec, null: false)
      add(:received_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:rollup_feed_items, [:child_install_id, :item_id]))
    create(index(:rollup_feed_items, [:child_install_id, :space_id]))
    create(index(:rollup_feed_items, [:received_at]))

    create table(:rollup_child_limits, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:child_install_id, :string, null: false)
      add(:category, :string, null: false)
      add(:target_id, :string)
      add(:set_by, :text)
      add(:set_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(index(:rollup_child_limits, [:child_install_id]))

    create table(:rollup_children, primary_key: false) do
      add(:child_install_id, :string, primary_key: true)
      add(:last_received_at, :utc_datetime_usec)
      add(:recent_outcomes, {:array, :map}, null: false, default: [])
      timestamps(type: :utc_datetime_usec)
    end
  end
end
