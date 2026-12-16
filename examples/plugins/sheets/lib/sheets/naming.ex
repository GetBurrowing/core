defmodule Plugins.Sheets.Naming do
  @moduledoc """
  Sheet names. A new sheet is `Sheet <n>`, where n is one more than the
  highest `Sheet <number>` among the sheets that exist now, or 1 if there is
  none. Duplicate names are allowed: the list's edited time tells them apart.
  A name is at most #{120} characters and never empty.
  """

  @max 120

  @doc "The longest name, in characters."
  def max_length, do: @max

  @doc """
  The name for a new sheet, given the names that exist: none gives
  `Sheet 1`; `Sheet 1` and `Sheet 3` give `Sheet 4`; `Budget` alone gives
  `Sheet 1`.
  """
  def next_name(names) when is_list(names) do
    highest =
      names
      |> Enum.flat_map(fn
        name when is_binary(name) ->
          case Regex.run(~r/\ASheet (\d{1,9})\z/, String.trim(name)) do
            [_, n] -> [String.to_integer(n)]
            nil -> []
          end

        _ ->
          []
      end)
      |> Enum.max(fn -> 0 end)

    "Sheet #{highest + 1}"
  end

  @doc """
  A name as typed, trimmed and cut to #{120} characters: `{:ok, name}`, or
  `{:error, "A sheet needs a name."}` when nothing is left.
  """
  def clean(name) when is_binary(name) do
    case name |> String.trim() |> String.slice(0, @max) |> String.trim() do
      "" -> {:error, "A sheet needs a name."}
      name -> {:ok, name}
    end
  end

  def clean(_), do: {:error, "A sheet needs a name."}
end
