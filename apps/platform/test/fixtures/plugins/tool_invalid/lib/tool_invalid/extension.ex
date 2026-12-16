defmodule Plugins.ToolInvalid.Extension do
  @moduledoc """
  Declared tools fixture (task 01a249a1): one declaration with a blank
  description, which the loader refuses as "Invalid tool declaration".
  """
  @behaviour Platform.Extension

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
  def plugin_tools do
    [
      %{
        name: "save",
        description: "   ",
        input_schema: %{"type" => "object"},
        run: fn _args, _ctx -> {:ok, %{}} end
      }
    ]
  end
end
