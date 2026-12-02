defmodule Platform.Repo.Migrations.CreateRollupLimits do
  use Ecto.Migration

  @moduledoc """
  Task 01a23287 stage 1 (ADR 0062): the limits a location admin sets on what
  this install's rollup feed carries (`Platform.Rollup.Limits`). One row per
  limit; clearing a limit stamps `cleared_at` and keeps the row, so the feed
  can tell a newly limited target (tombstones) from a newly cleared one
  (resend). At most one ACTIVE limit per (category, target).
  """

  # old-code-compatible: a new table that no earlier release reads or writes.

  def change do
    create table(:rollup_limits, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:category, :string, null: false)
      add(:target_id, :binary_id)
      add(:set_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all))
      add(:set_at, :utc_datetime_usec, null: false)
      add(:cleared_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(
        :rollup_limits,
        [:category, "coalesce(target_id, '00000000-0000-0000-0000-000000000000'::uuid)"],
        where: "cleared_at IS NULL",
        name: :rollup_limits_active_index
      )
    )

    create(
      constraint(:rollup_limits, :rollup_limits_category_check,
        check: "category IN ('space', 'messages', 'journal', 'pages')"
      )
    )
  end
end
