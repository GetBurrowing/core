defmodule Platform.Repo.Migrations.AddDmKeyToChatSpaces do
  use Ecto.Migration

  @moduledoc """
  Task 01a2627c-5d0b-7000-8a4a-39fc0b6932f2 stage 2: one live DM per pair,
  enforced by the database.

  Adds the nullable text column `chat_spaces.dm_key`: the two parties of a
  direct message as `"<type>:<id>"` strings, sorted (byte order) and joined by
  `,`. Agent ids are always the resolved `agents.id`, never a slug. A self-DM
  keeps both entries.

  Then a keeper backfill (`backfill_sql/0`). For every live, unkeyed
  `kind = 'dm'`, `is_direct` space with exactly two user/agent participant
  rows, the pair key is computed in SQL and stamped on ONE space per key: the
  one with the latest message, then the latest `inserted_at`, then the
  highest id (the keeper order of `Platform.Chat.DuplicateGroups`). A key a
  live row already carries is skipped, so a re-run updates nothing. Losing
  duplicates keep NULL and stay outside the index: no row is deleted and no
  message moves, so this cannot fail on a database that already holds
  duplicate DMs. Spaces without exactly two participant rows also stay NULL
  and are still found by the participant-join lookup.

  Finally the partial unique index `chat_spaces_dm_key_index` on
  `(dm_key) WHERE dm_key IS NOT NULL AND archived_at IS NULL`. Archiving a DM
  frees its key, matching the `is_nil(archived_at)` lookup. `CONCURRENTLY`
  because `chat_spaces` is a hot table, so the DDL transaction and the
  migration lock are off; an INVALID index left by a failed earlier
  concurrent build is dropped first, a valid one is kept (`IF NOT EXISTS`).
  `up/0` only.
  """

  # old-code-compatible: additive only (a nullable column, a backfill of that column, and a partial index on it); the previous release has no schema field for dm_key, never selects it and keeps inserting NULL, outside the index.
  @disable_ddl_transaction true
  @disable_migration_lock true

  @backfill_sql """
  WITH pairs AS (
    SELECT s.id AS space_id,
           s.inserted_at AS space_inserted_at,
           string_agg(p.participant_type || ':' || p.participant_id::text, ','
                      ORDER BY (p.participant_type || ':' || p.participant_id::text) COLLATE "C")
             AS pair_key
    FROM chat_spaces s
    JOIN chat_participants p
      ON p.space_id = s.id AND p.participant_type IN ('user', 'agent')
    WHERE s.kind = 'dm'
      AND s.is_direct = true
      AND s.archived_at IS NULL
      AND s.dm_key IS NULL
    GROUP BY s.id, s.inserted_at
    HAVING count(*) = 2
  ),
  ranked AS (
    SELECT pairs.space_id,
           pairs.pair_key,
           row_number() OVER (
             PARTITION BY pairs.pair_key
             ORDER BY (SELECT max(m.inserted_at) FROM chat_messages m
                       WHERE m.space_id = pairs.space_id) DESC NULLS LAST,
                      pairs.space_inserted_at DESC,
                      pairs.space_id DESC
           ) AS keeper_rank
    FROM pairs
  )
  UPDATE chat_spaces s
  SET dm_key = ranked.pair_key
  FROM ranked
  WHERE s.id = ranked.space_id
    AND ranked.keeper_rank = 1
    AND NOT EXISTS (
      SELECT 1 FROM chat_spaces held
      WHERE held.dm_key = ranked.pair_key AND held.archived_at IS NULL
    )
  """

  @doc "The keeper backfill run by `up/0`; public so its test runs the shipped SQL."
  def backfill_sql, do: @backfill_sql

  def up do
    execute("ALTER TABLE chat_spaces ADD COLUMN IF NOT EXISTS dm_key text")

    execute(@backfill_sql)

    execute("""
    DO $$
    BEGIN
      IF EXISTS (
        SELECT 1
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relname = 'chat_spaces_dm_key_index'
          AND n.nspname = current_schema()
          AND NOT i.indisvalid
      ) THEN
        DROP INDEX chat_spaces_dm_key_index;
      END IF;
    END
    $$
    """)

    execute("""
    CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS chat_spaces_dm_key_index
    ON chat_spaces (dm_key)
    WHERE dm_key IS NOT NULL AND archived_at IS NULL
    """)
  end
end
