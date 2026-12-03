defmodule Platform.Repo.Migrations.AddUsersDeletedAt do
  @moduledoc """
  Self-service account deletion (task 01a1934d stage 2, App Store guideline
  5.1.1(v)). `deleted_at` is stamped by `Platform.Accounts.delete_own_account/2`
  when it scrubs and archives the row; a set value makes the row
  unrecoverable (`unarchive_user/1` and `relink_oidc_identity/2` refuse it).
  """
  use Ecto.Migration

  def change do
    alter table(:users) do
      add(:deleted_at, :utc_datetime_usec)
    end
  end
end
