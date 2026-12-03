defmodule PlatformWeb.RollupLive do
  @moduledoc """
  Headquarters' franchise rollup (task 01a23287 stage 5, ADR 0062), painted
  to the visual direction canvas 01a2328b rev 1 (node `md`):

    * `:index` (`/rollup`): Locations with their states, the coverage line,
      search across the rolled-up knowledge, the entries list, and
      "Export knowledge base" (the screen's one primary action, admins
      only). When the licence has lapsed it says "Rollup updates stopped on
      <date>. Everything here stays readable and exportable."
    * `:entry` (`/rollup/entries/:id`): one rolled-up entry from
      headquarters' own `rollup_entries` (never written into the org wiki,
      so the Historian stays the sole page writer), with "From <Location>,
      ... · as of <date>" source links and the coverage line.
    * `:source` (`/rollup/sources/:item_id?from=<location install id>`):
      the item as headquarters received it, "From <Location> · as of
      <date>", and a secondary "Open at <Location>" link to the item at the
      location. If the raw item was purged after the retention window the
      page says so and keeps the outbound link. Never a dead page, never a
      bare 403.

  The routes exist only on a headquarters install (`RollupRoleGate`, plug
  and `on_mount`); members read (ModuleGate `:locations`, `memory.read`);
  the export is re-checked for root admin in its controller.

  Everything here reads headquarters' own database: no curator call, so the
  screens work lapsed and while the curator is unreachable.
  """

  use PlatformWeb, :live_view

  import Ecto.Query
  import PlatformWeb.Components.RollupComponents

  alias Platform.Repo
  alias Platform.Rollup.{Coverage, Entries, Entry, EntrySection, FeedItem, Intake, Search, Status}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Locations")
     |> assign(:now, DateTime.utc_now())
     |> assign(:admin?, Platform.Tenancy.root_admin?(socket.assigns[:current_user_record]))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, params) do
    query = params |> Map.get("q", "") |> to_string() |> String.trim()

    socket
    |> assign(:page_title, "Locations")
    |> assign(:query, query)
    |> assign(:results, search_results(query))
    |> assign_async(:overview, fn -> {:ok, %{overview: overview()}} end)
  end

  defp apply_action(socket, :entry, %{"id" => id}) do
    with {:ok, uuid} <- Platform.UUID.cast(id),
         %Entry{} = entry <- Repo.get(Entry, uuid) do
      sections = Map.get(Entries.sections_by_entry([entry]), entry.id, [])
      locations = Entries.locations()

      socket
      |> assign(:page_title, entry.title || "Entry")
      |> assign(:entry, entry)
      |> assign(:sections, sections)
      |> assign(:sources, entry_sources(sections, locations))
      |> assign(:coverage, Coverage.compute())
    else
      _ ->
        socket
        |> assign(:page_title, "Entry")
        |> assign(:entry, nil)
        |> assign(:sections, [])
        |> assign(:sources, [])
        |> assign(:coverage, nil)
    end
  end

  defp apply_action(socket, :source, %{"item_id" => item_id} = params) do
    from = params |> Map.get("from", "") |> to_string() |> String.downcase()
    locations = Entries.locations()
    location = Map.get(locations, from, %{})

    item =
      Repo.one(
        from(f in FeedItem,
          where: fragment("lower(?)", f.child_install_id) == ^from and f.item_id == ^item_id,
          limit: 1
        )
      )

    url = (item && item.url) || section_url(from, item_id)

    socket
    |> assign(:page_title, (item && item.title) || "Source")
    |> assign(:item, item)
    |> assign(:location_name, location["name"] || section_location_name(from) || "the location")
    |> assign(:outbound_url, url)
    |> assign(:retention_days, Intake.retention_days())
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, push_patch(socket, to: ~p"/rollup?#{[q: q]}")}
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  # ── Reads ─────────────────────────────────────────────────────────────

  defp overview do
    now = DateTime.utc_now()
    status = Status.locations(now: now)
    entries = Entries.list()
    sections = Entries.sections_by_entry(entries)
    locations = Entries.locations()

    %{
      status: status,
      now: now,
      entries:
        Enum.map(entries, fn e ->
          %{entry: e, sources: entry_sources(Map.get(sections, e.id, []), locations)}
        end)
    }
  end

  @doc false
  # One source link per location an entry drew on, in section order: the
  # location's name, and headquarters' source page for its first item (or,
  # with no item id, the item URL at the location).
  def entry_sources(sections, locations) do
    sections
    |> Enum.group_by(&String.downcase(&1.location_install_id || ""))
    |> Enum.sort_by(fn {_, [first | _]} -> first.position end)
    |> Enum.map(fn {loc, [first | _] = own} ->
      live = Map.get(locations, loc, %{})
      name = live["name"] || first.location_name || "A location"

      item_id =
        own |> Enum.flat_map(&(&1.source_item_ids || [])) |> Enum.find(&is_binary/1)

      href =
        cond do
          is_binary(item_id) -> ~p"/rollup/sources/#{item_id}?#{[from: loc]}"
          true -> first_url(own) || ~p"/rollup"
        end

      %{name: name, href: href}
    end)
  end

  defp first_url(sections) do
    Enum.find_value(sections, fn s ->
      Enum.find_value(s.sources || [], fn
        %{"url" => u} when is_binary(u) -> u
        _ -> nil
      end)
    end)
  end

  @doc false
  # The "Sources: ..." line of a search answer: one link per location, from
  # every hit, in hit order.
  def answer_sources(hits) do
    hits
    |> Enum.flat_map(fn hit ->
      Enum.map(hit.sources, fn s -> {s.location_name || "A location", hit} end)
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(fn {name, hit} -> %{name: name, href: hit_href(hit)} end)
  end

  @doc false
  def hit_href(%{kind: "entry", id: id}), do: ~p"/rollup/entries/#{id}"

  def hit_href(%{kind: "message", id: id}) do
    case Repo.get(FeedItem, id) do
      %FeedItem{item_id: item_id, child_install_id: child} ->
        ~p"/rollup/sources/#{item_id}?#{[from: String.downcase(child)]}"

      nil ->
        ~p"/rollup"
    end
  end

  defp search_results(""), do: nil
  defp search_results(query), do: Search.search(query: query, limit: 20)

  defp section_for(from, item_id) do
    Repo.one(
      from(s in EntrySection,
        where:
          fragment("lower(?)", s.location_install_id) == ^from and
            ^item_id in s.source_item_ids,
        limit: 1
      )
    )
  end

  defp section_url(from, item_id) do
    case section_for(from, item_id) do
      %EntrySection{sources: sources} ->
        Enum.find_value(sources || [], fn
          %{"item_id" => ^item_id, "url" => u} when is_binary(u) -> u
          _ -> nil
        end)

      nil ->
        nil
    end
  end

  defp section_location_name(from) do
    Repo.one(
      from(s in EntrySection,
        where: fragment("lower(?)", s.location_install_id) == ^from,
        select: s.location_name,
        limit: 1
      )
    )
  end
end
