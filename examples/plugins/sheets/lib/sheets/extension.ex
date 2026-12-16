defmodule Plugins.Sheets.Extension do
  @moduledoc """
  Sheets: a small grid of numbers with one formula, `=SUM(<range>)`, shipped
  as a runtime plugin. Members open it from More.
  """
  @behaviour Platform.Extension

  # Required callbacks: Sheets contributes nothing to these.
  @impl true
  def canvas_kinds, do: []
  @impl true
  def mcp_tool_bundles, do: []
  @impl true
  def runtime_channel_events, do: []
  @impl true
  def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
  @impl true
  def runtime_disconnected(_runtime_id), do: :ok
  @impl true
  def live_hooks, do: []
  @impl true
  def experiment_surfaces, do: []
  @impl true
  def experiment_metrics, do: %{}
  # Build-time only: a runtime plugin may answer nil, nothing else.
  @impl true
  def migrations_path, do: nil

  @impl true
  def version, do: "1.0.0"

  # A runtime plugin cannot grant a permission of its own (that takes a
  # migration), so its rail entry and page name one every internal member
  # already holds.
  @impl true
  def permissions do
    [%{module: "sheets", permissions: [], rail: [%{key: :sheets, permission: "inbox.read"}]}]
  end

  @impl true
  def rail_items do
    [
      %{
        key: :sheets,
        label: "Sheets",
        path: "/m/sheets",
        hero_icon: "hero-table-cells",
        icon_path: "icons/sheets.svg",
        cluster: :working,
        root_only?: false
      }
    ]
  end

  @impl true
  def live_pages do
    [
      %{
        prefix: "sheets",
        live_view: Plugins.Sheets.Page,
        title: "Sheets",
        module: :sheets,
        permission: "inbox.read"
      }
    ]
  end

  @impl true
  def collections, do: Plugins.Sheets.Data.collections()
end
