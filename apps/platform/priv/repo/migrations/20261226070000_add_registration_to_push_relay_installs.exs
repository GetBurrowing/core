defmodule Platform.Repo.Migrations.AddRegistrationToPushRelayInstalls do
  @moduledoc """
  Task 01a2b0fc: an install that Burrow Cloud registers is known by the id Burrow
  Cloud gives it, and any registration can have a limit per minute of its own.

  Additive: both columns are NULL for the rows registered by hand, and the table is
  empty on every install that is no push relay.
  """
  use Ecto.Migration

  def change do
    alter table(:push_relay_installs) do
      add(:server_id, :string)
      add(:rate_per_minute, :integer)
    end

    # old-code-compatible: the column is new, code before it only ever writes NULL there,
    # and any number of NULLs fit in a unique index.
    create(unique_index(:push_relay_installs, [:server_id]))
  end
end
