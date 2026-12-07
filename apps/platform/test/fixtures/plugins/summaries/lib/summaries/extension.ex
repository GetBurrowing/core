defmodule Plugins.Summaries.Extension do
  @moduledoc """
  Summaries: documents, each summarised by an agent in a background space
  of its own (one space per document, keyed by the document's id). The
  agent saves its summary with the declared tool `save_summary`.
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
  # the document's id, holding the ask and the saved summary.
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

  # The one tool the seated agent calls (plugin_call, tool "save_summary").
  # Core checks the arguments against input_schema before save_summary runs.
  @impl true
  def plugin_tools do
    [
      %{
        name: "save_summary",
        description: "Save the summary of the document this background space is for.",
        input_schema: %{
          "type" => "object",
          "required" => ["summary"],
          "properties" => %{
            "summary" => %{"type" => "string", "minLength" => 1, "maxLength" => 2000}
          }
        },
        run: &__MODULE__.save_summary/2
      }
    ]
  end

  # ctx.owner_key is the key of the space the call came from ("doc-<id>"),
  # so the function knows which document it serves. Saving again replaces
  # the summary.
  def save_summary(%{"summary" => text}, %{owner_key: "doc-" <> doc_id}) do
    asked =
      case Platform.Plugins.Store.get("summaries", "summaries", doc_id) do
        {:ok, %{body: body}} -> body
        _ -> %{}
      end

    body = %{
      "status" => "done",
      "agent_name" => asked["agent_name"],
      "summary" => text,
      "summarised_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "earlier" => asked["earlier"]
    }

    case Platform.Plugins.Store.put("summaries", "summaries", doc_id, body) do
      {:ok, _} -> {:ok, %{"saved" => doc_id}}
      {:error, _} -> {:error, "the summary could not be stored"}
    end
  end

  def save_summary(_args, _ctx),
    do: {:error, "call save_summary from a document's background space"}
end
