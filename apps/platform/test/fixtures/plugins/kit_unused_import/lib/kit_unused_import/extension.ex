defmodule Plugins.KitUnusedImport.Extension do
  @moduledoc false
  @behaviour Platform.Extension

  @impl true
  def version, do: "1.0.0"

  @impl true
  def children, do: []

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
  @impl true
  def migrations_path, do: nil

  @impl true
  def live_pages do
    [
      %{
        prefix: "kit_unused_import",
        live_view: Plugins.KitUnusedImport.Page,
        title: "Kit unused import",
        module: :skills,
        permission: "skills.read"
      }
    ]
  end

  @impl true
  def permissions, do: []

  @impl true
  def rail_items, do: []
end
