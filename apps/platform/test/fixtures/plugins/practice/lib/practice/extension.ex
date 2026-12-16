defmodule Plugins.Practice.Extension do
  @moduledoc """
  Practice: practice plans, each with a coach agent its author picked. The
  coach answers in a background space of its own per plan, keyed by the
  plan's record id.
  """
  @behaviour Platform.Extension

  # Required callbacks: Practice contributes nothing to these.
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
        module: "practice",
        permissions: [],
        rail: [%{key: :practice, permission: "inbox.read"}]
      }
    ]
  end

  @impl true
  def rail_items do
    [
      %{
        key: :practice,
        label: "Practice",
        path: "/m/practice",
        hero_icon: "hero-academic-cap",
        cluster: :working,
        root_only?: false
      }
    ]
  end

  @impl true
  def live_pages do
    [
      %{
        prefix: "practice",
        live_view: Plugins.Practice.Page,
        title: "Practice",
        module: :practice,
        permission: "inbox.read"
      }
    ]
  end

  # "plans": a title, a goal and the coach its author picked.
  # "advice": one record per plan, keyed by the plan's id, holding the ask
  # and the coach's latest saved advice with its provenance.
  @impl true
  def collections do
    [
      %{
        name: "plans",
        version: 1,
        schema: %{
          "type" => "object",
          "required" => ["title", "goal", "coach_id"],
          "properties" => %{
            "title" => %{"type" => "string"},
            "goal" => %{"type" => "string"},
            "coach_id" => %{"type" => "string"}
          }
        },
        upgrades: %{}
      },
      %{
        name: "advice",
        version: 1,
        schema: %{
          "type" => "object",
          "required" => ["status"],
          "properties" => %{
            "status" => %{"enum" => ["asked", "done", "failed", "unusable"]}
          }
        },
        upgrades: %{}
      }
    ]
  end

  # The coach saves its advice with this tool (plugin_call, tool
  # "save_advice"). Core checks the arguments against input_schema before
  # save_advice runs, so the shape is enforced here, not parsed from a reply.
  @impl true
  def plugin_tools do
    [
      %{
        name: "save_advice",
        description:
          "Save one to three next steps for the practice plan of this background space.",
        input_schema: %{
          "type" => "object",
          "required" => ["steps"],
          "properties" => %{
            "steps" => %{
              "type" => "array",
              "minItems" => 1,
              "maxItems" => 3,
              "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 300}
            }
          }
        },
        run: &__MODULE__.save_advice/2
      }
    ]
  end

  # ctx.owner_key is the key of the space the call came from ("plan-<id>").
  def save_advice(%{"steps" => steps}, %{owner_key: "plan-" <> plan_id}) do
    asked =
      case Platform.Plugins.Store.get("practice", "advice", plan_id) do
        {:ok, %{body: body}} -> body
        _ -> %{}
      end

    body = %{
      "status" => "done",
      "coach_name" => asked["coach_name"],
      "advice" => steps,
      "advised_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "earlier" => asked["earlier"]
    }

    case Platform.Plugins.Store.put("practice", "advice", plan_id, body) do
      {:ok, _} -> {:ok, %{"saved" => plan_id}}
      {:error, _} -> {:error, "the advice could not be stored"}
    end
  end

  def save_advice(_args, _ctx),
    do: {:error, "call save_advice from a practice plan's background space"}
end
