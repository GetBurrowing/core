defmodule Platform.Repo.Migrations.CreateCanvasResponses do
  @moduledoc """
  Task 01a2b8c9: `canvas_responses`, the reader input a `vote` canvas node
  collects (`Platform.Chat.CanvasResponses`). One row per vote or per piece of
  written feedback, attributed to the user who gave it.

    * `kind = 'vote'` rows are unique per `(canvas_id, proposal_key, user_id)`
      (a partial unique index) and are upserted, so a person holds exactly one
      current choice per proposal and changing it rewrites `choice`.
    * `kind = 'feedback'` rows are append-only.

  The document is never written by reader input, so votes cannot race a
  canvas revision. Deleting a canvas row or a user row removes their
  responses with them.
  """
  use Ecto.Migration

  # old-code-compatible: one new table that no earlier release reads or writes; its check constraints and partial unique index cover only its own rows.

  def up do
    create table(:canvas_responses, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(:canvas_id, references(:chat_canvases, type: :binary_id, on_delete: :delete_all),
        null: false
      )

      add(:user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false)
      add(:proposal_key, :string, null: false)
      add(:kind, :string, null: false)
      add(:choice, :string)
      add(:body, :text)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:canvas_responses, :canvas_responses_kind_valid,
        check:
          "(kind = 'vote' AND choice IS NOT NULL AND body IS NULL) OR " <>
            "(kind = 'feedback' AND body IS NOT NULL AND choice IS NULL)"
      )
    )

    create(
      unique_index(:canvas_responses, [:canvas_id, :proposal_key, :user_id],
        where: "kind = 'vote'",
        name: :canvas_responses_one_vote_per_user
      )
    )

    create(index(:canvas_responses, [:canvas_id, :proposal_key, :inserted_at]))
  end

  def down do
    drop(table(:canvas_responses))
  end
end
