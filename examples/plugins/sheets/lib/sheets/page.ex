defmodule Plugins.Sheets.Page do
  @moduledoc """
  The Sheets page at `/m/sheets`: the list of sheets, and one sheet's grid.

  The server owns the values: it stores each cell, evaluates every formula
  (`Plugins.Sheets.Formula`) and renders every cell with its shown value,
  raw text and accessible name, so the grid reads correctly even when the
  plugin's script fails to load (it is then read-only). `assets/plugin.js`
  (hook `Grid`) owns selection, editing, the formula bar, the save status
  and the live wire, and sends each committed edit as a `commit` event.

  Opening a sheet keeps its id in the URL (`?sheet=<id>`, set by the hook),
  so a reload comes back to it.

  Every cell renders `tabindex="-1"`: a LiveView patch resets the
  attributes the script set, and a focused cell whose tabindex was REMOVED
  would lose focus; at `-1` it stays focusable and the script moves the one
  `tabindex="0"` back on its next paint.
  """
  use Phoenix.LiveView

  alias Plugins.Sheets.{Data, Formula, Naming}

  @impl true
  def mount(_params, %{"user_id" => user_id} = session, socket) do
    socket =
      assign(socket,
        view: :list,
        sheets: [],
        list_state: :ok,
        sheet: nil,
        cells: %{},
        results: %{},
        renaming: false,
        name_error: nil
      )

    # The session carries only the user id: re-read the user.
    case Platform.Accounts.get_user(user_id) do
      nil ->
        {:ok, assign(socket, list_state: :error)}

      _user ->
        case get_in(session, ["query", "sheet"]) do
          id when is_binary(id) and byte_size(id) <= 64 -> {:ok, open(socket, id)}
          _ -> {:ok, load_list(socket)}
        end
    end
  end

  def mount(_params, _session, socket),
    do: {:ok, assign(socket, view: :list, sheets: [], list_state: :error)}

  # ── List ─────────────────────────────────────────────────────────────

  defp load_list(socket) do
    unsubscribe(socket)

    case Data.list_sheets() do
      {:ok, sheets} ->
        assign(socket, view: :list, sheets: sheets, list_state: :ok, sheet: nil)

      {:error, _} ->
        assign(socket, view: :list, sheets: [], list_state: :error, sheet: nil)
    end
  end

  defp open(socket, id) do
    unsubscribe(socket)

    case Data.get_sheet(id) do
      {:ok, sheet} ->
        case Data.cells(id) do
          {:ok, cells} ->
            if connected?(socket),
              do: Phoenix.PubSub.subscribe(Platform.PubSub, topic(id))

            assign(socket,
              view: :sheet,
              sheet: sheet,
              cells: cells,
              results: Formula.evaluate(cells),
              renaming: false,
              name_error: nil
            )

          {:error, _} ->
            assign(socket, view: :list, sheets: [], list_state: :error, sheet: nil)
        end

      {:error, :newer_version} ->
        assign(socket, view: :newer, sheet: %{id: id})

      {:error, :not_found} ->
        socket |> load_list()

      {:error, _} ->
        assign(socket, view: :list, sheets: [], list_state: :error, sheet: nil)
    end
  end

  defp topic(id), do: "plugin:sheets:" <> id

  defp unsubscribe(%{assigns: %{sheet: %{id: id}}}),
    do: Phoenix.PubSub.unsubscribe(Platform.PubSub, topic(id))

  defp unsubscribe(_socket), do: :ok

  # ── Events ───────────────────────────────────────────────────────────

  @impl true
  def handle_event("new", _params, socket) do
    case Data.create_sheet() do
      {:ok, sheet} -> {:noreply, open(socket, sheet.id)}
      {:error, _} -> {:noreply, assign(socket, view: :list, sheets: [], list_state: :error)}
    end
  end

  def handle_event("open", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, open(socket, id)}

  def handle_event("back", _params, socket), do: {:noreply, load_list(socket)}

  def handle_event("rename_start", _params, %{assigns: %{view: :sheet}} = socket),
    do: {:noreply, assign(socket, renaming: true, name_error: nil)}

  def handle_event("rename_cancel", _params, socket),
    do: {:noreply, assign(socket, renaming: false)}

  def handle_event("rename", params, %{assigns: %{view: :sheet, sheet: sheet}} = socket) do
    typed = params["name"] || params["value"] || ""

    case Naming.clean(typed) do
      {:error, message} ->
        {:noreply, assign(socket, renaming: false, name_error: message)}

      {:ok, name} when name == sheet.name ->
        {:noreply, assign(socket, renaming: false, name_error: nil)}

      {:ok, name} ->
        case Data.rename(sheet.id, name) do
          {:ok, sheet} ->
            {:noreply, assign(socket, sheet: sheet, renaming: false, name_error: nil)}

          {:error, _} ->
            {:noreply, assign(socket, renaming: false, name_error: "The name wasn't saved.")}
        end
    end
  end

  def handle_event("delete", _params, %{assigns: %{sheet: %{id: id}}} = socket) do
    _ = Data.delete_sheet(id)
    {:noreply, load_list(socket)}
  end

  def handle_event("commit", %{"addr" => addr, "raw" => raw}, socket)
      when is_binary(addr) and is_binary(raw) do
    case socket.assigns do
      %{view: :sheet, sheet: %{id: id}, results: before} ->
        case Data.put_cell(id, addr, raw) do
          :ok ->
            _ = Data.touch(id)
            cells = put_raw(socket.assigns.cells, addr, raw)
            results = Formula.evaluate(cells)
            Phoenix.PubSub.broadcast_from(Platform.PubSub, self(), topic(id), :sheets_changed)
            changed = changed_totals(before, results)

            {:reply,
             %{ok: true, changed: Enum.map(changed, & &1.addr), announce: announce(changed)},
             assign(socket, cells: cells, results: results)}

          {:error, _} ->
            {:reply, %{ok: false}, socket}
        end

      _ ->
        {:reply, %{ok: false}, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp put_raw(cells, addr, raw) do
    if String.trim(raw) == "", do: Map.delete(cells, addr), else: Map.put(cells, addr, raw)
  end

  # The formula cells whose total changed to a new number (an Error gets no
  # wash and no announcement).
  defp changed_totals(before, results) do
    for addr <- Formula.addresses(),
        {:sum, total, _} <- [results[addr]],
        not match?({:sum, ^total, _}, before[addr]),
        do: %{addr: addr, total: total}
  end

  defp announce([]), do: nil

  defp announce(changed),
    do: Enum.map_join(changed, ". ", &"#{&1.addr} total is now #{Formula.grouped(&1.total)}")

  @impl true
  def handle_info(:sheets_changed, %{assigns: %{view: :sheet, sheet: %{id: id}}} = socket) do
    case Data.cells(id) do
      {:ok, cells} -> {:noreply, assign(socket, cells: cells, results: Formula.evaluate(cells))}
      {:error, _} -> {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # ── Render ───────────────────────────────────────────────────────────

  @impl true
  def render(%{view: :list} = assigns) do
    ~H"""
    <div id="sheets-list" class="sh-page" data-view="list">
      <header class="sh-head">
        <h1 class="sh-title">Sheets</h1>
        <button :if={@list_state == :ok} type="button" class="sh-button" phx-click="new">
          New sheet
        </button>
      </header>

      <p :if={@list_state == :error} class="sh-fault" role="alert">
        <.cross /> Couldn't load sheets. Reload to try again.
      </p>

      <div :if={@list_state == :ok and @sheets == []} class="sh-none">
        <p>No sheets yet.</p>
      </div>

      <ul :if={@list_state == :ok and @sheets != []} class="sh-rows">
        <li :for={sheet <- @sheets}>
          <button
            :if={!sheet.newer_version?}
            type="button"
            class="sh-row"
            phx-click="open"
            phx-value-id={sheet.id}
          >
            <span class="sh-row-name">{sheet.name}</span>
            <span class="sh-row-time">
              <span class="sh-wide">edited </span>{relative(sheet.updated_at)}
            </span>
          </button>
          <button
            :if={sheet.newer_version?}
            type="button"
            class="sh-row sh-row-newer"
            phx-click="open"
            phx-value-id={sheet.id}
          >
            <span class="sh-row-name">Name unavailable</span>
            <span class="sh-row-note">
              Saved by a newer version of Sheets. It can't be opened here.
            </span>
          </button>
        </li>
      </ul>
    </div>
    """
  end

  def render(%{view: :newer} = assigns) do
    ~H"""
    <div id="sheets-newer" class="sh-page" data-view="newer">
      <header class="sh-head">
        <button type="button" class="sh-back" phx-click="back">
          <.arrow /> Sheets
        </button>
      </header>
      <p class="sh-newer-line">Saved by a newer version of Sheets. It can't be opened here.</p>
    </div>
    """
  end

  def render(%{view: :sheet} = assigns) do
    assigns =
      assign(assigns,
        cols: Formula.cols(),
        row_numbers: Enum.to_list(1..Formula.rows())
      )

    ~H"""
    <div
      id="sheets-grid"
      class="sh-page sh-sheet"
      data-view="sheet"
      data-sheet={@sheet.id}
      phx-hook="PluginHook"
      data-plugin="sheets"
      data-hook="Grid"
    >
      <header class="sh-head">
        <button type="button" class="sh-back" phx-click="back" aria-label="Back to Sheets">
          <.arrow /><span class="sh-wide">Sheets</span>
        </button>
        <form :if={@renaming} class="sh-rename" phx-submit="rename">
          <input
            id="sh-rename-input"
            name="name"
            value={@sheet.name}
            maxlength="120"
            class="sh-rename-input"
            aria-label="Sheet name"
            phx-blur="rename"
            phx-keydown="rename_cancel"
            phx-key="Escape"
            phx-mounted={Phoenix.LiveView.JS.focus()}
            autocomplete="off"
          />
        </form>
        <button
          :if={!@renaming}
          type="button"
          class="sh-name"
          phx-click="rename_start"
          title="Rename"
        >
          <span class="sh-name-text">{@sheet.name}</span>
        </button>
        <div id="sh-status" class="sh-status" phx-update="ignore"></div>
      </header>
      <p :if={@name_error} class="sh-name-error" role="alert">{@name_error}</p>

      <div id="sh-fbar" class="sh-fbar" phx-update="ignore">
        <span class="sh-fbar-addr" data-role="addr"></span>
        <span class="sh-fbar-raw" data-role="raw"></span>
        <span class="sh-fbar-reason" data-role="reason"></span>
      </div>
      <div id="sh-failline" class="sh-failline" phx-update="ignore">
        <.cross /> Not saved <span aria-hidden="true">·</span>
        <button type="button" class="sh-link" data-role="retry">Retry</button>
      </div>
      <p class="sh-noscript">Editing is unavailable: this page's script didn't load.</p>

      <div class="sh-scroll" data-role="scroll">
        <table
          class="sh-grid"
          role="grid"
          aria-label={"Sheet " <> @sheet.name}
          aria-rowcount={length(@row_numbers) + 1}
          aria-colcount={length(@cols) + 1}
        >
          <thead>
            <tr role="row">
              <th class="sh-corner" role="columnheader" aria-label="Rows"></th>
              <th :for={c <- @cols} class="sh-colhead" role="columnheader" scope="col">{c}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={r <- @row_numbers} role="row">
              <th class="sh-rowhead" role="rowheader" scope="row">{r}</th>
              <.cell
                :for={c <- @cols}
                addr={c <> Integer.to_string(r)}
                raw={Map.get(@cells, c <> Integer.to_string(r), "")}
                result={Map.get(@results, c <> Integer.to_string(r), :empty)}
              />
            </tr>
          </tbody>
        </table>
        <div id="sh-editor-box" phx-update="ignore">
          <input
            id="sh-editor"
            class="sh-editor"
            type="text"
            maxlength="1000"
            autocomplete="off"
            spellcheck="false"
            aria-label="Edit cell"
            hidden
          />
        </div>
      </div>
      <div id="sh-live" class="sh-sr" aria-live="polite" phx-update="ignore"></div>
      <footer class="sh-foot">
        <button
          type="button"
          class="sh-link sh-delete"
          phx-click="delete"
          data-confirm="Delete this sheet?"
        >
          Delete sheet
        </button>
      </footer>
    </div>
    """
  end

  defp cell(assigns) do
    {kind, value, range, reason} =
      case assigns.result do
        :empty -> {"empty", nil, nil, nil}
        {:number, d} -> {"num", Formula.plain(d), nil, nil}
        {:text, _} -> {"text", nil, nil, nil}
        {:sum, d, range} -> {"sum", Formula.plain(d), range, nil}
        {:error, reason, range} -> {"error", nil, range, reason}
      end

    assigns =
      assign(assigns,
        kind: kind,
        value: value,
        range: range,
        reason: reason,
        shown: Formula.display(assigns.result),
        label: Formula.describe(assigns.addr, assigns.result)
      )

    ~H"""
    <td
      id={"sh-cell-" <> @addr}
      class={["sh-cell", "sh-" <> @kind]}
      role="gridcell"
      tabindex="-1"
      data-addr={@addr}
      data-raw={@raw}
      data-kind={@kind}
      data-value={@value}
      data-range={@range}
      data-reason={@reason}
      data-shown={@shown}
      aria-label={@label}
    >
      <span class="sh-v">{@shown}</span>
    </td>
    """
  end

  defp cross(assigns) do
    ~H"""
    <svg class="sh-icon" viewBox="0 0 20 20" aria-hidden="true" focusable="false">
      <path d="M5 5l10 10M15 5L5 15" stroke="currentColor" stroke-width="2" stroke-linecap="round" />
    </svg>
    """
  end

  defp arrow(assigns) do
    ~H"""
    <svg class="sh-icon" viewBox="0 0 20 20" aria-hidden="true" focusable="false">
      <path
        d="M12.5 4.5L7 10l5.5 5.5"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      />
    </svg>
    """
  end

  defp relative(nil), do: ""

  defp relative(%DateTime{} = at) do
    seconds = max(DateTime.diff(DateTime.utc_now(), at), 0)

    cond do
      seconds < 60 -> "just now"
      seconds < 3600 -> "#{div(seconds, 60)}m ago"
      seconds < 86_400 -> "#{div(seconds, 3600)}h ago"
      seconds < 30 * 86_400 -> "#{div(seconds, 86_400)}d ago"
      true -> Calendar.strftime(at, "%-d %b %Y")
    end
  end

  defp relative(_), do: ""
end
