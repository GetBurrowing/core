defmodule Plugins.ToolAlpha.Extension do
  @moduledoc """
  Declared tools fixture (task 01a249a1): `save` writes a record keyed by
  the calling space's key, so a test can see whether the function ran; the
  other tools time out, raise, fail, return too much or echo their context.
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
  def version, do: "1.0.0"

  @impl true
  def collections, do: [%{name: "saved", version: 1, schema: nil, upgrades: %{}}]

  @impl true
  def plugin_tools do
    [
      %{
        name: "save",
        description: "Saves a title and a list of points for the current item.",
        input_schema: %{
          "type" => "object",
          "required" => ["title", "points"],
          "properties" => %{
            "title" => %{"type" => "string", "minLength" => 1},
            "points" => %{"type" => "array", "items" => %{"type" => "string"}}
          }
        },
        run: &Plugins.ToolAlpha.Tools.save/2
      },
      %{
        name: "slow",
        description: "Sleeps longer than its timeout.",
        input_schema: %{"type" => "object"},
        timeout_ms: 100,
        run: &Plugins.ToolAlpha.Tools.slow/2
      },
      %{
        name: "boom",
        description: "Raises.",
        input_schema: %{"type" => "object"},
        run: &Plugins.ToolAlpha.Tools.boom/2
      },
      %{
        name: "refuse",
        description: "Returns an error.",
        input_schema: %{"type" => "object"},
        run: &Plugins.ToolAlpha.Tools.refuse/2
      },
      %{
        name: "big",
        description: "Returns a result over the size limit.",
        input_schema: %{"type" => "object"},
        run: &Plugins.ToolAlpha.Tools.big/2
      },
      %{
        name: "whoami",
        description: "Returns what the function was told about the call.",
        input_schema: %{"type" => "object"},
        run: &Plugins.ToolAlpha.Tools.whoami/2
      }
    ]
  end
end
