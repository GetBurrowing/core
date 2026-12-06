defmodule Plugins.Briefs.Extension do
  @moduledoc """
  Briefs: a person types a topic, an agent researches it in a background
  space of its own (one per brief), saves the result through the declared
  tool `save_brief`, and the page renders the saved record.
  """
  @behaviour Platform.Extension

  # Required callbacks: Briefs contributes nothing to these.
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
    [%{module: "briefs", permissions: [], rail: [%{key: :briefs, permission: "inbox.read"}]}]
  end

  @impl true
  def rail_items do
    [
      %{
        key: :briefs,
        label: "Briefs",
        path: "/m/briefs",
        hero_icon: "hero-document-text",
        icon_path: "icons/briefs.svg",
        cluster: :working,
        root_only?: false
      }
    ]
  end

  @impl true
  def live_pages do
    [
      %{
        prefix: "briefs",
        live_view: Plugins.Briefs.Page,
        title: "Briefs",
        module: :briefs,
        permission: "inbox.read"
      }
    ]
  end

  @impl true
  def collections, do: Plugins.Briefs.Data.collections()

  # The tools an agent seated in a brief's background space can call (and
  # the page calls for a person's edit): save_brief and get_brief.
  @impl true
  def plugin_tools, do: Plugins.Briefs.Tools.declarations()
end
