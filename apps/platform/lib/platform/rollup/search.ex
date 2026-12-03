defmodule Platform.Rollup.Search do
  @moduledoc """
  Search across a headquarters install's rolled-up knowledge (ADR 0062,
  task 01a23287 stage 4): the curated entries (title and section bodies)
  and the raw channel messages locations pushed. Entirely local: a
  case-insensitive substring match in headquarters' own database, no
  curator call, so it answers while the curator is unreachable or the
  licence has lapsed.

  Every hit carries its `sources` (`[%{location_name, location_url,
  item_url}]`) and every answer carries the coverage line
  (`Platform.Rollup.Coverage`), so a partial picture is never read as a
  whole one.
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{Coverage, Entries, Entry, EntrySection, FeedItem}

  @default_limit 10
  @max_limit 50
  @snippet 280

  @type hit :: %{
          kind: String.t(),
          id: String.t(),
          title: String.t() | nil,
          snippet: String.t(),
          as_of: DateTime.t() | nil,
          sources: [Entries.source()]
        }

  @type result :: %{
          hits: [hit()],
          total: non_neg_integer(),
          coverage: Coverage.t(),
          coverage_line: String.t()
        }

  @doc """
  Search for `query` (a string, or `%{query: q, limit: n}` / keyword).
  Entries come first, newest first, then messages, newest first. `total`
  counts every match before the limit (default #{@default_limit}, at most
  #{@max_limit}).
  """
  @spec search(String.t() | map() | keyword()) :: result()
  def search(query) when is_binary(query), do: search(query: query)
  def search(%{} = args), do: search(Enum.to_list(args))

  def search(opts) when is_list(opts) do
    query = opts |> fetch(:query) |> to_string() |> String.trim()
    limit = opts |> fetch(:limit) |> clamp()
    coverage = Keyword.get_lazy(opts, :coverage, fn -> Coverage.compute() end)
    locations = Entries.locations()

    {entries, messages} =
      if query == "" do
        {[], []}
      else
        pattern = "%" <> escape(query) <> "%"
        {entry_matches(pattern), message_matches(pattern)}
      end

    entry_hits = entry_hits(entries, query, locations)
    message_hits = Enum.map(messages, &message_hit(&1, query, locations))

    %{
      hits: Enum.take(entry_hits ++ message_hits, limit),
      total: length(entries) + length(messages),
      coverage: coverage,
      coverage_line: Coverage.line(coverage)
    }
  end

  defp entry_matches(pattern) do
    from(e in Entry,
      as: :entry,
      where:
        ilike(e.title, ^pattern) or
          exists(
            from(s in EntrySection,
              where: s.entry_id == parent_as(:entry).id and ilike(s.body, ^pattern)
            )
          ),
      order_by: [desc: e.updated_at, asc: e.key]
    )
    |> Repo.all()
  end

  defp message_matches(pattern) do
    from(f in FeedItem,
      where: f.kind == "message" and ilike(f.body, ^pattern),
      order_by: [desc: f.updated_at, asc: f.id]
    )
    |> Repo.all()
  end

  defp entry_hits([], _query, _locations), do: []

  defp entry_hits(entries, query, locations) do
    sections = Entries.sections_by_entry(entries)

    Enum.map(entries, fn entry ->
      own = Map.get(sections, entry.id, [])
      body = own |> Enum.map(&(&1.body || "")) |> Enum.join("\n\n")

      %{
        kind: "entry",
        id: entry.id,
        title: entry.title,
        snippet: snippet(body, query),
        as_of: entry.updated_at,
        sources: Entries.sources(own, locations)
      }
    end)
  end

  defp message_hit(%FeedItem{} = f, query, locations) do
    live = Map.get(locations, String.downcase(f.child_install_id), %{})

    %{
      kind: "message",
      id: f.id,
      title: nil,
      snippet: snippet(f.body || "", query),
      as_of: f.updated_at,
      sources: [
        %{location_name: live["name"], location_url: live["base_url"], item_url: f.url}
      ]
    }
  end

  # The text around the first match, at most @snippet characters.
  defp snippet(text, query) do
    down = String.downcase(text)

    start =
      case :binary.match(down, String.downcase(query)) do
        {pos, _} -> max(pos - 80, 0)
        :nomatch -> 0
      end

    piece = binary_part(text, start, byte_size(text) - start)
    piece = if String.valid?(piece), do: piece, else: text
    cut = String.slice(piece, 0, @snippet)
    if String.length(piece) > @snippet, do: cut <> "…", else: cut
  end

  defp escape(query) do
    query
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp fetch(opts, key) do
    case List.keyfind(opts, key, 0) || List.keyfind(opts, Atom.to_string(key), 0) do
      {_, value} -> value
      nil -> nil
    end
  end

  defp clamp(n) when is_integer(n) and n > 0, do: min(n, @max_limit)

  defp clamp(n) when is_binary(n) do
    case Integer.parse(n) do
      {i, ""} -> clamp(i)
      _ -> @default_limit
    end
  end

  defp clamp(_), do: @default_limit
end
