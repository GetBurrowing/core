defmodule Platform.Chat.CanvasResponsesTest do
  @moduledoc """
  Task 01a2b8c9: votes and written feedback on a `vote` canvas node persist,
  record who gave them, and refuse anyone who may not respond.
  """
  use Platform.DataCase, async: false

  import Platform.ExternalUserFixtures

  alias Platform.Chat
  alias Platform.Chat.Canvas.Kinds
  alias Platform.Chat.Canvas.Kinds.Vote
  alias Platform.Chat.CanvasResponse
  alias Platform.Chat.CanvasResponses
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Tenancy

  @choices [
    %{"label" => "Ship it", "value" => "yes"},
    %{"label" => "Not yet", "value" => "no"}
  ]

  defp vote_document(opts \\ []) do
    %{
      "version" => 1,
      "revision" => 1,
      "root" => %{
        "id" => "root",
        "type" => "stack",
        "props" => %{},
        "children" => [
          %{
            "id" => "p1",
            "type" => "vote",
            "props" => %{
              "proposal_key" => "pricing-v2",
              "title" => "Adopt pricing v2?",
              "choices" => @choices,
              "feedback" => Keyword.get(opts, :feedback, true)
            }
          },
          %{"id" => "h", "type" => "heading", "props" => %{"value" => "Not a vote"}}
        ]
      },
      "theme" => %{},
      "bindings" => %{},
      "meta" => %{}
    }
  end

  defp setup_canvas(opts \\ []) do
    space = channel!()
    author = create_user!()
    participant = add_user!(space.id, author.id)

    {:ok, canvas} =
      Chat.create_canvas(%{
        "space_id" => space.id,
        "created_by" => participant.id,
        "title" => "Proposals",
        "document" => vote_document(opts)
      })

    %{space: space, canvas: canvas, author: author}
  end

  defp member!(space) do
    user = create_user!()
    add_user!(space.id, user.id)
    user
  end

  describe "cast_vote/4" do
    test "records the vote with its author and changes it in place" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)

      assert {:ok, first} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")
      assert first.user_id == alice.id
      assert first.proposal_key == "pricing-v2"
      assert first.kind == "vote"

      assert {:ok, second} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "no")
      assert second.id == first.id
      assert second.choice == "no"

      summary = CanvasResponses.proposal_summary(canvas.id, "pricing-v2", alice.id)
      assert summary.tallies == %{"no" => 1}
      assert summary.total_votes == 1
      assert summary.my_choice == "no"

      assert Repo.aggregate(CanvasResponse, :count) == 1
    end

    test "each person holds one current choice per proposal" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)
      bob = member!(space)

      {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")
      {:ok, _} = CanvasResponses.cast_vote({:user, bob.id}, canvas.id, "p1", "yes")
      {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")

      summary = CanvasResponses.proposal_summary(canvas.id, "pricing-v2", bob.id)
      assert summary.tallies == %{"yes" => 2}
      assert summary.my_choice == "yes"
    end

    test "the database refuses a second vote row for the same person and proposal" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)
      {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")

      attrs = %{
        canvas_id: canvas.id,
        user_id: alice.id,
        proposal_key: "pricing-v2",
        choice: "no"
      }

      assert_raise Ecto.ConstraintError, ~r/canvas_responses_one_vote_per_user/, fn ->
        attrs |> CanvasResponse.vote_changeset() |> Repo.insert()
      end
    end

    test "refuses a choice the node does not offer and a node that is not a vote" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)

      assert {:error, :invalid_choice} =
               CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "maybe")

      assert {:error, :not_a_vote} =
               CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "h", "yes")

      assert {:error, :not_a_vote} =
               CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "missing", "yes")

      assert Repo.aggregate(CanvasResponse, :count) == 0
    end

    test "broadcasts on the canvas topic" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)
      ChatPubSub.subscribe_canvas(canvas.id)
      canvas_id = canvas.id

      {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")

      assert_receive {:canvas_responses_changed, ^canvas_id, "pricing-v2"}
    end
  end

  describe "add_feedback/4" do
    test "appends attributed feedback, trimmed, oldest first" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)
      bob = member!(space)

      {:ok, _} =
        CanvasResponses.add_feedback({:user, alice.id}, canvas.id, "p1", "  Too pricey  ")

      {:ok, _} = CanvasResponses.add_feedback({:user, bob.id}, canvas.id, "p1", "Love it")

      {:ok, _} =
        CanvasResponses.add_feedback({:user, alice.id}, canvas.id, "p1", "Second thought")

      %{feedback: feedback} = CanvasResponses.proposal_summary(canvas.id, "pricing-v2", nil)

      assert Enum.map(feedback, & &1.body) == ["Too pricey", "Love it", "Second thought"]
      assert Enum.map(feedback, & &1.author_id) == [alice.id, bob.id, alice.id]
      assert Enum.map(feedback, & &1.author_name) == [alice.name, bob.name, alice.name]
      assert Enum.all?(feedback, &match?(%DateTime{}, &1.inserted_at))
    end

    test "refuses blank and over-long bodies, and feedback when the node closes it" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)

      assert {:error, %Ecto.Changeset{}} =
               CanvasResponses.add_feedback({:user, alice.id}, canvas.id, "p1", "   ")

      too_long = String.duplicate("a", CanvasResponse.max_body() + 1)

      assert {:error, %Ecto.Changeset{}} =
               CanvasResponses.add_feedback({:user, alice.id}, canvas.id, "p1", too_long)

      %{space: closed_space, canvas: closed} = setup_canvas(feedback: false)
      carol = member!(closed_space)

      assert {:error, :feedback_closed} =
               CanvasResponses.add_feedback({:user, carol.id}, closed.id, "p1", "Hello")

      assert Repo.aggregate(CanvasResponse, :count) == 0
    end
  end

  describe "authorization" do
    test "a user with no grant on the canvas is refused" do
      %{canvas: canvas} = setup_canvas()
      stranger = create_user!()

      refute CanvasResponses.can_respond?({:user, stranger.id}, canvas.id)

      assert {:error, :forbidden} =
               CanvasResponses.cast_vote({:user, stranger.id}, canvas.id, "p1", "yes")

      assert {:error, :forbidden} =
               CanvasResponses.add_feedback({:user, stranger.id}, canvas.id, "p1", "Hi")

      assert Repo.aggregate(CanvasResponse, :count) == 0
    end

    test "an external user who is a space member is refused" do
      %{space: space, canvas: canvas} = setup_canvas()
      org = Tenancy.get_org_by_slug!("globex")
      guest = external_user!(org)
      add_user!(space.id, guest.id)

      refute CanvasResponses.can_respond?({:user, guest.id}, canvas.id)

      assert {:error, :forbidden} =
               CanvasResponses.cast_vote({:user, guest.id}, canvas.id, "p1", "yes")
    end

    test "agents, nil actors, unknown and deleted canvases are refused" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)

      assert {:error, :forbidden} =
               CanvasResponses.cast_vote({:agent, Ecto.UUID.generate()}, canvas.id, "p1", "yes")

      assert {:error, :forbidden} = CanvasResponses.cast_vote(nil, canvas.id, "p1", "yes")

      assert {:error, :not_found} =
               CanvasResponses.cast_vote({:user, alice.id}, "not-a-uuid", "p1", "yes")

      {:ok, _} = Chat.delete_canvas(canvas)

      assert {:error, :not_found} =
               CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")
    end

    test "a member may respond" do
      %{space: space, canvas: canvas} = setup_canvas()
      assert CanvasResponses.can_respond?({:user, member!(space).id}, canvas.id)
    end
  end

  describe "list_for_canvas/1" do
    test "returns votes and feedback with author id, name and time" do
      %{space: space, canvas: canvas} = setup_canvas()
      alice = member!(space)
      {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")
      {:ok, _} = CanvasResponses.add_feedback({:user, alice.id}, canvas.id, "p1", "Do it")

      assert [vote, feedback] = CanvasResponses.list_for_canvas(canvas.id)
      assert %{kind: "vote", choice: "yes", body: nil, author_id: id, author_name: name} = vote
      assert id == alice.id
      assert name == alice.name
      assert %{kind: "feedback", body: "Do it", choice: nil} = feedback
      assert %DateTime{} = vote.inserted_at
    end
  end

  describe "the vote kind" do
    test "is registered with a description and validates its props" do
      assert Kinds.get("vote") == Vote

      assert Enum.find(Kinds.summaries(), &(&1.kind == "vote")).description =~
               "canvas_responses_list"

      assert :ok = Vote.validate_props(%{"proposal_key" => "k", "choices" => @choices})
      assert {:error, _} = Vote.validate_props(%{"proposal_key" => " ", "choices" => @choices})
      assert {:error, _} = Vote.validate_props(%{"proposal_key" => "k", "choices" => []})

      dup = [%{"label" => "A", "value" => "x"}, %{"label" => "B", "value" => "x"}]
      assert {:error, msg} = Vote.validate_props(%{"proposal_key" => "k", "choices" => dup})
      assert msg =~ "unique"
    end

    test "a document holding a vote node validates" do
      assert {:ok, _} = Platform.Chat.CanvasDocument.validate(vote_document())
    end
  end
end
