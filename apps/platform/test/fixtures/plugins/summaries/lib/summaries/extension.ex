defmodule Plugins.Summaries.Extension do
  @moduledoc """
  Summaries: documents, each summarised by an agent in a background space
  of its own (one space per document, keyed by the document's id).
  """
  @behaviour Platform.Extension

  # Required callbacks: Summaries contributes nothing to these.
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

  @impl true
  def permissions do
    [
      %{
        module: "summaries",
        permissions: [],
        rail: [%{key: :summaries, permission: "inbox.read"}]
      }
    ]
  end

  @impl true
  def rail_items do
    [
      %{
        key: :summaries,
        label: "Summaries",
        path: "/m/summaries",
        hero_icon: "hero-document-text",
        cluster: :working,
        root_only?: false
      }
    ]
  end

  @impl true
  def live_pages do
    [
      %{
        prefix: "summaries",
        live_view: Plugins.Summaries.Page,
        title: "Summaries",
        module: :summaries,
        permission: "inbox.read"
      }
    ]
  end

  # "docs": the documents. "summaries": one record per document, keyed by
  # the document's id, holding the ask and the agent's reply as data.
  # "settings": which agent this install chose (record id "agent").
  @impl true
  def collections do
    [
      %{
        name: "docs",
        version: 1,
        schema: %{
          "type" => "object",
          "required" => ["title", "text"],
          "properties" => %{"title" => %{"type" => "string"}, "text" => %{"type" => "string"}}
        },
        upgrades: %{}
      },
      %{
        name: "summaries",
        version: 1,
        schema: %{
          "type" => "object",
          "required" => ["status"],
          "properties" => %{
            "status" => %{"enum" => ["asked", "done", "failed", "unusable"]}
          }
        },
        upgrades: %{}
      },
      %{
        name: "settings",
        version: 1,
        schema: %{"type" => "object", "required" => ["agent_id"]},
        upgrades: %{}
      }
    ]
  end
end
