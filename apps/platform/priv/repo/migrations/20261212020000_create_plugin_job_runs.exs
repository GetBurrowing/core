defmodule Platform.Repo.Migrations.CreatePluginJobRuns do
  use Ecto.Migration

  @moduledoc """
  Task 01a25b38 stage 2: `plugin_job_runs`, one row per run of a runtime
  plugin's scheduled job (`Platform.Plugins.Jobs`). The unique index on
  `(plugin, job, scheduled_for)` is the claim: the node whose insert for a
  scheduled time succeeds runs it, so each time runs once per install with no
  leader election.

  Additive and up-only: a new table no earlier release reads or writes.
  """

  # old-code-compatible: one new table that no earlier release reads or writes.

  def up do
    create table(:plugin_job_runs, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:plugin, :text, null: false)
      add(:job, :text, null: false)
      add(:scheduled_for, :utc_datetime_usec, null: false)
      add(:status, :text, null: false)
      add(:error, :text)
      add(:node, :text)
      add(:started_at, :utc_datetime_usec)
      add(:finished_at, :utc_datetime_usec)
      add(:late, :boolean, null: false, default: false)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create(
      constraint(:plugin_job_runs, :plugin_job_runs_status_check,
        check: "status IN ('running', 'ok', 'failed', 'timed_out')"
      )
    )

    create(unique_index(:plugin_job_runs, [:plugin, :job, :scheduled_for]))

    execute("""
    CREATE INDEX plugin_job_runs_plugin_job_scheduled_for_desc_index
      ON plugin_job_runs (plugin, job, scheduled_for DESC)
    """)
  end
end
