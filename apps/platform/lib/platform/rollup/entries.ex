defmodule Platform.Rollup.Entries do
  @moduledoc """
  Headquarters' rolled-up knowledge base (ADR 0062, task 01a23287 stage 4):
  `rollup_entries` and `rollup_entry_sections`.

  Core is a CLIENT of the curator. This module stores what the curator
  returns and removes what a location withdrew; it holds no merge, dedupe
  or grooming logic and no prompts. Which items belong together, and what
  an entry says, is the curator's answer (`curator_api` 1,
  `docs/federation/rollup-feed-v1.md` section 3).

  ## Writes

    * `apply_response/3` (from `Platform.Rollup.Curation`): each upsert
      replaces the entry with that key WHOLE (title, `curator_version`,
      sections); each listed delete removes the entry. A section that draws
      on an item headquarters held when the call was sent and no longer
      holds (a tombstone or a limit arrived during the call) is dropped, so
      a curator answer can never write withdrawn content back.
    * `remove_items/2` (from `Platform.Rollup.Intake`, in the batch's
      transaction): when a tombstone or a limit deletes feed items, every
      section that drew on any of them is deleted at once, and every entry
      left with no sections. No curator call is involved, so a limit takes
      effect at headquarters even while the curator is unreachable. The
      section's other source items, when headquarters still holds them, go
      back on the curation queue so the curator can restore what they said.

  Both run under one transaction-scoped advisory lock, so a removal and a
  curator answer never interleave.
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{Entry, EntrySection, FeedItem, Link}

  @lock_key 0x0152_A232_8700_0004

  @type location :: %{
          required(:install_id) => String.t(),
          required(:name) => String.t() | nil,
          required(:base_url) => String.t() | nil,
          optional(atom()) => term()
        }

  @type source :: %{
          location_name: String.t() | nil,
          location_url: String.t() | nil,
          item_url: String.t() | nil
        }

  # ── Locations ───────────────────────────────────────────────────────────

  @doc """
  The locations of the parent link answer, keyed by lower-cased install id.
  Empty unless this install is headquarters.
  """
  @spec locations() :: %{String.t() => map()}
  def locations do
    case Link.state() do
      {:parent, %{"children" => children}} when is_list(children) ->
        for %{"install_id" => id} = child <- children, is_binary(id), into: %{} do
          {String.downcase(id), child}
        end

      _ ->
        %{}
    end
  end

  # ── Reads ───────────────────────────────────────────────────────────────

  @doc "Every entry, newest first."
  @spec list() :: [Entry.t()]
  def list do
    Repo.all(from(e in Entry, order_by: [desc: e.updated_at, asc: e.key]))
  end

  @doc """
  One entry by id, or nil. The id may come straight from a URL path segment
  (`/rollup/entries/:id`): it is cast with `Platform.UUID.cast/1` first, so a
  malformed id is nil, never a raise.
  """
  @spec get_entry(term()) :: Entry.t() | nil
  def get_entry(id) do
    case Platform.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Entry, uuid)
      :error -> nil
    end
  end

  @doc """
  One feed item by its primary key, or nil. Callers pass the `id` of a
  `Platform.Rollup.Search.search/1` hit of kind message, which that query
  selects from `rollup_feed_items.id`; a purged item is nil.
  """
  @spec get_feed_item(String.t()) :: FeedItem.t() | nil
  def get_feed_item(id), do: Repo.get(FeedItem, id)

  @doc """
  The feed item `item_id` from the location `from` (a lower-cased install
  id), as headquarters received it. Nil when headquarters never held it or
  purged it after the retention window.
  """
  @spec get_feed_item(String.t(), String.t()) :: FeedItem.t() | nil
  def get_feed_item(from, item_id) do
    Repo.one(
      from(f in FeedItem,
        where: fragment("lower(?)", f.child_install_id) == ^from and f.item_id == ^item_id,
        limit: 1
      )
    )
  end

  @doc """
  A section that drew on item `item_id` from the location `from` (a
  lower-cased install id), or nil. Sections outlive a purged raw item, so
  this still finds the item's URL and location after the purge.
  """
  @spec section_for_item(String.t(), String.t()) :: EntrySection.t() | nil
  def section_for_item(from, item_id) do
    Repo.one(
      from(s in EntrySection,
        where:
          fragment("lower(?)", s.location_install_id) == ^from and
            ^item_id in s.source_item_ids,
        limit: 1
      )
    )
  end

  @doc "The location name a section recorded for the location `from` (lower-cased install id), or nil."
  @spec section_location_name(String.t()) :: String.t() | nil
  def section_location_name(from) do
    Repo.one(
      from(s in EntrySection,
        where: fragment("lower(?)", s.location_install_id) == ^from,
        select: s.location_name,
        limit: 1
      )
    )
  end

  @doc "The sections of `entries` (structs or ids), grouped by entry id, in position order."
  @spec sections_by_entry([Entry.t() | String.t()]) :: %{String.t() => [EntrySection.t()]}
  def sections_by_entry(entries) do
    ids = Enum.map(entries, fn %Entry{id: id} -> id end)

    from(s in EntrySection, where: s.entry_id in ^ids, order_by: [asc: s.position, asc: s.id])
    |> Repo.all()
    |> Enum.group_by(& &1.entry_id)
  end

  @doc """
  The sources of an entry's sections, one per item URL, in section order:
  `%{location_name, location_url, item_url}`. A section with no known URL
  still names its location (`item_url: nil`). The live link answer's name
  and URL win over the section's snapshot.
  """
  @spec sources([EntrySection.t()], %{String.t() => map()}) :: [source()]
  def sources(sections, locations \\ locations()) do
    sections
    |> Enum.flat_map(fn section ->
      live = Map.get(locations, downcase(section.location_install_id), %{})
      name = live["name"] || section.location_name
      url = live["base_url"] || section.location_url

      case for(%{"url" => u} <- section.sources || [], is_binary(u), do: u) do
        [] -> [%{location_name: name, location_url: url, item_url: nil}]
        urls -> Enum.map(urls, &%{location_name: name, location_url: url, item_url: &1})
      end
    end)
    |> Enum.uniq()
  end

  @doc "The context entries for a curate request: `curator_api` 1 shape."
  @spec context_entry(Entry.t(), [EntrySection.t()]) :: map()
  def context_entry(%Entry{} = entry, sections) do
    %{
      "key" => entry.key,
      "title" => entry.title,
      "sections" =>
        Enum.map(sections, fn s ->
          %{
            "source_item_ids" => s.source_item_ids || [],
            "location_install_id" => s.location_install_id,
            "body" => s.body
          }
        end)
    }
  end

  # ── Curator answers ─────────────────────────────────────────────────────

  @doc """
  Apply a validated curator response. `present` is the set of
  `{location_install_id, item_id}` pairs headquarters held when the request
  was sent; a section citing one of them that is gone now is dropped.
  Returns `%{upserts: n, deletes: n}`.
  """
  @spec apply_response(map(), MapSet.t(), DateTime.t()) :: %{
          upserts: non_neg_integer(),
          deletes: non_neg_integer()
        }
  def apply_response(%{"upserts" => upserts, "deletes" => deletes} = response, present, now) do
    version = response["curator_version"]

    {:ok, result} =
      Repo.transaction(fn ->
        lock!()
        withdrawn = withdrawn(present)
        locations = locations()

        written = Enum.count(upserts, &upsert!(&1, version, withdrawn, locations, now))
        {deleted, _} = delete_entries(deletes)
        orphans = delete_empty_entries()
        %{upserts: written, deletes: deleted + orphans}
      end)

    result
  end

  defp upsert!(
         %{"key" => key, "sections" => sections} = upsert,
         version,
         withdrawn,
         locations,
         now
       ) do
    previous = previous_sections(key)

    kept =
      Enum.reject(sections, fn s ->
        loc = downcase(s["location_install_id"])
        Enum.any?(List.wrap(s["source_item_ids"]), &MapSet.member?(withdrawn, {loc, &1}))
      end)

    if kept == [] do
      _ = delete_entries([key])
      false
    else
      entry =
        Repo.insert!(
          %Entry{key: key, title: upsert["title"], curator_version: version},
          on_conflict: [
            set: [title: upsert["title"], curator_version: version, updated_at: now]
          ],
          conflict_target: [:key],
          returning: true
        )

      Repo.delete_all(from(s in EntrySection, where: s.entry_id == ^entry.id))

      urls = item_urls(kept)

      rows =
        kept
        |> Enum.with_index()
        |> Enum.map(fn {s, position} ->
          loc = downcase(s["location_install_id"])
          ids = s["source_item_ids"] |> List.wrap() |> Enum.filter(&is_binary/1)
          live = Map.get(locations, loc, %{})
          prior = Map.get(previous, loc)

          %{
            id: Platform.Types.UUIDv7.generate(),
            entry_id: entry.id,
            position: position,
            location_install_id: loc,
            location_name: live["name"] || (prior && prior.location_name),
            location_url: live["base_url"] || (prior && prior.location_url),
            source_item_ids: ids,
            sources: Enum.map(ids, &source_row(&1, loc, urls, prior)),
            body: if(is_binary(s["body"]), do: s["body"]),
            inserted_at: now,
            updated_at: now
          }
        end)

      Repo.insert_all(EntrySection, rows)
      true
    end
  end

  defp upsert!(_malformed, _version, _withdrawn, _locations, _now), do: false

  defp source_row(item_id, loc, urls, prior) do
    url =
      Map.get(urls, {loc, item_id}) ||
        (prior &&
           Enum.find_value(prior.sources || [], fn
             %{"item_id" => ^item_id, "url" => u} -> u
             _ -> nil
           end))

    %{"item_id" => item_id, "url" => url}
  end

  defp previous_sections(key) do
    from(s in EntrySection,
      join: e in Entry,
      on: e.id == s.entry_id,
      where: e.key == ^key
    )
    |> Repo.all()
    |> Map.new(&{downcase(&1.location_install_id), &1})
  end

  defp item_urls(sections) do
    pairs =
      for s <- sections,
          id <- List.wrap(s["source_item_ids"]),
          is_binary(id),
          do: {downcase(s["location_install_id"]), id}

    ids = pairs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    from(f in FeedItem,
      where: f.item_id in ^ids,
      select: {f.child_install_id, f.item_id, f.url}
    )
    |> Repo.all()
    |> Map.new(fn {child, id, url} -> {{downcase(child), id}, url} end)
  end

  # The pairs held at send time that are gone now.
  defp withdrawn(present) do
    if MapSet.size(present) == 0 do
      MapSet.new()
    else
      ids = present |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

      held =
        from(f in FeedItem, where: f.item_id in ^ids, select: {f.child_install_id, f.item_id})
        |> Repo.all()
        |> MapSet.new(fn {child, id} -> {downcase(child), id} end)

      MapSet.difference(present, held)
    end
  end

  defp delete_entries([]), do: {0, nil}

  defp delete_entries(keys) do
    keys = Enum.filter(keys, &is_binary/1)
    ids = from(e in Entry, where: e.key in ^keys, select: e.id) |> Repo.all()
    Repo.delete_all(from(s in EntrySection, where: s.entry_id in ^ids))
    Repo.delete_all(from(e in Entry, where: e.id in ^ids))
  end

  defp delete_empty_entries do
    {count, _} =
      Repo.delete_all(
        from(e in Entry,
          as: :entry,
          where: not exists(from(s in EntrySection, where: s.entry_id == parent_as(:entry).id))
        )
      )

    count
  end

  # ── Removal without the curator ─────────────────────────────────────────

  @doc """
  A location withdrew `item_ids` (a tombstone or a limit deleted them from
  `rollup_feed_items`). Delete every section of that location that drew on
  any of them, then every entry left with no sections, and re-queue the
  removed sections' other items that headquarters still holds. Never calls
  the curator. Returns `%{sections: n, entries: n}`.

  Call inside the transaction that deleted the items.
  """
  @spec remove_items(String.t(), [String.t()]) :: %{
          sections: non_neg_integer(),
          entries: non_neg_integer()
        }
  def remove_items(_child_install_id, []), do: %{sections: 0, entries: 0}

  def remove_items(child_install_id, item_ids) when is_list(item_ids) do
    lock!()
    loc = downcase(child_install_id)

    hit =
      from(s in EntrySection,
        where:
          fragment("lower(?)", s.location_install_id) == ^loc and
            fragment("? && ?", s.source_item_ids, type(^item_ids, {:array, :string})),
        select: {s.id, s.source_item_ids}
      )
      |> Repo.all()

    case hit do
      [] ->
        %{sections: 0, entries: 0}

      rows ->
        section_ids = Enum.map(rows, &elem(&1, 0))
        others = rows |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq() |> Kernel.--(item_ids)

        {sections, _} = Repo.delete_all(from(s in EntrySection, where: s.id in ^section_ids))
        entries = delete_empty_entries()

        if others != [] do
          Repo.update_all(
            from(f in FeedItem,
              where: f.child_install_id == ^child_install_id and f.item_id in ^others
            ),
            set: [curated_at: nil]
          )
        end

        %{sections: sections, entries: entries}
    end
  end

  # ── Import (burrow-rollup-kb v1) ────────────────────────────────────────

  @doc false
  # `Platform.Rollup.KBExport.import_archive/1`: write one parsed entry.
  @spec import_entry!(map(), DateTime.t()) :: Entry.t()
  def import_entry!(%{key: key, title: title, curator_version: version, sections: sections}, now) do
    entry =
      Repo.insert!(%Entry{
        key: key,
        title: title,
        curator_version: version,
        inserted_at: now,
        updated_at: now
      })

    rows =
      sections
      |> Enum.with_index()
      |> Enum.map(fn {s, position} ->
        %{
          id: Platform.Types.UUIDv7.generate(),
          entry_id: entry.id,
          position: position,
          location_install_id: s.location_install_id,
          location_name: s.location_name,
          location_url: s.location_url,
          source_item_ids: [],
          sources: Enum.map(s.item_urls, &%{"item_id" => nil, "url" => &1}),
          body: s.body,
          inserted_at: now,
          updated_at: now
        }
      end)

    if rows != [], do: Repo.insert_all(EntrySection, rows)
    entry
  end

  defp lock!, do: Repo.query!("SELECT pg_advisory_xact_lock($1)", [@lock_key])

  defp downcase(nil), do: nil
  defp downcase(s) when is_binary(s), do: String.downcase(s)
end
