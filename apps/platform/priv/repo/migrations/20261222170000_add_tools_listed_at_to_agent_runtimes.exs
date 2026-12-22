defmodule Platform.Repo.Migrations.AddToolsListedAtToAgentRuntimes do
  @moduledoc """
  Task 01a29e5b: when the engine of a native agent last asked `/mcp` for its
  tools (`Platform.Federation.record_tools_listed/1`). NULL means never.
  """
  use Ecto.Migration

  # old-code-compatible: a nullable column that no earlier release reads or writes; adding it rewrites no rows.

  def up do
    alter table(:agent_runtimes) do
      add(:tools_listed_at, :utc_datetime_usec)
    end
  end

  def down do
    alter table(:agent_runtimes) do
      remove(:tools_listed_at)
    end
  end
end
