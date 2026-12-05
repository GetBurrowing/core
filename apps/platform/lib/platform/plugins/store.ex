defmodule Platform.Plugins.Store do
  @moduledoc """
  The record store runtime plugins keep their data in (ADR 0065, section 7).

  A plugin declares its collections with the optional `collections/0`
  callback of `Platform.Extension`; each has a current `version`, an optional
  JSON Schema and upgrade steps (`upgrades[n]` turns a body at version `n`
  into one at `n + 1`). Records are rows of `plugin_records`, keyed by
  `(plugin, collection, record_id)`, with a JSON body (string keys) and the
  `schema_version` that wrote it.

  ## Versioning

    * **On load.** `upgrade_collections/2` runs when the loader switches a
      plugin on, after validation and before it is marked on. Each
      collection is upgraded in ONE transaction: every record below the
      current version is walked step by step and rewritten at the current
      version. A step that raises, throws or returns a non-map rolls the
      whole collection back (no record of it changes) and the loader
      switches the plugin off with `Data upgrade failed: <collection>
      version N -> N+1`. Each record carries its own version, so a rerun
      starts where each record is.
    * **On read.** A record below the current version (written by an older
      node since the load) is upgraded in a transaction of its own when it
      is read.
    * **Newer records are refused.** A record ABOVE the collection's version
      was written by a newer version of the plugin: `get/3` returns
      `{:error, {:newer_version, v}}`, `list/3` returns it as
      `%{id: id, schema_version: v, newer_version?: true}` with no body, and
      `put/4` over it is refused. It is never silently read.

  An upgrade does not touch `updated_at`: it is not an edit.

  The store is a convenience, not a security boundary: a runtime plugin runs
  with core's full authority (ADR 0065, "What a plugin can reach"), and
  every member sees every record a plugin stores.

  ## Core's own collection

  The reserved plugin name `_core` (no plugin can take it: plugin names start
  with a letter) holds `plugin_status`, where `Platform.Plugins.Registry`
  keeps each plugin's status across restarts.
  """

  import Ecto.Query

  alias Platform.Plugins.PluginRecord
  alias Platform.Plugins.Registry
  alias Platform.Repo

  @core "_core"
  @core_collections [%{name: "plugin_status", version: 1, schema: nil, upgrades: %{}}]

  @type plugin :: String.t()
  @type entry :: %{
          required(:id) => String.t(),
          required(:schema_version) => pos_integer(),
          required(:newer_version?) => boolean(),
          optional(:body) => map(),
          optional(:inserted_at) => DateTime.t(),
          optional(:updated_at) => DateTime.t()
        }
  @type error ::
          :unknown_plugin
          | :unknown_collection
          | :not_found
          | {:newer_version, pos_integer()}
          | {:invalid, [String.t()]}
          | {:invalid_collections, String.t()}
          | {:upgrade_failed, String.t()}

  @doc "The reserved plugin name core keeps its own records under."
  @spec core_plugin() :: String.t()
  def core_plugin, do: @core

  # ── Reads ────────────────────────────────────────────────────────────

  @doc """
  Reads one record. A record below the collection's version is upgraded
  first; one above it is refused with `{:error, {:newer_version, v}}`.
  """
  @spec get(plugin(), String.t(), String.t()) :: {:ok, entry()} | {:error, error()}
  def get(plugin, collection, id) when is_binary(id) do
    with {:ok, coll} <- collection(plugin, collection) do
      plugin
      |> base_query(collection, coll.version)
      |> where([r], r.record_id == ^id)
      |> Repo.one()
      |> case do
        nil -> {:error, :not_found}
        row -> present(plugin, coll, row)
      end
    end
  end

  @doc """
  Lists a collection's records.

  Options: `where: %{"field" => value}` (equality on top-level body keys,
  matched with jsonb containment), `limit: n`, and `order_by:` one of
  `:inserted_at`, `:updated_at`, `{:asc | :desc, :inserted_at | :updated_at}`
  (default `:inserted_at`, oldest first). Records above the collection's
  version are returned as `%{id, schema_version, newer_version?: true}` with
  no body.
  """
  @spec list(plugin(), String.t(), keyword()) :: {:ok, [entry()]} | {:error, error()}
  def list(plugin, collection, opts \\ []) do
    with {:ok, coll} <- collection(plugin, collection),
         {:ok, query} <- list_query(plugin, collection, coll.version, opts) do
      query
      |> Repo.all()
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        case present(plugin, coll, row) do
          {:ok, record} -> {:cont, {:ok, [record | acc]}}
          {:error, {:newer_version, v}} -> {:cont, {:ok, [newer(row.record_id, v) | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, records} -> {:ok, Enum.reverse(records)}
        error -> error
      end
    end
  end

  defp list_query(plugin, collection, version, opts) do
    query = base_query(plugin, collection, version)

    with {:ok, query} <- apply_where(query, Keyword.get(opts, :where)),
         {:ok, query} <- apply_order(query, Keyword.get(opts, :order_by, :inserted_at)) do
      apply_limit(query, Keyword.get(opts, :limit))
    end
  end

  defp apply_where(query, nil), do: {:ok, query}
  defp apply_where(query, where) when where == %{}, do: {:ok, query}

  defp apply_where(query, where) when is_map(where) do
    case json(where) do
      {:ok, where} -> {:ok, where(query, [r], fragment("? @> ?", r.body, type(^where, :map)))}
      {:error, _} -> {:error, {:invalid, ["where: is not JSON"]}}
    end
  end

  defp apply_where(_query, _where), do: {:error, {:invalid, ["where: must be a map"]}}

  defp apply_order(query, field) when field in [:inserted_at, :updated_at],
    do: apply_order(query, {:asc, field})

  defp apply_order(query, {dir, field})
       when dir in [:asc, :desc] and field in [:inserted_at, :updated_at],
       do: {:ok, order_by(query, [r], [{^dir, field(r, ^field)}, {^dir, r.record_id}])}

  defp apply_order(_query, other),
    do: {:error, {:invalid, ["order_by: #{inspect(other)} is not supported"]}}

  defp apply_limit(query, nil), do: {:ok, query}
  defp apply_limit(query, n) when is_integer(n) and n > 0, do: {:ok, limit(query, ^n)}

  defp apply_limit(_query, n),
    do: {:error, {:invalid, ["limit: #{inspect(n)} is not a positive integer"]}}

  # The body of a record above `version` is never decoded.
  defp base_query(plugin, collection, version) do
    from(r in PluginRecord,
      where: r.plugin == ^plugin and r.collection == ^collection,
      select: %{
        uuid: r.id,
        record_id: r.record_id,
        schema_version: r.schema_version,
        inserted_at: r.inserted_at,
        updated_at: r.updated_at,
        body:
          type(
            fragment("CASE WHEN ? > ? THEN NULL ELSE ? END", r.schema_version, ^version, r.body),
            :map
          )
      }
    )
  end

  defp present(plugin, coll, row) do
    cond do
      row.schema_version > coll.version -> {:error, {:newer_version, row.schema_version}}
      row.schema_version < coll.version -> upgrade_on_read(plugin, coll, row.uuid)
      true -> {:ok, to_record(row)}
    end
  end

  defp newer(id, v), do: %{id: id, schema_version: v, newer_version?: true}

  defp to_record(row) do
    %{
      id: row.record_id,
      body: row.body,
      schema_version: row.schema_version,
      inserted_at: row.inserted_at,
      updated_at: row.updated_at,
      newer_version?: false
    }
  end

  # ── Writes ───────────────────────────────────────────────────────────

  @doc """
  Writes one record at the collection's current version, replacing any
  record with the same id. The body must be JSON (it is stored with string
  keys) and satisfy the collection's schema, if it declares one. Writing
  over a record of a newer version is refused.
  """
  @spec put(plugin(), String.t(), String.t(), map()) :: {:ok, entry()} | {:error, error()}
  def put(plugin, collection, id, body) when is_binary(id) do
    with {:ok, coll} <- collection(plugin, collection),
         {:ok, body} <- json_body(body),
         :ok <- validate(coll, body) do
      Repo.transaction(fn ->
        existing =
          Repo.one(
            from(r in PluginRecord,
              where: r.plugin == ^plugin and r.collection == ^collection and r.record_id == ^id,
              select: %{uuid: r.id, schema_version: r.schema_version},
              lock: "FOR UPDATE"
            )
          )

        case existing do
          %{schema_version: v} when v > coll.version ->
            Repo.rollback({:newer_version, v})

          _ ->
            write(plugin, collection, id, body, coll.version)
        end
      end)
    end
  end

  defp write(plugin, collection, id, body, version) do
    now = DateTime.utc_now()

    record =
      Repo.insert!(
        %PluginRecord{
          plugin: plugin,
          collection: collection,
          record_id: id,
          body: body,
          schema_version: version
        },
        on_conflict: [set: [body: body, schema_version: version, updated_at: now]],
        conflict_target: [:plugin, :collection, :record_id],
        returning: true
      )

    %{
      id: record.record_id,
      body: record.body,
      schema_version: record.schema_version,
      inserted_at: record.inserted_at,
      updated_at: record.updated_at,
      newer_version?: false
    }
  end

  @doc "Deletes one record. Returns `:ok`, or `{:error, :not_found}`."
  @spec delete(plugin(), String.t(), String.t()) :: :ok | {:error, error()}
  def delete(plugin, collection, id) when is_binary(id) do
    with {:ok, _coll} <- collection(plugin, collection) do
      case Repo.delete_all(
             from(r in PluginRecord,
               where: r.plugin == ^plugin and r.collection == ^collection and r.record_id == ^id
             )
           ) do
        {0, _} -> {:error, :not_found}
        {_n, _} -> :ok
      end
    end
  end

  # ── Upgrades ─────────────────────────────────────────────────────────

  @doc """
  Upgrades every record of plugin `name`'s collections (declared by
  `module`) to the current versions, one transaction per collection.
  Returns `:ok`, or `{:error, reason, text}` for the first collection that
  failed; that collection's records are unchanged, and collections before it
  stay upgraded. Never raises.
  """
  @spec upgrade_collections(plugin(), module()) :: :ok | {:error, String.t(), String.t()}
  def upgrade_collections(name, module) when is_binary(name) and is_atom(module) do
    case module_collections(module) do
      {:ok, collections} ->
        Enum.reduce_while(collections, :ok, fn coll, :ok ->
          case upgrade_collection(name, coll) do
            :ok -> {:cont, :ok}
            {:error, _reason, _text} = error -> {:halt, error}
          end
        end)

      {:error, {:invalid_collections, text}} ->
        {:error, "Invalid collections", text}
    end
  end

  defp upgrade_collection(name, coll) do
    result =
      Repo.transaction(
        fn ->
          from(r in PluginRecord,
            where:
              r.plugin == ^name and r.collection == ^coll.name and
                r.schema_version < ^coll.version,
            order_by: r.id,
            select: %{uuid: r.id, body: r.body, schema_version: r.schema_version},
            lock: "FOR UPDATE"
          )
          |> Repo.all()
          |> Enum.each(fn row ->
            case walk(coll, row.body, row.schema_version) do
              {:ok, body} -> rewrite(row.uuid, body, coll.version)
              {:error, reason, text} -> Repo.rollback({reason, text})
            end
          end)
        end,
        timeout: :infinity
      )

    case result do
      {:ok, _} -> :ok
      {:error, {reason, text}} -> {:error, reason, text}
    end
  rescue
    error ->
      {:error, "Data upgrade failed: #{coll.name}",
       Exception.format(:error, error, __STACKTRACE__)}
  catch
    kind, reason -> {:error, "Data upgrade failed: #{coll.name}", Exception.format(kind, reason)}
  end

  defp upgrade_on_read(plugin, coll, uuid) do
    Repo.transaction(fn ->
      row =
        Repo.one(
          from(r in PluginRecord,
            where: r.id == ^uuid,
            select: %{
              uuid: r.id,
              record_id: r.record_id,
              body: r.body,
              schema_version: r.schema_version,
              inserted_at: r.inserted_at,
              updated_at: r.updated_at
            },
            lock: "FOR UPDATE"
          )
        )

      cond do
        is_nil(row) ->
          Repo.rollback(:not_found)

        row.schema_version > coll.version ->
          Repo.rollback({:newer_version, row.schema_version})

        row.schema_version == coll.version ->
          to_record(row)

        true ->
          case walk(coll, row.body, row.schema_version) do
            {:ok, body} ->
              rewrite(row.uuid, body, coll.version)
              to_record(%{row | body: body, schema_version: coll.version})

            {:error, reason, text} ->
              Repo.rollback({:upgrade_failed, reason <> "\n" <> text})
          end
      end
    end)
  rescue
    error ->
      {:error, {:upgrade_failed, "#{plugin}/#{coll.name}: " <> Exception.message(error)}}
  end

  defp rewrite(uuid, body, version) do
    from(r in PluginRecord, where: r.id == ^uuid)
    |> Repo.update_all(set: [body: body, schema_version: version])
  end

  # Walks `body` from version `from` up to the collection's version, one
  # step at a time. The result must satisfy the schema, if one is declared.
  defp walk(%{version: to} = coll, body, from) when from >= to do
    case validate(coll, body) do
      :ok ->
        {:ok, body}

      {:error, {:invalid, messages}} ->
        {:error, step_label(coll, to - 1),
         "the upgraded body does not satisfy the schema: " <> Enum.join(messages, "; ")}
    end
  end

  defp walk(coll, body, from) do
    label = step_label(coll, from)

    case Map.get(coll.upgrades, from) do
      nil ->
        {:error, label, "#{coll.name} has no upgrade step for version #{from}."}

      step ->
        case run_step(step, body) do
          {:ok, next} when is_map(next) ->
            case json(next) do
              {:ok, next} ->
                walk(coll, next, from + 1)

              {:error, text} ->
                {:error, label, "the step returned a body that is not JSON: " <> text}
            end

          {:ok, other} ->
            {:error, label, "the step returned #{inspect(other, limit: 20)}, not a map."}

          {:error, text} ->
            {:error, label, text}
        end
    end
  end

  defp run_step(step, body) do
    {:ok, step.(body)}
  rescue
    error -> {:error, Exception.format(:error, error, __STACKTRACE__)}
  catch
    kind, reason -> {:error, Exception.format(kind, reason)}
  end

  defp step_label(coll, from),
    do: "Data upgrade failed: #{coll.name} version #{from} -> #{from + 1}"

  # ── Collections ──────────────────────────────────────────────────────

  defp collection(plugin, name) when is_binary(plugin) and is_binary(name) do
    with {:ok, collections} <- plugin_collections(plugin) do
      case Enum.find(collections, &(&1.name == name)) do
        nil -> {:error, :unknown_collection}
        coll -> {:ok, coll}
      end
    end
  end

  defp collection(_plugin, _name), do: {:error, :unknown_collection}

  defp plugin_collections(@core), do: {:ok, @core_collections}

  defp plugin_collections(plugin) do
    case Registry.active_module(plugin) do
      nil -> {:error, :unknown_plugin}
      module -> module_collections(module)
    end
  end

  @doc false
  # The normalised collections `module` declares; `[]` without `collections/0`.
  def module_collections(module) do
    if function_exported?(module, :collections, 0) do
      module.collections() |> normalize_collections()
    else
      {:ok, []}
    end
  rescue
    error ->
      {:error, {:invalid_collections, Exception.format(:error, error, __STACKTRACE__)}}
  catch
    kind, reason -> {:error, {:invalid_collections, Exception.format(kind, reason)}}
  end

  defp normalize_collections(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case normalize_collection(entry) do
        {:ok, coll} -> {:cont, {:ok, [coll | acc]}}
        {:error, text} -> {:halt, {:error, {:invalid_collections, text}}}
      end
    end)
    |> case do
      {:ok, colls} ->
        colls = Enum.reverse(colls)
        names = Enum.map(colls, & &1.name)

        if length(Enum.uniq(names)) == length(names),
          do: {:ok, colls},
          else: {:error, {:invalid_collections, "collections/0 names a collection twice."}}

      error ->
        error
    end
  end

  defp normalize_collections(other),
    do: {:error, {:invalid_collections, "collections/0 returned #{inspect(other)}, not a list."}}

  defp normalize_collection(%{name: name, version: version} = entry)
       when is_binary(name) and name != "" and is_integer(version) and version > 0 do
    upgrades = Map.get(entry, :upgrades) || %{}
    schema = Map.get(entry, :schema)

    cond do
      not is_map(upgrades) or
          not Enum.all?(upgrades, fn {k, f} -> is_integer(k) and k > 0 and is_function(f, 1) end) ->
        {:error, "#{name}: upgrades must map a version to a 1-arity function."}

      not (is_nil(schema) or is_map(schema)) ->
        {:error, "#{name}: schema must be a map or nil."}

      true ->
        {:ok, %{name: name, version: version, schema: schema, upgrades: upgrades}}
    end
  end

  defp normalize_collection(other),
    do:
      {:error,
       "#{inspect(other, limit: 10)} is not %{name: String.t(), version: pos_integer(), ...}."}

  # ── JSON and schemas ─────────────────────────────────────────────────

  defp json_body(body) when is_map(body) do
    case json(body) do
      {:ok, body} -> {:ok, body}
      {:error, text} -> {:error, {:invalid, ["body is not JSON: " <> text]}}
    end
  end

  defp json_body(_body), do: {:error, {:invalid, ["body must be a map"]}}

  # Plain JSON with string keys, exactly as it will read back.
  defp json(term) do
    with {:ok, text} <- Jason.encode(term),
         {:ok, value} <- Jason.decode(text) do
      {:ok, value}
    else
      {:error, error} -> {:error, Exception.message(error)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp validate(%{schema: nil}, _body), do: :ok

  defp validate(%{schema: schema}, body) do
    with {:ok, schema} <- json(schema) do
      resolved = ExJsonSchema.Schema.resolve(schema)

      case ExJsonSchema.Validator.validate(resolved, body) do
        :ok -> :ok
        {:error, errors} -> {:error, {:invalid, Enum.map(errors, &format_schema_error/1)}}
      end
    else
      _ -> {:error, {:invalid, ["the collection's schema is not JSON"]}}
    end
  rescue
    error ->
      {:error, {:invalid, ["the collection's schema is invalid: " <> Exception.message(error)]}}
  end

  defp format_schema_error({message, "#"}), do: message
  defp format_schema_error({message, path}), do: "#{path}: #{message}"
  defp format_schema_error(other), do: inspect(other)
end
