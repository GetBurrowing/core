defmodule Platform.Regression.InstallIdentityShapeDiagnostic do
  @moduledoc false

  @max_hits 8
  @radius 64

  # The callback is explicit so the clean path can be tested without running it.
  def when_hits(_html, [], _formatter), do: ""

  def when_hits(html, hits, formatter) do
    try do
      formatter.(html, hits)
    rescue
      _ -> "diagnostic unavailable"
    catch
      _, _ -> "diagnostic unavailable"
    end
  end

  def describe(html, hits) do
    {selected, rest} = Enum.split(hits, @max_hits)
    shapes = Enum.map(selected, &shape(html, &1))
    Enum.join(shapes ++ if(rest == [], do: [], else: ["+more"]), "; ")
  end

  @doc """
  Where each hit sits in an HTML page, without its bytes: `tag@attr` for a
  hit inside an attribute value (`meta@content`, `div@data-phx-session`,
  `div@id`), `tag@name` for one inside a tag or attribute name, and `text`
  for one outside any tag. A label that is not a plain short name, or that
  the scanner itself would flag, is reported as `unnamed`.
  """
  def context(html, hits) do
    {selected, rest} = Enum.split(hits, @max_hits)
    labels = Enum.map(selected, &locate(html, &1))
    Enum.join(labels ++ if(rest == [], do: [], else: ["+more"]), "; ")
  end

  @doc """
  The matched bytes of each hit and the alphanumeric run around them. This
  DISCLOSES the hit, so it is for a private rig only: a caller prints it
  only on an explicit opt-in, never by default, because a denied term in a
  public CI log is the leak the guard exists to catch.
  """
  def disclose(html, hits) do
    {selected, rest} = Enum.split(hits, @max_hits)
    shown = Enum.map(selected, &disclose_one(html, &1))
    Enum.join(shown ++ if(rest == [], do: [], else: ["+more"]), "; ")
  end

  defp disclose_one(html, {start, len})
       when is_binary(html) and is_integer(start) and is_integer(len) and start >= 0 and len > 0 and
              start + len <= byte_size(html) do
    {left, _} = boundary(html, start - 1, -1, @radius)
    {right, _} = boundary(html, start + len, 1, @radius)
    "bytes=#{binary_part(html, start, len)} run=#{binary_part(html, left, right - left)}"
  end

  defp disclose_one(_, _), do: "unknown"

  defp locate(html, {start, len})
       when is_binary(html) and is_integer(start) and is_integer(len) and start >= 0 and len > 0 and
              start + len <= byte_size(html) do
    prefix = binary_part(html, 0, start)
    open = last_index(prefix, "<")
    close = last_index(prefix, ">")

    if open > close do
      tag_body = binary_part(prefix, open + 1, start - open - 1)
      in_tag(tag_body)
    else
      "text"
    end
  end

  defp locate(_, _), do: "unknown"

  # `tag_body` is everything between the tag's `<` and the hit.
  defp in_tag(tag_body) do
    tag = name(Regex.run(~r/\A[^\s>\/]*/, tag_body) |> hd())
    quotes = length(:binary.matches(tag_body, "\""))

    attr =
      if rem(quotes, 2) == 1 do
        case Regex.run(~r/([^\s"'=<>\/]+)="[^"]*\z/, tag_body) do
          [_, attr] -> name(attr)
          _ -> "unnamed"
        end
      else
        "name"
      end

    tag <> "@" <> attr
  end

  defp name(candidate) do
    down = String.downcase(candidate, :ascii)

    if down =~ ~r/\A[a-z][a-z0-9-]{0,39}\z/ and
         Platform.Regression.InstallIdentityScanner.hits(down) == [],
       do: down,
       else: "unnamed"
  end

  defp last_index(bin, pattern) do
    case :binary.matches(bin, pattern) do
      [] -> -1
      matches -> matches |> List.last() |> elem(0)
    end
  end

  defp shape(html, {start, len})
       when is_binary(html) and is_integer(start) and is_integer(len) and start >= 0 and len > 0 and
              len <= @radius and start + len <= byte_size(html) do
    last = start + len - 1

    if Enum.all?(start..last, &alnum?(:binary.at(html, &1))) do
      {left, left_limited} = boundary(html, start - 1, -1, @radius)
      {right, right_limited} = boundary(html, start + len, 1, @radius)
      whole = left == start and right == start + len
      kind = if whole, do: "whole", else: "interior"

      if left_limited or right_limited do
        "#{kind} len=>bound chars=unknown"
      else
        run = binary_part(html, left, right - left)
        "#{kind} len=#{bucket(byte_size(run))} chars=#{composition(run)}"
      end
    else
      unknown()
    end
  end

  defp shape(_, _), do: unknown()
  defp unknown, do: "unknown len=unknown chars=unknown"

  # Return the exclusive right edge or inclusive left edge without reading
  # beyond @radius bytes in either direction.
  defp boundary(html, index, direction, left) do
    cond do
      index < 0 ->
        {0, false}

      index >= byte_size(html) ->
        {byte_size(html), false}

      not alnum?(:binary.at(html, index)) ->
        {if(direction == -1, do: index + 1, else: index), false}

      left == 0 ->
        {if(direction == -1, do: index + 1, else: index), true}

      true ->
        boundary(html, index + direction, direction, left - 1)
    end
  end

  defp alnum?(c), do: c in ?a..?z or c in ?A..?Z or c in ?0..?9
  defp bucket(n) when n <= 3, do: "3"
  defp bucket(n) when n <= 8, do: "8"
  defp bucket(n) when n <= 16, do: "16"
  defp bucket(n) when n <= 32, do: "32"
  defp bucket(_), do: ">32"

  defp composition(run) do
    bytes = :binary.bin_to_list(run)
    lower = Enum.any?(bytes, &(&1 in ?a..?z))
    upper = Enum.any?(bytes, &(&1 in ?A..?Z))
    digits = Enum.any?(bytes, &(&1 in ?0..?9))

    case {lower, upper, digits} do
      {true, true, true} -> "mixed_digits"
      {true, true, false} -> "mixed"
      {true, false, true} -> "lower_digits"
      {false, true, true} -> "upper_digits"
      {true, false, false} -> "lower"
      {false, true, false} -> "upper"
      {false, false, true} -> "digits"
    end
  end
end
