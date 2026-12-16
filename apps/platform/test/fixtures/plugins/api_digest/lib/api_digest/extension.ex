defmodule Plugins.ApiDigest.Extension do
  @moduledoc false
  # A generic Digest plugin that does not declare plugin_api/0: core treats
  # it as written for plugin API 1.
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
end
