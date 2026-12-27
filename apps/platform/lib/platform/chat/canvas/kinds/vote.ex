defmodule Platform.Chat.Canvas.Kinds.Vote do
  @moduledoc """
  A proposal people vote on and leave written feedback about (task 01a2b8c9).

  ## Props

    * `proposal_key` (string, required) — the stable key responses are stored
      under. Keep it when you reword the proposal; change it only to start a
      fresh vote.
    * `title` / `description` (strings, optional) — the proposal itself.
    * `choices` (required, 1..10) — `[%{label, value}]`. `value` is what is
      stored and what `canvas_responses_list` returns; values are unique.
    * `feedback` (boolean, default true) — offer a written-feedback box.
    * `feedback_help` (string, optional) — helper text under the box's
      visible "Feedback" label.

  ## Where the data comes from: a table, not the document

  Votes and feedback live in `canvas_responses`
  (`Platform.Chat.CanvasResponses`), never in the document, so a vote never
  bumps the canvas revision or races an agent's patch. `render/1` renders
  `PlatformWeb.Components.Canvases.VoteNode`, a LiveComponent that loads the
  tallies, the viewer's own choice and the attributed feedback in `update/2`
  and handles its own clicks (the same shape as `Kinds.Prototype` and its
  `PrototypeFrame`). So it works identically in a chat space and on the
  standalone `/canvases/:id` page, with no handler in either host.

  ## Who may respond

  `responder` (or, when the host passes none, `viewer`) is the actor. The
  component re-checks read access and refuses external users on every write;
  with no actor, or one that may not respond, the controls render disabled.
  Agents read every response back with the `canvas_responses_list` MCP tool.
  """

  use Platform.Chat.Canvas.Kind

  alias PlatformWeb.Components.Canvases.VoteNode

  @max_choices 10

  @impl Platform.Chat.Canvas.Kind
  def children, do: :none

  @impl Platform.Chat.Canvas.Kind
  def describe,
    do:
      "Proposal people vote on (one current choice each, changeable) and leave written " <>
        "feedback about. `proposal_key` + `choices` [{label, value}] required. Votes and " <>
        "feedback are stored per person, not in the document; read them with " <>
        "canvas_responses_list."

  @doc "Does `document` hold at least one `vote` node?"
  @spec in_document?(term()) :: boolean()
  def in_document?(%{"root" => root}), do: in_node?(root)
  def in_document?(_), do: false

  defp in_node?(%{"type" => "vote"}), do: true

  defp in_node?(%{"children" => children}) when is_list(children),
    do: Enum.any?(children, &in_node?/1)

  defp in_node?(_), do: false

  @doc "An interactive kind: an inline preview must not open the canvas on click."
  def inline_opens_canvas?, do: false

  @impl Platform.Chat.Canvas.Kind
  def defaults do
    %{
      "choices" => [
        %{"label" => "Yes", "value" => "yes"},
        %{"label" => "No", "value" => "no"}
      ],
      "feedback" => true
    }
  end

  @impl Platform.Chat.Canvas.Kind
  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["proposal_key", "choices"],
      "properties" => %{
        "proposal_key" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => Platform.Chat.CanvasResponse.max_key(),
          "description" =>
            "Stable key responses are stored under. Keep it when rewording; change it to start a fresh vote."
        },
        "title" => %{"type" => "string"},
        "description" => %{"type" => "string"},
        "choices" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => @max_choices,
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["label", "value"],
            "properties" => %{
              "label" => %{"type" => "string"},
              "value" => %{
                "type" => "string",
                "maxLength" => Platform.Chat.CanvasResponse.max_choice()
              }
            }
          }
        },
        "feedback" => %{
          "type" => "boolean",
          "description" => "Offer a written-feedback box (default true)."
        },
        "feedback_help" => %{
          "type" => "string",
          "description" =>
            "Helper text under the Feedback label (default: \"What works, or what would you change?\")."
        },
        "class_overrides" => %{"type" => "string"}
      }
    }
  end

  @impl Platform.Chat.Canvas.Kind
  def events, do: []

  @impl true
  def validate_props(props) when is_map(props) do
    with :ok <- validate_key(Map.get(props, "proposal_key")) do
      validate_choices(Map.get(props, "choices"))
    end
  end

  defp validate_key(key) when is_binary(key) do
    cond do
      String.trim(key) == "" ->
        {:error, "proposal_key must be a non-empty string"}

      String.length(key) > Platform.Chat.CanvasResponse.max_key() ->
        {:error, "proposal_key is too long"}

      true ->
        :ok
    end
  end

  defp validate_key(_), do: {:error, "proposal_key must be a non-empty string"}

  defp validate_choices(choices) when is_list(choices) and choices != [] do
    values = Enum.map(choices, &choice_value/1)

    cond do
      length(choices) > @max_choices ->
        {:error, "choices may hold at most #{@max_choices} entries"}

      Enum.any?(values, &is_nil/1) ->
        {:error, "every choice needs a string label and a non-empty string value"}

      Enum.any?(values, &(String.length(&1) > Platform.Chat.CanvasResponse.max_choice())) ->
        {:error, "a choice value is too long"}

      length(Enum.uniq(values)) != length(values) ->
        {:error, "choice values must be unique"}

      true ->
        :ok
    end
  end

  defp validate_choices(_), do: {:error, "choices must be a non-empty list of {label, value}"}

  defp choice_value(%{"label" => label, "value" => value})
       when is_binary(label) and is_binary(value) and value != "",
       do: value

  defp choice_value(_), do: nil

  attr(:node, :map, required: true)
  attr(:dom_id_scope, :string, default: nil)
  attr(:canvas_id, :string, default: nil)
  attr(:viewer, :any, default: nil)
  attr(:responder, :any, default: nil)

  @impl Platform.Chat.Canvas.Kind
  def render(assigns) do
    node_id = assigns.node["id"] || "vote"

    component_id =
      case assigns[:dom_id_scope] do
        scope when is_binary(scope) and scope != "" -> "vote-#{node_id}-#{scope}"
        _ -> "vote-#{node_id}"
      end

    assigns =
      assigns
      |> assign(:component_id, component_id)
      |> assign(:component, VoteNode)
      |> assign_new(:canvas_id, fn -> nil end)
      |> assign(:actor, assigns[:responder] || assigns[:viewer])

    ~H"""
    <.live_component
      module={@component}
      id={@component_id}
      node={@node}
      canvas_id={@canvas_id}
      actor={@actor}
    />
    """
  end
end
