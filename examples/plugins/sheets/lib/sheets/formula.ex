defmodule Plugins.Sheets.Formula do
  @moduledoc """
  Cell values and the one formula, `=SUM(<range>)`, evaluated on the server.

  The grid is fixed at columns A to H and rows 1 to 20. A cell's raw text is
  one of:

    * empty;
    * a number: `1200`, `-4.5`, or with comma thousands separators,
      `1,200` (groups of exactly three digits);
    * a formula: anything starting with `=`;
    * text: anything else.

  `=SUM(B2:B6)` (or a single cell, `=SUM(B2)`) adds the numbers in its
  range, including the results of other SUM cells. Text and empty cells in
  the range are SKIPPED. A formula that cannot compute shows `Error` with
  one of these reasons:

    * `Range B2:Z99 is outside the sheet (A1 to H20).`
    * `B7 can't include itself.` (also when two formulas include each other)
    * `This formula isn't complete.`
    * `Only SUM works in this version.`
    * `C1 can't be computed.` when a cell in the range is itself an Error.

  Numbers are `Decimal`s, so `0.1 + 0.2` is `0.3`.
  """

  @cols ~w(A B C D E F G H)
  @rows 20

  @plain ~r/\A[+-]?\d+(\.\d+)?\z/
  @grouped ~r/\A[+-]?\d{1,3}(,\d{3})+(\.\d+)?\z/
  @address ~r/\A([A-H])([1-9]|1[0-9]|20)\z/

  @type result ::
          :empty
          | {:number, Decimal.t()}
          | {:text, String.t()}
          | {:sum, Decimal.t(), String.t()}
          | {:error, String.t(), String.t() | nil}

  @doc "The column letters, A to H."
  def cols, do: @cols

  @doc "The number of rows, 20."
  def rows, do: @rows

  @doc "Every cell address, row by row: A1, B1, ..., H20."
  def addresses, do: for(r <- 1..@rows, c <- @cols, do: c <> Integer.to_string(r))

  @doc "Whether `address` names a cell of the sheet (upper case, A1 to H20)."
  def valid_address?(address) when is_binary(address), do: Regex.match?(@address, address)
  def valid_address?(_), do: false

  @doc """
  Parses a number as typed: `{:ok, decimal}` or `:error`. Comma thousands
  separators are accepted only in groups of three (`1,200`, `12,345.5`).
  """
  def parse_number(raw) when is_binary(raw) do
    text = String.trim(raw)

    if Regex.match?(@plain, text) or Regex.match?(@grouped, text) do
      text
      |> String.replace(",", "")
      |> String.trim_leading("+")
      |> Decimal.parse()
      |> case do
        {decimal, ""} -> {:ok, decimal}
        _ -> :error
      end
    else
      :error
    end
  end

  def parse_number(_), do: :error

  @doc """
  Classifies one cell's raw text: `:empty`, `{:number, d}`, `{:text, s}`,
  `{:sum, {col, row}, {col, row}}` (columns as 0-based indexes, corners
  ordered) or `{:invalid, reason}` for a formula that cannot compute.
  """
  def parse(nil), do: :empty

  def parse(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" -> :empty
      String.starts_with?(trimmed, "=") -> parse_formula(String.trim_leading(trimmed, "="))
      true -> parse_value(trimmed)
    end
  end

  defp parse_value(text) do
    case parse_number(text) do
      {:ok, decimal} -> {:number, decimal}
      :error -> {:text, text}
    end
  end

  defp parse_formula(body) do
    body = String.trim(body)

    case Regex.run(~r/\A([A-Za-z][A-Za-z0-9_.]*)\s*\((.*)\z/s, body) do
      [_, name, args] ->
        if String.upcase(name) == "SUM", do: parse_args(args), else: {:invalid, :unsupported}

      nil ->
        upper = String.upcase(body)

        if upper == "" or String.starts_with?("SUM", upper) or String.starts_with?(upper, "SUM"),
          do: {:invalid, :incomplete},
          else: {:invalid, :unsupported}
    end
  end

  defp parse_args(args) do
    args = String.trim(args)

    with true <- String.ends_with?(args, ")"),
         inner = args |> String.trim_trailing(")") |> String.trim(),
         [_ | _] = parts <-
           Regex.run(~r/\A([A-Za-z]+)(\d+)\s*(?::\s*([A-Za-z]+)(\d+))?\z/, inner) do
      {from, to} =
        case parts do
          [_, c1, r1] -> {{c1, r1}, {c1, r1}}
          [_, c1, r1, c2, r2] -> {{c1, r1}, {c2, r2}}
        end

      range(from, to)
    else
      _ -> {:invalid, :incomplete}
    end
  end

  defp range({c1, r1}, {c2, r2}) do
    {c1, c2} = {String.upcase(c1), String.upcase(c2)}
    {r1, r2} = {String.to_integer(r1), String.to_integer(r2)}
    text = range_text_raw({c1, r1}, {c2, r2})

    with {:ok, i1} <- col_index(c1),
         {:ok, i2} <- col_index(c2),
         true <- r1 in 1..@rows and r2 in 1..@rows do
      {:sum, {min(i1, i2), min(r1, r2)}, {max(i1, i2), max(r1, r2)}}
    else
      _ -> {:invalid, {:out_of_range, text}}
    end
  end

  defp col_index(letters) do
    case Enum.find_index(@cols, &(&1 == letters)) do
      nil -> :error
      index -> {:ok, index}
    end
  end

  defp range_text_raw({c, r}, {c, r}), do: c <> Integer.to_string(r)

  defp range_text_raw({c1, r1}, {c2, r2}),
    do: c1 <> Integer.to_string(r1) <> ":" <> c2 <> Integer.to_string(r2)

  @doc "The text of an ordered range: `B2:B6`, or `B2` for one cell."
  def range_text({c1, r1}, {c2, r2}),
    do: range_text_raw({Enum.at(@cols, c1), r1}, {Enum.at(@cols, c2), r2})

  @doc "Every address inside an ordered range, row by row."
  def range_addresses({c1, r1}, {c2, r2}),
    do: for(r <- r1..r2, c <- c1..c2, do: Enum.at(@cols, c) <> Integer.to_string(r))

  @doc "The reason text for an `{:invalid, reason}` parse."
  def reason(:unsupported), do: "Only SUM works in this version."
  def reason(:incomplete), do: "This formula isn't complete."

  def reason({:out_of_range, text}),
    do: "Range #{text} is outside the sheet (A1 to H20)."

  @doc """
  Evaluates every cell of `cells` (`%{address => raw}`), returning
  `%{address => result}` for every address of the sheet.
  """
  @spec evaluate(%{String.t() => String.t()}) :: %{String.t() => result()}
  def evaluate(cells) when is_map(cells) do
    Enum.reduce(addresses(), %{}, fn address, memo ->
      {_result, memo} = eval(address, cells, memo, MapSet.new())
      memo
    end)
  end

  defp eval(address, cells, memo, visiting) do
    case Map.fetch(memo, address) do
      {:ok, result} ->
        {result, memo}

      :error ->
        {result, memo} = compute(address, Map.get(cells, address), cells, memo, visiting)
        {result, Map.put(memo, address, result)}
    end
  end

  defp compute(address, raw, cells, memo, visiting) do
    case parse(raw) do
      :empty ->
        {:empty, memo}

      {:number, decimal} ->
        {{:number, decimal}, memo}

      {:text, text} ->
        {{:text, text}, memo}

      {:invalid, reason} ->
        {{:error, reason(reason), nil}, memo}

      {:sum, from, to} ->
        members = range_addresses(from, to)
        text = range_text(from, to)

        if address in members do
          {{:error, "#{address} can't include itself.", text}, memo}
        else
          sum(address, members, text, cells, memo, MapSet.put(visiting, address))
        end
    end
  end

  defp sum(address, members, text, cells, memo, visiting) do
    Enum.reduce_while(members, {{:ok, Decimal.new(0)}, memo}, fn member, {{:ok, acc}, memo} ->
      if MapSet.member?(visiting, member) do
        {:halt, {{:error, "#{address} can't include itself.", text}, memo}}
      else
        case eval(member, cells, memo, visiting) do
          {{:number, d}, memo} ->
            {:cont, {{:ok, Decimal.add(acc, d)}, memo}}

          {{:sum, d, _}, memo} ->
            {:cont, {{:ok, Decimal.add(acc, d)}, memo}}

          {{:error, _, _}, memo} ->
            {:halt, {{:error, "#{member} can't be computed.", text}, memo}}

          {_text_or_empty, memo} ->
            {:cont, {{:ok, acc}, memo}}
        end
      end
    end)
    |> case do
      {{:ok, total}, memo} -> {{:sum, total, text}, memo}
      {error, memo} -> {error, memo}
    end
  end

  @doc "A number as plain digits for the browser to format: `1325`, `-4.5`."
  def plain(%Decimal{} = d) do
    d |> Decimal.normalize() |> Decimal.to_string(:normal)
  end

  @doc "A number with comma thousands separators: `1,325`, `-12,345.5`."
  def grouped(%Decimal{} = d) do
    {sign, digits} =
      case plain(d) do
        "-" <> rest -> {"-", rest}
        rest -> {"", rest}
      end

    {int, frac} =
      case String.split(digits, ".", parts: 2) do
        [int, frac] -> {int, "." <> frac}
        [int] -> {int, ""}
      end

    grouped_int =
      int
      |> String.reverse()
      |> String.graphemes()
      |> Enum.chunk_every(3)
      |> Enum.map_join(",", &Enum.join/1)
      |> String.reverse()

    sign <> grouped_int <> frac
  end

  @doc "What a cell shows (before the browser applies the viewer's separators)."
  def display(:empty), do: ""
  def display({:number, d}), do: grouped(d)
  def display({:text, text}), do: text
  def display({:sum, d, _}), do: grouped(d)
  def display({:error, _, _}), do: "Error"

  @doc """
  The accessible name of a cell: its address and value, and for a formula
  what it adds up: `B7, sum of B2 to B6, 1,325`.
  """
  def describe(address, :empty), do: "#{address}, blank"
  def describe(address, {:number, d}), do: "#{address}, #{grouped(d)}"
  def describe(address, {:text, text}), do: "#{address}, #{text}"

  def describe(address, {:sum, d, range}),
    do: "#{address}, sum of #{spoken(range)}, #{grouped(d)}"

  def describe(address, {:error, reason, _}), do: "#{address}, error: #{reason}"

  defp spoken(range), do: String.replace(range, ":", " to ")
end
