defmodule Plugins.ToolBeta.Extension do
  @moduledoc """
  Declared tools fixture (task 01a249a1): declares a tool named `save`, as
  `tool_alpha` does, writing to its own records, so a test can show each
  call reaches its own plugin's function.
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
  def collections, do: [%{name: "saved", version: 1, schema: nil, upgrades: %{}}]

  @impl true
  def plugin_tools do
    [
      %{
        name: "save",
        description: "Saves a label for the current item.",
        input_schema: %{
          "type" => "object",
          "required" => ["label"],
          "properties" => %{"label" => %{"type" => "string"}}
        },
        run: fn args, ctx ->
          key = ctx.owner_key || "none"

          case Platform.Plugins.Store.put("tool_beta", "saved", key, Map.put(args, "by", "beta")) do
            {:ok, record} -> {:ok, %{"saved" => record.id, "by" => "beta"}}
            {:error, reason} -> {:error, inspect(reason)}
          end
        end
      }
    ]
  end
end
