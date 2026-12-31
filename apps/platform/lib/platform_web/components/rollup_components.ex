defmodule PlatformWeb.Components.RollupComponents do
  @moduledoc """
  The franchise rollup's shared pieces (task 01a23287 stage 5, ADR 0062),
  painted to the visual direction canvas 01a2328b rev 1 (node `md`):

    * `location_row/1`: one location on headquarters' Locations list, its
      name in `base-content` 600 and its status in words beside one mark
      (ⓘ `info` for a limit, ▲ `warning` for late, ✕ `error` for failing,
      the glyph only; the words stay `base-content`). The status wraps under
      the name on narrow widths and the name never truncates.
    * `source_links/1`: "From <Location A>, <Location C> · as of <date>",
      the location names as underlined `base-content` links in a list, each
      with the accessible name "From <Location>". No pill, no colour per
      location.
    * `coverage_line/1`: `Platform.Rollup.Coverage.lines/1` rendered
      verbatim, one line per kind; a counted line carries a "Show which"
      control that expands to the per-location sentences.
    * `mark/1`: a mark glyph in its token, hidden from assistive tech
      because the words beside it carry the meaning.

  Semantic daisyUI tokens only: `text-base-content`, `text-secondary`,
  `text-info`, `text-warning`, `text-error`. No hex.
  """

  use Phoenix.Component

  alias Platform.Rollup.{Coverage, Status}

  @tones %{limit: "text-info", paused: "text-info", late: "text-warning", failing: "text-error"}

  attr(:kind, :atom, required: true, doc: ":limit | :late | :failing | :paused")
  attr(:glyph, :string, default: nil)

  def mark(assigns) do
    assigns =
      assigns
      |> assign(:tone, [
        Map.get(@tones, assigns.kind, "text-info"),
        assigns.kind == :failing && "font-semibold"
      ])
      |> assign(:glyph, assigns.glyph || Map.get(Coverage.marks(), assigns.kind))

    # One line, so the glyph sits flush in its span: the words beside it are
    # asserted verbatim (`data-mark="failing">✕</span>`).
    ~H"""
    <span class={@tone} aria-hidden="true" data-mark={@kind}>{@glyph}</span>
    """
  end

  attr(:row, :map, required: true)
  attr(:now, :any, required: true)

  def location_row(assigns) do
    ~H"""
    <li
      class="flex flex-wrap items-baseline gap-x-3 gap-y-0.5 py-2"
      data-role="location-row"
      data-state={@row.state}
    >
      <span class="font-semibold text-base-content break-words">{@row.name}</span>
      <span class="text-sm text-base-content" data-role="location-status">
        <.location_status row={@row} now={@now} />
      </span>
    </li>
    """
  end

  defp location_status(%{row: %{state: :unlinked}} = assigns) do
    ~H"""
    <span class="text-secondary">
      Unlinked by {@row.unlinked_by || "an operator"} on {date(@row.unlinked_at)}
    </span>
    """
  end

  defp location_status(%{row: %{state: :failing}} = assigns) do
    ~H"""
    <.mark kind={:failing} /> updates failing since {Coverage.time(@row.since)}
    """
  end

  defp location_status(%{row: %{state: :late}} = assigns) do
    ~H"""
    <.mark kind={:late} /> {last_update(@row.last_update_at || @row.since, @now)}
    """
  end

  defp location_status(%{row: %{state: :limit}} = assigns) do
    ~H"""
    <span class="text-secondary">{last_update(@row.last_update_at, @now)} ·</span>
    <.mark kind={:limit} /> {limit_count(@row.limits)}
    """
  end

  defp location_status(assigns) do
    ~H"""
    <span class="text-secondary">
      {last_update(@row.last_update_at, @now)} · linked by {@row.linked_by || "an operator"} on {date(
        @row.linked_at
      )}
    </span>
    """
  end

  @doc "\"1 limit\" / \"2 limits\"."
  def limit_count(1), do: "1 limit"
  def limit_count(n), do: "#{n} limits"

  attr(:source, :map, required: true)

  # An address that is not one (`LinkTargets.web_href/1`) leaves the name.
  defp source_link(assigns) do
    assigns = assign(assigns, :href, Platform.Chat.LinkTargets.web_href(assigns.source.href))

    ~H"""
    <a
      :if={@href}
      href={@href}
      class="underline text-base-content"
      aria-label={"From #{@source.name}"}
      data-role="source-link"
      phx-no-format
    >{@source.name}</a><span :if={!@href} data-role="source-name">{@source.name}</span>
    """
  end

  attr(:sources, :list, required: true, doc: "[%{name, href}] one per location")
  attr(:as_of, :any, default: nil)
  attr(:prefix, :string, default: "From")

  def source_links(assigns) do
    ~H"""
    <div class="text-sm text-base-content" data-role="source-line">
      {@prefix}
      <ul class="inline" aria-label={"#{@prefix} locations"}>
        <li :for={{source, i} <- Enum.with_index(@sources)} class="inline">
          <.source_link source={source} />{if i < length(@sources) - 1, do: ","}
        </li>
      </ul>
      <span :if={@as_of} class="text-secondary">· as of {date(@as_of)}</span>
    </div>
    """
  end

  attr(:coverage, :any, required: true, doc: "a %Coverage{} or its lines")
  attr(:id, :string, required: true)

  def coverage_line(assigns) do
    lines =
      case assigns.coverage do
        %Coverage{} = c -> Coverage.lines(c)
        lines when is_list(lines) -> lines
      end

    assigns = assign(assigns, :lines, lines)

    ~H"""
    <div class="space-y-1 text-sm text-base-content" data-role="coverage-line" id={@id}>
      <div :for={line <- @lines} data-coverage-kind={line.kind}>
        <%= if line.show_which do %>
          <details class="inline">
            <summary class="inline cursor-pointer list-none">
              <.mark :if={line.mark} kind={line.kind} glyph={line.mark} />
              {line.text} <span class="font-semibold underline">Show which</span>
            </summary>
            <span :for={which <- line.which} class="block pl-5" data-role="coverage-which">
              {which}
            </span>
          </details>
        <% else %>
          <.mark :if={line.mark} kind={line.kind} glyph={line.mark} />
          {line.text}
        <% end %>
      </div>
    </div>
    """
  end

  @doc "\"Export knowledge base\", the headquarters screen's one primary action."
  def kb_export(assigns) do
    ~H"""
    <.export_button
      href="/rollup/export/knowledge-base"
      label="Export knowledge base"
      format="burrow-rollup-kb v1"
      id="kb-export"
    />
    """
  end

  @doc "\"Export what headquarters received\", the location screen's one primary action."
  def feed_export(assigns) do
    ~H"""
    <.export_button
      href="/admin/headquarters/export"
      label="Export what headquarters received"
      format="burrow-rollup-feed v1"
      id="feed-export"
    />
    """
  end

  attr(:href, :string, required: true)
  attr(:label, :string, required: true)
  attr(:format, :string, required: true)
  attr(:id, :string, required: true)

  defp export_button(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
      <a
        href={@href}
        class="btn btn-primary"
        download
        aria-describedby={@id <> "-format"}
        data-role="export"
      >
        {@label}
      </a>
      <span id={@id <> "-format"} class="text-sm text-secondary">
        in the documented {@format} format
      </span>
    </div>
    """
  end

  @doc "\"Dec 1, 2026\" (the coverage line's date format), or \"an unknown date\"."
  def date(%DateTime{} = dt), do: Coverage.date(dt)
  def date(_), do: "an unknown date"

  @doc "\"last update 2 h ago\", or \"no update yet\" when none arrived."
  def last_update(%DateTime{} = at, now), do: "last update " <> Status.ago(at, now)
  def last_update(_, _now), do: "no update yet"
end
