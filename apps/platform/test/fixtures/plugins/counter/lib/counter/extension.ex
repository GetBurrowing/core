defmodule Plugins.Counter.Extension do
  @moduledoc false
  @behaviour Platform.Extension

  @impl true
  def version, do: "1.0.0"

  @impl true
  def children, do: [{Agent, fn -> 0 end}]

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
  # Allowed for a runtime plugin only when it answers nil.
  @impl true
  def migrations_path, do: nil

  @impl true
  def live_pages do
    [
      %{
        prefix: "counter",
        live_view: Plugins.Counter.Page,
        title: "Counter",
        module: :skills,
        permission: "skills.read"
      }
    ]
  end

  # A runtime plugin cannot grant a new permission to the built-in roles
  # (that takes a migration, and a plugin ships none), so its rail entry
  # names one every internal built-in role already carries 
  # (`0065-runtime-plugins.md § 6. Pages, assets, the rail entry and admin status (stage 3)`).
  @impl true
  def permissions do
    [%{module: "counter", permissions: [], rail: [%{key: :counter, permission: "inbox.read"}]}]
  end

  @impl true
  def rail_items do
    [
      %{
        key: :counter,
        label: "Counter",
        path: "/m/counter",
        # Not in core's compiled CSS: the rail paints `icon_path` instead.
        hero_icon: "hero-calculator",
        icon_path: "icons/counter.svg",
        cluster: :working,
        root_only?: false
      }
    ]
  end
end
