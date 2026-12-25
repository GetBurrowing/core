defmodule Platform.Repo.Migrations.CreateDeletedAgents do
  @moduledoc """
  Task 01a29e24 stage 1: `deleted_agents`, one row per agent a person deleted
  (`Platform.AgentHost.DeletedAgents`). Only the agent's id and the time: no
  foreign key, because the row it names is gone, and no org or name.

  NO backfill: agents deleted before this table existed are not in it.
  """
  use Ecto.Migration

  # old-code-compatible: a new table that no earlier release reads or writes.

  def up do
    create table(:deleted_agents, primary_key: false) do
      add(:agent_id, :uuid, primary_key: true)
      add(:deleted_at, :utc_datetime_usec, null: false)
    end
  end

  def down do
    drop(table(:deleted_agents))
  end
end
