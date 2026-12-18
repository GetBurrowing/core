defmodule Platform.Repo.Migrations.AddToolCallIdToSharingFrictionEvents do
  @moduledoc """
  Task 01a287ba stage 1: a `tool_failure` friction event remembers the `dispatch_tool_calls` row of
  the call that failed (`tool_call_id`), so the threshold can leave out a
  failure the agent recovered from (`Platform.Sharing.Friction`). Only the id
  is stored: the ledger row holds no arguments or results, and its task is
  joined from it rather than copied here. Question events keep nil.
  """
  use Ecto.Migration

  # old-code-compatible: adds one nullable column and its index; earlier code neither reads nor writes it, and its inserts leave it nil.

  def up do
    alter table(:sharing_friction_events) do
      add(:tool_call_id, :binary_id)
    end

    create(index(:sharing_friction_events, [:tool_call_id]))
  end

  def down do
    drop(index(:sharing_friction_events, [:tool_call_id]))

    alter table(:sharing_friction_events) do
      remove(:tool_call_id)
    end
  end
end
