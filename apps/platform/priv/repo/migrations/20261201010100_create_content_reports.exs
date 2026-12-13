defmodule Platform.Repo.Migrations.CreateContentReports do
  @moduledoc """
  Content reports (task 01a1934d stage 3, App Store guideline 1.2). A person
  reports a message; the report reaches the install's admins
  (`Platform.Chat.Moderation.report_message/3`), who resolve it from
  `/admin/reports`.

  `message_id` and `space_id` are nilified when the message or space goes, so
  a report outlives what it was about. `reported_user_id` has no cascade:
  users are archived, never hard-deleted, and a report on a user who later
  deleted their account must still resolve.
  """
  use Ecto.Migration

  # old-code-compatible: a new table that no earlier release reads or writes; its checks cover only its own rows.

  def change do
    create table(:content_reports, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(:reporter_user_id, references(:users, type: :binary_id, on_delete: :nothing),
        null: false
      )

      add(:reported_user_id, references(:users, type: :binary_id, on_delete: :nothing))
      add(:reported_agent_id, references(:agents, type: :binary_id, on_delete: :nilify_all))
      add(:message_id, references(:chat_messages, type: :binary_id, on_delete: :nilify_all))
      add(:space_id, references(:chat_spaces, type: :binary_id, on_delete: :nilify_all))
      add(:reason, :string, null: false, default: "other")
      add(:note, :text)
      add(:message_excerpt, :text)
      add(:status, :string, null: false, default: "open")
      add(:resolution, :string)
      add(:resolved_by_user_id, references(:users, type: :binary_id, on_delete: :nothing))
      add(:resolved_at, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:content_reports, [:status, :inserted_at]))
    create(index(:content_reports, [:message_id]))

    create(
      constraint(:content_reports, :content_reports_reason,
        check: "reason IN ('spam','harassment','objectionable','other')"
      )
    )

    create(
      constraint(:content_reports, :content_reports_status, check: "status IN ('open','resolved')")
    )

    create(
      constraint(:content_reports, :content_reports_resolution,
        check:
          "resolution IS NULL OR resolution IN ('message_deleted','removed_from_space','removed_from_install','dismissed')"
      )
    )
  end
end
