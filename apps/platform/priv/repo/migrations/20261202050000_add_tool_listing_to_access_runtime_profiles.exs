defmodule Platform.Repo.Migrations.AddToolListingToAccessRuntimeProfiles do
  use Ecto.Migration

  @moduledoc """
  Per-runtime tool listing setting (task 01a23500 stage 1): `full` lists the
  runtime's whole effective tool set, `compact` (applied in a later stage)
  lists only the code-mode entry points. Every existing row reads `full`, so
  no runtime's listing changes when this runs.
  """

  def change do
    alter table(:access_runtime_profiles) do
      add(:tool_listing, :string, null: false, default: "full")
    end
  end
end
