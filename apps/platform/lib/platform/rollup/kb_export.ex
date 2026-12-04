defmodule Platform.Rollup.KBExport do
  @moduledoc """
  Export a headquarters install's rolled-up knowledge base as
  `burrow-rollup-kb` v1 (`docs/federation/rollup-feed-v1.md` section 2):
  a gzip-compressed tar of `burrow-rollup-kb/manifest.json` and one
  `burrow-rollup-kb/entries/<key>.md` per entry, Markdown with YAML
  frontmatter (`title`, `sources`, `as_of`, `curator_version`) and one
  `## <Location>` section per source location.

  Entirely local: it reads headquarters' own `rollup_entries` and calls
  nothing. It works whether the licence is current or lapsed, and on an
  install that holds entries but no link at all, because the knowledge
  base is the customer's (ADR 0062, decision 5).

  `import_archive/1` reads an archive back into `rollup_entries`, so an
  export can be checked by round trip and carried to another install.
  """

  alias Platform.Rollup.{Entries, Link}

  @root "burrow-rollup-kb"
  @format "burrow-rollup-kb"

  @doc "Write the archive to `path`. Returns `{:ok, path}` or `{:error, reason}`."
  @spec write(Path.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def write(path, opts \\ []) when is_binary(path) do
    files = files(opts)

    case :erl_tar.create(String.to_charlist(path), files, [:compressed]) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The archive's files as `[{charlist_name, binary}]`, in archive order:
  the manifest first, then entries by key.
  """
  @spec files(keyword()) :: [{charlist(), binary()}]
  def files(opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    locations = Entries.locations()
    entries = Entries.list() |> Enum.sort_by(& &1.key)
    sections = Entries.sections_by_entry(entries)

    {named, _used} =
      Enum.map_reduce(entries, MapSet.new(), fn entry, used ->
        name = unique_name(safe_key(entry.key), used)
        {{entry, name}, MapSet.put(used, name)}
      end)

    docs =
      Enum.map(named, fn {entry, name} ->
        own = Map.get(sections, entry.id, [])
        {name, entry, markdown(entry, own, locations)}
      end)

    manifest = manifest(docs, sections, locations, now)

    [{~c"#{@root}/manifest.json", manifest}] ++
      Enum.map(docs, fn {name, _entry, md} -> {~c"#{@root}/entries/#{name}.md", md} end)
  end

  # ── Manifest ────────────────────────────────────────────────────────────

  defp manifest(docs, sections, locations, now) do
    identity = install_identity()

    seen =
      sections
      |> Map.values()
      |> List.flatten()
      |> Enum.map(&location_of(&1, locations))
      |> Enum.uniq_by(& &1["install_id"])
      |> Enum.sort_by(&{&1["name"] || "", &1["install_id"] || ""})

    Jason.encode!(%{
      "format" => @format,
      "version" => 1,
      "generated_at" => DateTime.to_iso8601(now),
      "install_id" => identity.install_id,
      "install_name" => identity.install_name,
      "locations" => seen,
      "entries" =>
        Enum.map(docs, fn {name, entry, _md} ->
          %{
            "key" => name,
            "path" => "entries/#{name}.md",
            "title" => entry.title,
            "curator_version" => entry.curator_version
          }
        end)
    })
  end

  defp location_of(section, locations) do
    id = section.location_install_id
    live = Map.get(locations, id && String.downcase(id), %{})

    %{
      "install_id" => section.location_install_id,
      "name" => live["name"] || section.location_name,
      "base_url" => live["base_url"] || section.location_url
    }
  end

  defp install_identity do
    root = Platform.Tenancy.get_root_org()

    %{
      install_id: root && root.id,
      install_name: (root && root.name) || link_name()
    }
  end

  defp link_name do
    case Link.state() do
      {:parent, %{"counterpart_name" => name}} -> name
      _ -> nil
    end
  end

  # ── Entry files ─────────────────────────────────────────────────────────

  defp markdown(entry, sections, locations) do
    sources = Entries.sources(sections, locations)

    front =
      [
        "---",
        "title: " <> yaml(entry.title || entry.key),
        "sources:" <> if(sources == [], do: " []", else: "")
      ] ++
        Enum.flat_map(sources, fn s ->
          [
            "  - location_name: " <> yaml(s.location_name),
            "    location_url: " <> yaml(s.location_url),
            "    item_url: " <> yaml(s.item_url)
          ]
        end) ++
        [
          "as_of: " <> yaml(entry.updated_at && DateTime.to_iso8601(entry.updated_at)),
          "curator_version: " <> yaml(entry.curator_version),
          "---"
        ]

    body =
      Enum.map(sections, fn s ->
        name = location_of(s, locations)["name"] || "A location"
        "## " <> one_line(name) <> "\n\n" <> String.trim_trailing(s.body || "") <> "\n"
      end)

    Enum.join(front, "\n") <> "\n\n" <> Enum.join(body, "\n")
  end

  # A JSON string is a valid YAML double-quoted scalar; nil is YAML null.
  defp yaml(nil), do: "null"
  defp yaml(value) when is_binary(value), do: Jason.encode!(value)

  defp one_line(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  @doc "A key made safe as a file name (`[a-z0-9-]`, at most 80 characters)."
  @spec safe_key(String.t()) :: String.t()
  def safe_key(key) do
    key
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9-]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 80)
    |> case do
      "" -> "entry"
      safe -> safe
    end
  end

  defp unique_name(name, used) do
    if MapSet.member?(used, name) do
      Stream.iterate(2, &(&1 + 1))
      |> Enum.find_value(fn n ->
        candidate = "#{name}-#{n}"
        if MapSet.member?(used, candidate), do: nil, else: candidate
      end)
    else
      name
    end
  end

  # ── Import ──────────────────────────────────────────────────────────────

  @doc """
  Read a `burrow-rollup-kb` v1 archive into `rollup_entries`. Entries whose
  key already exists are skipped. Returns `{:ok, imported_count}` or
  `{:error, reason}`.

  A section's source item ids are not part of the format, so imported
  sections keep their item URLs but cite no item id; a later curator
  answer replaces them whole.
  """
  @spec import_archive(Path.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def import_archive(path) do
    with {:ok, files} <- :erl_tar.extract(String.to_charlist(path), [:memory, :compressed]),
         files = Map.new(files, fn {name, bin} -> {List.to_string(name), bin} end),
         {:ok, manifest} <- Jason.decode(Map.get(files, "#{@root}/manifest.json", "")),
         %{"format" => @format, "version" => 1, "entries" => listed} <- manifest do
      locations = manifest["locations"] || []
      existing = Entries.list() |> MapSet.new(& &1.key)
      now = DateTime.utc_now()

      imported =
        listed
        |> Enum.reject(&MapSet.member?(existing, &1["key"]))
        |> Enum.map(fn listing ->
          md = Map.fetch!(files, "#{@root}/" <> listing["path"])
          parse_entry(listing, md, locations)
        end)

      {:ok, _} =
        Platform.Repo.transaction(fn -> Enum.each(imported, &Entries.import_entry!(&1, now)) end)

      {:ok, length(imported)}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :not_a_kb_archive}
    end
  end

  @doc false
  # One `entries/<key>.md` back into the shape `Entries.import_entry!/2` writes.
  def parse_entry(listing, md, locations) do
    {front, body} = split_frontmatter(md)
    sources = List.wrap(front["sources"])

    names =
      sources
      |> Enum.map(& &1["location_name"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    bodies = split_sections(body, names)

    sections =
      Enum.map(bodies, fn {name, text} ->
        known = Enum.find(locations, &(&1["name"] == name)) || %{}
        mine = Enum.filter(sources, &(&1["location_name"] == name))

        %{
          location_install_id: known["install_id"],
          location_name: name,
          location_url: known["base_url"] || Enum.find_value(mine, & &1["location_url"]),
          item_urls: mine |> Enum.map(& &1["item_url"]) |> Enum.reject(&is_nil/1),
          body: text
        }
      end)

    %{
      key: listing["key"],
      title: front["title"] || listing["title"],
      curator_version: front["curator_version"] || listing["curator_version"],
      sections: sections
    }
  end

  defp split_frontmatter("---\n" <> rest) do
    case String.split(rest, "\n---\n", parts: 2) do
      [yaml, body] ->
        case YamlElixir.read_from_string(yaml) do
          {:ok, %{} = front} -> {front, body}
          _ -> {%{}, body}
        end

      _ ->
        {%{}, rest}
    end
  end

  defp split_frontmatter(md), do: {%{}, md}

  # Sections are `## <Location>` headings, in order; a body may itself hold
  # `##` lines, so only a heading naming a source location splits.
  defp split_sections(body, names) do
    body
    |> String.split("\n")
    |> Enum.reduce([], fn line, acc ->
      case heading(line, names) do
        {:ok, name} ->
          [{name, []} | acc]

        :no ->
          case acc do
            [{name, lines} | rest] -> [{name, [line | lines]} | rest]
            [] -> []
          end
      end
    end)
    |> Enum.reverse()
    |> Enum.map(fn {name, lines} ->
      {name, lines |> Enum.reverse() |> Enum.join("\n") |> String.trim()}
    end)
  end

  defp heading("## " <> name, names) do
    if name in names, do: {:ok, name}, else: :no
  end

  defp heading(_line, _names), do: :no
end
