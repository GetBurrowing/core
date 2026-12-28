defmodule Platform.Chat.Canvas.ResponseHandlersTest do
  @moduledoc """
  Task 01a2b8c9: `canvas_responses_list` hands an agent every vote and every
  piece of feedback on a canvas, with author id, name and time, behind the
  same read gate as `canvas_get`.
  """
  use Platform.DataCase, async: false

  import Platform.ExternalUserFixtures

  alias Platform.Access.ToolPermissions
  alias Platform.Chat
  alias Platform.Chat.CanvasResponses
  alias Platform.Federation.ToolSurface

  defp document do
    vote = fn id, key ->
      %{
        "id" => id,
        "type" => "vote",
        "props" => %{
          "proposal_key" => key,
          "choices" => [
            %{"label" => "Yes", "value" => "yes"},
            %{"label" => "No", "value" => "no"}
          ]
        }
      }
    end

    %{
      "version" => 1,
      "revision" => 1,
      "root" => %{
        "id" => "root",
        "type" => "stack",
        "props" => %{},
        "children" => [vote.("p1", "alpha"), vote.("p2", "beta")]
      },
      "theme" => %{},
      "bindings" => %{},
      "meta" => %{}
    }
  end

  defp setup_canvas do
    space = channel!()
    author = add_user!(space.id, create_user!().id)

    {:ok, canvas} =
      Chat.create_canvas(%{
        "space_id" => space.id,
        "created_by" => author.id,
        "title" => "Two proposals",
        "document" => document()
      })

    agent_id = Ecto.UUID.generate()
    add_agent!(space.id, agent_id)

    %{space: space, canvas: canvas, context: %{agent_id: agent_id}}
  end

  test "returns every vote and feedback row with author id, name and time" do
    %{space: space, canvas: canvas, context: context} = setup_canvas()
    alice = create_user!()
    bob = create_user!()
    add_user!(space.id, alice.id)
    add_user!(space.id, bob.id)

    {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")
    {:ok, _} = CanvasResponses.cast_vote({:user, bob.id}, canvas.id, "p1", "no")
    {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "no")
    {:ok, _} = CanvasResponses.add_feedback({:user, bob.id}, canvas.id, "p1", "Needs numbers")
    {:ok, _} = CanvasResponses.cast_vote({:user, bob.id}, canvas.id, "p2", "yes")

    assert {:ok, result} =
             ToolSurface.execute("canvas_responses_list", %{"canvas_id" => canvas.id}, context)

    assert result.canvas_id == canvas.id
    assert result.total == 4
    assert result.has_more == false

    assert result.proposals == %{
             "alpha" => %{tallies: %{"no" => 2}, votes: 2, feedback: 1},
             "beta" => %{tallies: %{"yes" => 1}, votes: 1, feedback: 0}
           }

    alice_vote = Enum.find(result.responses, &(&1.author_id == alice.id))
    assert alice_vote.kind == "vote"
    assert alice_vote.proposal_key == "alpha"
    assert alice_vote.choice == "no"
    assert alice_vote.author_name == alice.name
    assert {:ok, _, 0} = DateTime.from_iso8601(alice_vote.inserted_at)
    assert {:ok, _, 0} = DateTime.from_iso8601(alice_vote.updated_at)

    feedback = Enum.find(result.responses, &(&1.kind == "feedback"))
    assert feedback.body == "Needs numbers"
    assert feedback.author_id == bob.id
    assert feedback.author_name == bob.name
    assert feedback.choice == nil

    assert Enum.sort(Map.keys(feedback)) ==
             Enum.sort(
               ~w(id proposal_key kind choice body author_id author_name inserted_at updated_at)a
             )

    # The payload must survive the MCP JSON encoding.
    assert {:ok, _json} = Jason.encode(result)
  end

  test "an empty canvas answers with no rows" do
    %{canvas: canvas, context: context} = setup_canvas()

    assert {:ok, %{responses: [], proposals: %{}, total: 0, has_more: false}} =
             ToolSurface.execute("canvas_responses_list", %{"canvas_id" => canvas.id}, context)
  end

  test "an agent with no grant on the canvas is denied, like canvas_get" do
    %{canvas: canvas} = setup_canvas()
    outsider = %{agent_id: Ecto.UUID.generate()}
    args = %{"canvas_id" => canvas.id}

    assert {:error, denial} = ToolSurface.execute("canvas_responses_list", args, outsider)
    assert {:error, get_denial} = ToolSurface.execute("canvas_get", args, outsider)
    assert denial == get_denial

    assert {:error, %{error: _}} =
             ToolSurface.execute(
               "canvas_responses_list",
               %{"canvas_id" => Ecto.UUID.generate()},
               outsider
             )
  end

  test "is a listed canvas-bundle tool gated on canvas.read" do
    assert Enum.any?(ToolSurface.tool_definitions(), &(&1.name == "canvas_responses_list"))
    assert ToolPermissions.for_tool("canvas_responses_list") == "canvas.read"
  end
end
