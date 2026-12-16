defmodule Plugins.Sheets.Data do
  @moduledoc """
  Sheets and cells, kept in core's plugin record store
  (`Platform.Plugins.Store`), never in a SQL table of their own.

  Two collections:

    * `sheets` (version 2): one record per sheet, `{"name", "cols", "rows"}`.
      Version 1 bodies were `{"title"}`; the upgrade step 1 -> 2 turns one
      into `{"name" => title, "cols" => 8, "rows" => 20}`.
    * `cells` (version 1): one record per non-empty cell, id
      `<sheet id>:<address>`, body `{"sheet", "addr", "raw"}`.

  Every member sees every sheet: the store has no owner or space column.

  Every function here answers `{:error, :cant_load}` instead of raising when
  the store itself fails (the database is away, say), so the page can show
  its "Couldn't load" state.
  """

  alias Plugins.Sheets.{Formula, Naming}
  alias Platform.Plugins.Store

  @plugin "sheets"

  @sheet_schema %{
    "type" => "object",
    "required" => ["name", "cols", "rows"],
    "properties" => %{
      "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 120},
      "cols" => %{"type" => "integer", "minimum" => 1},
      "rows" => %{"type" => "integer", "minimum" => 1}
    }
  }

  @cell_schema %{
    "type" => "object",
    "required" => ["sheet", "addr", "raw"],
    "properties" => %{
      "sheet" => %{"type" => "string", "minLength" => 1},
      "addr" => %{"type" => "string", "pattern" => "^[A-H]([1-9]|1[0-9]|20)$"},
      "raw" => %{"type" => "string", "maxLength" => 1000}
    }
  }

  @doc "The longest raw cell text, in characters."
  def max_raw, do: 1000

  @doc "The collections the extension declares."
  def collections do
    [
      %{
        name: "sheets",
        version: 2,
        schema: @sheet_schema,
        upgrades: %{1 => &__MODULE__.upgrade_sheet_1_to_2/1}
      },
      %{name: "cells", version: 1, schema: @cell_schema, upgrades: %{}}
    ]
  end

  @doc """
  The `sheets` upgrade step 1 -> 2: `{"title"}` becomes
  `{"name", "cols" => 8, "rows" => 20}`. A version 1 body with no usable
  title raises, which rolls the whole collection back and switches the
  plugin off (the store's failure rule).
  """
  def upgrade_sheet_1_to_2(%{} = body) do
    title =
      case body do
        %{"title" => title} when is_binary(title) -> title
        %{"name" => name} when is_binary(name) -> name
        _ -> raise ArgumentError, "a version 1 sheet needs a \"title\""
      end

    name =
      case Naming.clean(title) do
        {:ok, name} -> name
        {:error, _} -> "Untitled"
      end

    %{"name" => name, "cols" => length(Formula.cols()), "rows" => Formula.rows()}
  end

  @doc """
  Every sheet, most recently edited first:
  `{:ok, [%{id, name, updated_at}]}`, where a sheet saved by a newer version
  of the plugin is `%{id, newer_version?: true}` (the store never decodes its
  body, so its name cannot be shown).
  """
  def list_sheets do
    guard(fn ->
      case Store.list(@plugin, "sheets", order_by: {:desc, :updated_at}) do
        {:ok, records} -> {:ok, Enum.map(records, &to_sheet/1)}
        {:error, _} -> {:error, :cant_load}
      end
    end)
  end

  @doc "Creates a sheet named after the ones that exist; `{:ok, sheet}`."
  def create_sheet do
    guard(fn ->
      with {:ok, sheets} <- list_sheets() do
        name = sheets |> Enum.map(&Map.get(&1, :name)) |> Naming.next_name()
        id = new_id()

        case Store.put(@plugin, "sheets", id, sheet_body(name)) do
          {:ok, record} -> {:ok, to_sheet(record)}
          {:error, _} -> {:error, :cant_load}
        end
      end
    end)
  end

  @doc """
  One sheet: `{:ok, sheet}`, `{:error, :newer_version}`, `{:error, :not_found}`
  or `{:error, :cant_load}`.
  """
  def get_sheet(id) when is_binary(id) do
    guard(fn ->
      case Store.get(@plugin, "sheets", id) do
        {:ok, record} -> {:ok, to_sheet(record)}
        {:error, {:newer_version, _}} -> {:error, :newer_version}
        {:error, :not_found} -> {:error, :not_found}
        {:error, _} -> {:error, :cant_load}
      end
    end)
  end

  def get_sheet(_), do: {:error, :not_found}

  @doc "Renames a sheet; the name must already be clean (`Naming.clean/1`)."
  def rename(id, name), do: write_sheet(id, name)

  @doc "Marks a sheet edited now (its record is rewritten, unchanged)."
  def touch(id) do
    with {:ok, sheet} <- get_sheet(id), do: write_sheet(id, sheet.name)
  end

  defp write_sheet(id, name) do
    guard(fn ->
      case Store.put(@plugin, "sheets", id, sheet_body(name)) do
        {:ok, record} -> {:ok, to_sheet(record)}
        {:error, {:newer_version, _}} -> {:error, :newer_version}
        {:error, _} -> {:error, :cant_load}
      end
    end)
  end

  @doc "Deletes a sheet and its cells."
  def delete_sheet(id) do
    guard(fn ->
      with {:ok, cells} <- cells(id) do
        for {addr, _raw} <- cells, do: Store.delete(@plugin, "cells", cell_id(id, addr))
        Store.delete(@plugin, "sheets", id)
        :ok
      end
    end)
  end

  @doc "A sheet's non-empty cells: `{:ok, %{address => raw}}`."
  def cells(id) do
    guard(fn ->
      case Store.list(@plugin, "cells", where: %{"sheet" => id}) do
        {:ok, records} ->
          {:ok,
           for(
             %{newer_version?: false, body: %{"addr" => addr, "raw" => raw}} <- records,
             Formula.valid_address?(addr),
             into: %{},
             do: {addr, raw}
           )}

        {:error, _} ->
          {:error, :cant_load}
      end
    end)
  end

  @doc """
  Writes one cell's raw text (empty text deletes the cell): `:ok`,
  `{:error, :invalid}` or `{:error, :cant_load}`.
  """
  def put_cell(id, addr, raw) when is_binary(id) and is_binary(addr) and is_binary(raw) do
    cond do
      not Formula.valid_address?(addr) or String.length(raw) > max_raw() ->
        {:error, :invalid}

      String.trim(raw) == "" ->
        guard(fn ->
          case Store.delete(@plugin, "cells", cell_id(id, addr)) do
            :ok -> :ok
            {:error, :not_found} -> :ok
            {:error, _} -> {:error, :cant_load}
          end
        end)

      true ->
        guard(fn ->
          case Store.put(@plugin, "cells", cell_id(id, addr), %{
                 "sheet" => id,
                 "addr" => addr,
                 "raw" => raw
               }) do
            {:ok, _} -> :ok
            {:error, _} -> {:error, :cant_load}
          end
        end)
    end
  end

  def put_cell(_id, _addr, _raw), do: {:error, :invalid}

  defp sheet_body(name),
    do: %{"name" => name, "cols" => length(Formula.cols()), "rows" => Formula.rows()}

  defp cell_id(sheet, addr), do: sheet <> ":" <> addr

  defp new_id do
    "s" <> (:crypto.strong_rand_bytes(8) |> Base.encode32(case: :lower, padding: false))
  end

  defp to_sheet(%{newer_version?: true, id: id}), do: %{id: id, newer_version?: true}

  defp to_sheet(%{id: id, body: body} = record) do
    %{
      id: id,
      name: body["name"] || "Untitled",
      updated_at: record[:updated_at],
      newer_version?: false
    }
  end

  # The store raises when the database itself fails; the page shows its
  # "Couldn't load" state instead of crashing.
  defp guard(fun) do
    fun.()
  rescue
    _ -> {:error, :cant_load}
  catch
    :exit, _ -> {:error, :cant_load}
  end
end
