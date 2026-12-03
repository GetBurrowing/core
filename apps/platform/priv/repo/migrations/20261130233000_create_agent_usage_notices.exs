defmodule Platform.Repo.Migrations.CreateAgentUsageNotices do
  use Ecto.Migration

  @moduledoc """
  Task 01a22e24 stage 3: one row per (billing period, threshold) an install
  has already notified its admins about, so the 50% and 90% agent usage
  notices go out once per period (`Platform.Hosting.UsageNotices`). Dedupe
  markers are not secrets, so they live here and not in the Vault.
  """

  # old-code-compatible: a new table that no earlier release reads or writes.

  def change do
    create table(:agent_usage_notices, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:period_start, :date, null: false)
      add(:threshold, :integer, null: false)
      add(:used_pct, :integer, null: false)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:agent_usage_notices, [:period_start, :threshold]))
  end
end
