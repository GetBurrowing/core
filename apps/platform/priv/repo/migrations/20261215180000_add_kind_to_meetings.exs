defmodule Platform.Repo.Migrations.AddKindToMeetings do
  use Ecto.Migration

  @moduledoc """
  Task 01a2391c stage 1 (ADR 0067): a call from a DM or group DM is an ad-hoc
  `meetings` row of a new kind, `dm_call`, bound to the existing DM chat space
  and to no project.

    * `meetings.kind text NOT NULL DEFAULT 'meeting'`, CHECK in
      `('meeting', 'dm_call')`. Every existing row becomes `meeting`.
    * `project_id` loses NOT NULL, and two CHECKs take its place:
      `meetings_project_required_for_meeting` (a `meeting` row still needs a
      project, so the old invariant holds in the database for every real
      meeting) and `meetings_dm_call_has_no_project` (a `dm_call` row never
      has one, so no project-scoped read or the project move can ever pick it
      up).
    * the partial unique index `meetings_live_dm_call_per_space_index` on
      `(chat_space_id) WHERE kind = 'dm_call' AND status = 'live'`: at most one
      live call per DM, the race guard for two members pressing call at once.

  `down/0` restores NOT NULL on `project_id`; it fails while any `dm_call`
  row exists, which is the honest answer (those rows have no project to go
  back to).
  """

  # old-code-compatible: the previous release never sets kind (it gets the 'meeting' default) and always writes a project_id, so it satisfies both CHECKs, and it never creates a dm_call row, so the partial unique index never applies to its writes.

  def up do
    alter table(:meetings) do
      add(:kind, :text, null: false, default: "meeting")
    end

    create(constraint(:meetings, :meetings_kind_check, check: "kind IN ('meeting', 'dm_call')"))

    execute("ALTER TABLE meetings ALTER COLUMN project_id DROP NOT NULL")

    create(
      constraint(:meetings, :meetings_project_required_for_meeting,
        check: "kind = 'dm_call' OR project_id IS NOT NULL"
      )
    )

    create(
      constraint(:meetings, :meetings_dm_call_has_no_project,
        check: "kind <> 'dm_call' OR project_id IS NULL"
      )
    )

    create(
      unique_index(:meetings, [:chat_space_id],
        name: :meetings_live_dm_call_per_space_index,
        where: "kind = 'dm_call' AND status = 'live'"
      )
    )
  end

  def down do
    drop(index(:meetings, [:chat_space_id], name: :meetings_live_dm_call_per_space_index))
    drop(constraint(:meetings, :meetings_dm_call_has_no_project))
    drop(constraint(:meetings, :meetings_project_required_for_meeting))
    execute("ALTER TABLE meetings ALTER COLUMN project_id SET NOT NULL")
    drop(constraint(:meetings, :meetings_kind_check))

    alter table(:meetings) do
      remove(:kind)
    end
  end
end
