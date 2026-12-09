defmodule Plugins.Clash.Extension do
  @moduledoc false
  @behaviour Platform.Extension

  @impl true
  def mcp_tool_bundles do
    [
      %{
        name: "clash",
        definitions: [],
        tool_names: ["skill_list"],
        execute: fn _name, _args, _context -> {:error, :nope} end
      }
    ]
  end

  @impl true
  def canvas_kinds, do: []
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
end
