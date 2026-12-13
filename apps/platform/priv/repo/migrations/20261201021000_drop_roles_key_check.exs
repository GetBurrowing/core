defmodule Platform.Repo.Migrations.DropRolesKeyCheck do
  @moduledoc """
  Drop `roles_key_check` on every install (task 01a22de1 stage 4).

  The CHECK pinned the `roles.key` column to core's closed roster. A
  `Platform.Extension` may now contribute a role (`roles/0`), and its key
  would be rejected by the CHECK. The roster is enforced by
  `Platform.Roles.Role.changeset/2` instead, against `Role.valid_keys/0`:
  core's keys plus the keys of the extensions registered right now.

  Unconditional, so every install ends with the same schema whatever
  extensions it runs. `drop_if_exists`, so a database that never had the
  constraint migrates cleanly.

  `down/0` does not restore the CHECK: which roster to restore depends on the
  code being rolled back to, and a contributed role's row would make the
  restore fail. The previous release does not need the CHECK (see below).
  """

  use Ecto.Migration

  # old-code-compatible: old code validates role keys with Role.changeset's validate_inclusion; dropping the CHECK only widens what the DB accepts

  def up do
    drop_if_exists(constraint(:roles, :roles_key_check))
  end

  def down do
    # Deliberately a no-op; see the moduledoc.
    :ok
  end
end
