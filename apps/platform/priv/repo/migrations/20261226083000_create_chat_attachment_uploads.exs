defmodule Platform.Repo.Migrations.CreateChatAttachmentUploads do
  use Ecto.Migration

  @moduledoc """
  Task 01a2a5fc stage 2: when an agent uploads bytes a space already has, it
  is given the earlier `chat_attachments` row and its own upload leaves no
  trace. One row here per attachment and agent holds the time of that agent's
  latest such upload (`Platform.Chat.agent_uploaded_attachment_since?/3`).

  Additive: a new table no earlier release reads or writes.
  """

  # old-code-compatible: one new table that no earlier release reads or writes.

  def change do
    create table(:chat_attachment_uploads, primary_key: false) do
      add(
        :attachment_id,
        references(:chat_attachments, type: :binary_id, on_delete: :delete_all),
        primary_key: true
      )

      add(:agent_id, references(:agents, type: :binary_id, on_delete: :delete_all),
        primary_key: true
      )

      add(:uploaded_at, :utc_datetime_usec, null: false)
    end
  end
end
