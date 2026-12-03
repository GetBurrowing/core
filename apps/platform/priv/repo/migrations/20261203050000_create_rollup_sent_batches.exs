defmodule Platform.Repo.Migrations.CreateRollupSentBatches do
  use Ecto.Migration

  @moduledoc """
  Task 01a23287 stage 3 (ADR 0062): a location's ledger of what it pushed to
  its headquarters install (`Platform.Rollup.Ledger`). One row per push
  attempt: the cursor window, the item count, the outcome and the exact
  bytes sent, gzipped. Kept 90 days. A `not_sending` row (no body) marks the
  moment a location stopped sending because it was unlinked.
  """

  # old-code-compatible: a new table that no earlier release reads or writes.

  def change do
    create table(:rollup_sent_batches, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:sent_at, :utc_datetime_usec, null: false)
      add(:cursor_from, :utc_datetime_usec)
      add(:cursor_to, :utc_datetime_usec)
      add(:item_count, :integer, null: false, default: 0)
      add(:outcome, :string, null: false)
      add(:body_gz, :binary)
    end

    create(index(:rollup_sent_batches, [:sent_at]))
  end
end
