defmodule Platform.Repo.Migrations.AddOrgIdToAgents do
  use Ecto.Migration

  @moduledoc """
  Gives each agent an explicit, nullable organisation (task 01a23366 stage 1).

  ADDITIVE ONLY: no backfill, no participant row is read or written. Every
  existing agent reads `org_id = nil`, which `Platform.Chat.AgentOrgRule`
  treats as legacy and admits everywhere, so no existing placement changes.
  Deleting an org nils the column rather than deleting the agent.
  """

  def change do
    alter table(:agents) do
      add(:org_id, references(:orgs, type: :binary_id, on_delete: :nilify_all))
    end

    create(index(:agents, [:org_id]))
  end
end
