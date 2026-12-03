defmodule Platform.Repo.Migrations.CreateUserBlocks do
  @moduledoc """
  Per-person blocks (task 01a1934d stage 3, App Store guideline 1.2). One row
  per blocker and target, where the target is a user (a block: their messages
  are hidden and their DMs and pushes stop for the blocker) or an agent (a
  mute for the blocker alone). `Platform.Chat.Moderation` is the only writer.
  """
  use Ecto.Migration

  # old-code-compatible: a new table that no earlier release reads or writes; its unique indexes and checks cover only its own rows.

  def change do
    create table(:user_blocks, primary_key: false) do
      add(:id, :binary_id, primary_key: true)

      add(:blocker_user_id, references(:users, type: :binary_id, on_delete: :delete_all),
        null: false
      )

      add(:blocked_user_id, references(:users, type: :binary_id, on_delete: :delete_all))
      add(:blocked_agent_id, references(:agents, type: :binary_id, on_delete: :delete_all))

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(
      unique_index(:user_blocks, [:blocker_user_id, :blocked_user_id],
        where: "blocked_user_id IS NOT NULL",
        name: :user_blocks_blocker_user_unique
      )
    )

    create(
      unique_index(:user_blocks, [:blocker_user_id, :blocked_agent_id],
        where: "blocked_agent_id IS NOT NULL",
        name: :user_blocks_blocker_agent_unique
      )
    )

    create(index(:user_blocks, [:blocked_user_id]))

    create(
      constraint(:user_blocks, :user_blocks_one_target,
        check: "num_nonnulls(blocked_user_id, blocked_agent_id) = 1"
      )
    )

    create(
      constraint(:user_blocks, :user_blocks_not_self,
        check: "blocked_user_id IS NULL OR blocked_user_id <> blocker_user_id"
      )
    )
  end
end
