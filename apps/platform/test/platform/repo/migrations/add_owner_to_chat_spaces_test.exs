defmodule Platform.Repo.Migrations.AddOwnerToChatSpacesTest do
  @moduledoc """
  `20261205200000_add_owner_to_chat_spaces` run again after its index build
  was cut off.

  `CREATE INDEX CONCURRENTLY` cannot run inside the sandbox transaction, so
  each test gets its own schema with its own `chat_spaces` and its own
  `schema_migrations`, on real connections whose `search_path` is only that
  schema. The suite's own `chat_spaces` is read once, for its columns, and
  never written. The schema is dropped afterwards.

  The invalid index is a real one: a concurrent unique build that fails on
  duplicate rows leaves it behind with `indisvalid = false`.
  """
  use ExUnit.Case, async: false

  alias Platform.Repo

  @version 20_261_205_200_000
  @migration Platform.Repo.Migrations.AddOwnerToChatSpaces
  @migration_path Path.expand(
                    "../../../../priv/repo/migrations/" <>
                      "20261205200000_add_owner_to_chat_spaces.exs",
                    __DIR__
                  )

  @index "chat_spaces_owner_key_index"
  @create_index """
  CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS chat_spaces_owner_key_index
  ON chat_spaces (owner, owner_key)
  WHERE owner IS NOT NULL
  """

  # What the migration ran before it dropped an invalid index.
  @old_statements [
    "ALTER TABLE chat_spaces ADD COLUMN IF NOT EXISTS owner text",
    "ALTER TABLE chat_spaces ADD COLUMN IF NOT EXISTS owner_key text",
    @create_index
  ]

  setup_all do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(@migration_path)
    :ok
  end

  setup do
    schema = "owner_migration_#{System.unique_integer([:positive])}"

    # Registered before the schema exists, so a setup that fails half way
    # leaves nothing behind either.
    on_exit(fn ->
      {:ok, repo} = start_repo("public")
      Repo.put_dynamic_repo(repo)
      Repo.query!("DROP SCHEMA IF EXISTS #{schema} CASCADE")
      Supervisor.stop(repo)
    end)

    repo =
      start_supervised!(%{
        id: :scratch_repo,
        start: {__MODULE__, :start_repo, [schema]},
        type: :supervisor
      })

    Repo.put_dynamic_repo(repo)
    Repo.query!("CREATE SCHEMA #{schema}")
    # Everything below names its tables without a schema.
    assert %{rows: [[^schema]]} = Repo.query!("SELECT current_schema()")

    Repo.query!("CREATE TABLE chat_spaces (LIKE public.chat_spaces INCLUDING DEFAULTS)")
    Repo.query!("ALTER TABLE chat_spaces DROP COLUMN owner, DROP COLUMN owner_key")

    %{schema: schema}
  end

  @doc false
  def start_repo(schema) do
    Repo.start_link(
      name: nil,
      pool: DBConnection.ConnectionPool,
      pool_size: 2,
      parameters: [search_path: schema]
    )
  end

  test "a re-run replaces the invalid index a cut-off build left, which the old statements kept",
       %{schema: schema} do
    leave_invalid_index!()
    %{oid: invalid_oid, valid: false} = index(schema)

    Enum.each(@old_statements, &Repo.query!/1)
    assert %{oid: ^invalid_oid, valid: false} = index(schema)

    assert :ok = migrate()

    assert %{oid: oid, valid: true, unique: true, definition: definition} = index(schema)
    assert oid != invalid_oid

    assert definition ==
             "CREATE UNIQUE INDEX #{@index} ON #{schema}.chat_spaces " <>
               "USING btree (owner, owner_key) WHERE (owner IS NOT NULL)"

    # It does its work: one space per key, and spaces without an owner stay outside it.
    insert_space!("plugin:summaries", "doc-1")

    assert_raise Postgrex.Error, ~r/#{@index}/, fn ->
      insert_space!("plugin:summaries", "doc-1")
    end

    insert_space!(nil, nil)
    insert_space!(nil, nil)
  end

  test "a re-run keeps a valid index", %{schema: schema} do
    Enum.each(@old_statements, &Repo.query!/1)
    insert_space!("plugin:summaries", "doc-1")
    %{valid: true} = before = index(schema)

    assert :ok = migrate()

    assert index(schema) == before
  end

  test "on a table without the columns it builds the index, and a second run changes nothing",
       %{schema: schema} do
    assert index(schema) == nil

    assert :ok = migrate()
    %{valid: true, unique: true} = first = index(schema)
    insert_space!("plugin:summaries", "doc-1")

    assert :ok = migrate()

    assert index(schema) == first
    assert %{rows: [["doc-1"]]} = Repo.query!("SELECT owner_key FROM chat_spaces")
  end

  # The columns are there, the build failed, and the duplicates are gone again.
  defp leave_invalid_index! do
    @old_statements |> Enum.take(2) |> Enum.each(&Repo.query!/1)
    insert_space!("plugin:summaries", "doc-1")
    insert_space!("plugin:summaries", "doc-1")

    assert {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} =
             Repo.query(@create_index)

    Repo.query!("DELETE FROM chat_spaces")
  end

  # As at a start after a cut-off: the version is not recorded as done.
  defp migrate do
    Repo.query!("DROP TABLE IF EXISTS schema_migrations")
    Ecto.Migrator.up(Repo, @version, @migration, log: false)
  end

  defp insert_space!(owner, owner_key) do
    Repo.query!(
      """
      INSERT INTO chat_spaces (id, kind, owner, owner_key, inserted_at, updated_at)
      VALUES (gen_random_uuid(), 'background', $1, $2, now(), now())
      """,
      [owner, owner_key]
    )
  end

  defp index(schema) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT i.indexrelid, i.indisvalid, i.indisunique, pg_get_indexdef(i.indexrelid)
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relname = $1 AND n.nspname = $2
        """,
        [@index, schema]
      )

    case rows do
      [] ->
        nil

      [[oid, valid, unique, definition]] ->
        %{oid: oid, valid: valid, unique: unique, definition: definition}
    end
  end
end
