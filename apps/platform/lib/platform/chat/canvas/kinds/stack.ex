defmodule Platform.Chat.Canvas.Kinds.Stack do
  @moduledoc "Vertical flex container. Accepts any children."

  use Platform.Chat.Canvas.Kind

  alias Platform.Chat.Canvas.Renderer

  def children, do: :any

  def defaults, do: %{"gap" => 12}

  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "gap" => %{"type" => "integer", "minimum" => 0, "maximum" => 64},
        "class_overrides" => %{"type" => "string"}
      }
    }
  end

  def styling do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "density" => %{"type" => "string", "enum" => ["compact", "comfortable", "spacious"]}
      }
    }
  end

  attr :node, :map, required: true
  attr :dom_id_scope, :string, default: nil
  attr :canvas_id, :string, default: nil
  attr :event_target, :any, default: nil
  attr :viewer, :any, default: nil
  attr :responder, :any, default: nil

  def render(assigns) do
    props = assigns.node["props"] || %{}
    assigns = assign(assigns, :props, props)

    ~H"""
    <div
      class={["flex flex-col", @props["class_overrides"]]}
      style={"gap: #{@props["gap"] || 8}px"}
    >
      <Renderer.render_node
        :for={child <- @node["children"] || []}
        node={child}
        dom_id_scope={@dom_id_scope}
        canvas_id={@canvas_id}
        event_target={@event_target}
        viewer={@viewer}
        responder={@responder}
      />
    </div>
    """
  end
end
