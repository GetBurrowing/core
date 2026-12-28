defmodule Platform.Repo.Migrations.CreateAgentJobs do
  use Ecto.Migration

  @moduledoc """
  Task 01a2a5fc stage 1: agents' own timed jobs (`Platform.AgentJobs`).

    * `agent_jobs`: one row per job an agent has. Keyed to the AGENT, never
      to its runtime, so a new harness, machine or login leaves it as it is.
    * `agent_job_runs`: one row per due time. The unique index on
      `(job_id, due_at)` is the claim: a due time is recorded once per
      install.

  `report_state` is what the reporter reads. It is NULL exactly while the run
  has not ended, and a state that names a report has a message id; the two
  check constraints say so, so an update that ends a run and forgets its
  report cannot be stored. `held` marks a missed run whose report waits for
  the job's next one.

  Additive: two new tables no earlier release reads or writes.
  """

  # old-code-compatible: two new tables that no earlier release reads or writes.

  def change do
    create table(:agent_jobs, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:agent_id, references(:agents, type: :binary_id, on_delete: :delete_all), null: false)
      add(:space_id, references(:chat_spaces, type: :binary_id, on_delete: :nilify_all))
      add(:name, :text, null: false)
      add(:instructions, :text, null: false)
      add(:schedule, :text, null: false)
      add(:time_zone, :text, null: false)
      add(:check_text, :text, null: false)
      add(:expects, :map, null: false)
      add(:start_within_min, :integer, null: false, default: 30)
      add(:finish_within_min, :integer, null: false, default: 60)
      add(:status, :text, null: false, default: "on")
      add(:paused_reason, :text)
      add(:paused_at, :utc_datetime_usec)
      add(:next_due_at, :utc_datetime_usec)
      add(:held_since, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(constraint(:agent_jobs, :agent_jobs_status_check, check: "status IN ('on', 'paused')"))

    # Also serves reads by agent.
    create(
      unique_index(:agent_jobs, [:agent_id, "lower(name)"], name: :agent_jobs_agent_id_name_index)
    )

    create(index(:agent_jobs, [:space_id]))
    create(index(:agent_jobs, [:next_due_at], where: "status = 'on'"))

    create table(:agent_job_runs, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:job_id, references(:agent_jobs, type: :binary_id, on_delete: :delete_all), null: false)
      # Copied at the due time, so a later change of the job does not rewrite
      # what a run was.
      add(:agent_id, :binary_id, null: false)
      add(:space_id, :binary_id)
      add(:job_name, :text, null: false)
      add(:due_at, :utc_datetime_usec, null: false)
      add(:start_by, :utc_datetime_usec, null: false)
      add(:sent_at, :utc_datetime_usec)
      add(:send_count, :integer, null: false, default: 0)
      add(:started_at, :utc_datetime_usec)
      add(:finish_by, :utc_datetime_usec)
      add(:finished_at, :utc_datetime_usec)
      add(:late, :boolean, null: false, default: false)
      add(:status, :text, null: false)
      add(:cause, :text)
      add(:summary, :text)
      add(:artifacts, :map)
      add(:agent_check, :map)
      add(:core_check, :map)
      add(:missed_before, :integer, null: false, default: 0)
      add(:report_state, :text)
      add(:report_message_id, :binary_id)
      add(:report_space_id, :binary_id)
      add(:reported_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:agent_job_runs, :agent_job_runs_status_check,
        check: "status IN ('due', 'running', 'passed', 'failed', 'empty', 'missed')"
      )
    )

    create(
      constraint(:agent_job_runs, :agent_job_runs_report_state_check,
        check:
          "(status IN ('due', 'running')) = (report_state IS NULL) AND " <>
            "(report_state IS NULL OR report_state IN ('due', 'posted', 'held', 'carried', 'dropped'))"
      )
    )

    create(
      constraint(:agent_job_runs, :agent_job_runs_report_message_check,
        check:
          "(COALESCE(report_state, '') IN ('due', 'posted', 'carried')) = " <>
            "(report_message_id IS NOT NULL)"
      )
    )

    create(unique_index(:agent_job_runs, [:job_id, :due_at]))

    # What a tick reads: runs still going, and ended runs whose own report is
    # not posted yet. A held run is in neither set.
    create(
      index(:agent_job_runs, [:status],
        name: :agent_job_runs_open_index,
        where: "report_state IS NULL OR report_state = 'due'"
      )
    )
  end
end
