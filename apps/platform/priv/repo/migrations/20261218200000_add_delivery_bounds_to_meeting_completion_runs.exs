defmodule Platform.Repo.Migrations.AddDeliveryBoundsToMeetingCompletionRuns do
  @moduledoc """
  Task 01a28658 stage 1: bound scribe and triage completion redelivery.

  `dispatch_attempts` counts delivered frames for the current role-phase,
  `dispatched_agent_id` names who got the last one (a different role holder
  un-parks the run), and the `parked_*` columns record why the run stopped
  and that its one notice went out. Additive only.
  """
  use Ecto.Migration

  def change do
    alter table(:meeting_completion_runs) do
      add(:dispatch_attempts, :integer, default: 0, null: false)
      add(:dispatched_agent_id, :binary_id)
      add(:parked_at, :utc_datetime_usec)
      add(:parked_reason, :text)
      add(:parked_notified_at, :utc_datetime_usec)
    end
  end
end
