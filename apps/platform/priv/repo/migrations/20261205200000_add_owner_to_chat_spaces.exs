defmodule Platform.Repo.Migrations.AddOwnerToChatSpaces do
  use Ecto.Migration

  @moduledoc """
  Task 01a246e2 stage 1: background spaces owned by a runtime plugin.

  Adds two nullable text columns to `chat_spaces`:

    * `owner` — who minted the space. `plugin:<folder name>` for a runtime
      plugin; text rather than a plugin foreign key so a later non-plugin
      owner fits without another column.
    * `owner_key` — the owner's own key for the space (one space per item),
      so `Platform.Plugins.Spaces.get_or_create/3` is a lookup, not a scan.

  and a partial unique index on `(owner, owner_key) WHERE owner IS NOT NULL`.
  The index is what makes get-or-create single-row under concurrency (an
  `INSERT ... ON CONFLICT DO NOTHING` against it) and is also the index the
  keyset listing walks.

  Additive only: no existing column is dropped, renamed or retyped, and every
  existing row keeps NULL in both columns, outside the partial index.

  `CONCURRENTLY` because `chat_spaces` is a hot table on a live install;
  that needs the DDL transaction and the migration lock off, so the index is
  built in its own `execute/1`. A concurrent build that fails or is cut off
  leaves an INVALID index behind, which `IF NOT EXISTS` alone would keep, so
  an invalid one is dropped first; a valid one is kept. That makes a re-run
  safe. `up/0` only, per the stage plan.
  """

  # old-code-compatible: additive only (execute/1 adds two nullable columns and a partial index); the previous release has no schema field for them, never selects them and keeps inserting NULL, outside the index.
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute("ALTER TABLE chat_spaces ADD COLUMN IF NOT EXISTS owner text")
    execute("ALTER TABLE chat_spaces ADD COLUMN IF NOT EXISTS owner_key text")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (
        SELECT 1
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relname = 'chat_spaces_owner_key_index'
          AND n.nspname = current_schema()
          AND NOT i.indisvalid
      ) THEN
        DROP INDEX chat_spaces_owner_key_index;
      END IF;
    END
    $$
    """)

    execute("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS chat_spaces_owner_key_index
    ON chat_spaces (owner, owner_key)
    WHERE owner IS NOT NULL
    """)
  end
end
