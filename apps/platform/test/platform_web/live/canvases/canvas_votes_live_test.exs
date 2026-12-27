defmodule PlatformWeb.Canvases.CanvasVotesLiveTest do
  @moduledoc """
  Task 01a2b8c9: a person votes on a canvas proposal, changes the vote and
  leaves written feedback, in a chat space and on the standalone
  `/canvases/:id` page; after a remount they see their own vote and feedback,
  and another person sees the tallies and the attributed feedback.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.ExternalUserFixtures

  alias Platform.Chat
  alias Platform.Chat.CanvasResponse
  alias Platform.Chat.CanvasResponses
  alias Platform.Repo
  alias Platform.Tenancy
  alias PlatformWeb.Components.Canvases.VoteNode

  defp vote_node(id, key, title) do
    %{
      "id" => id,
      "type" => "vote",
      "props" => %{
        "proposal_key" => key,
        "title" => title,
        "choices" => [
          %{"label" => "Ship it", "value" => "yes"},
          %{"label" => "Not yet", "value" => "no"}
        ],
        "feedback_placeholder" => "Why?"
      }
    }
  end

  defp setup_canvas(_ctx) do
    space = channel!()
    author = add_user!(space.id, create_user!().id)

    {:ok, canvas} =
      Chat.create_canvas(%{
        "space_id" => space.id,
        "created_by" => author.id,
        "title" => "Proposals",
        "document" => %{
          "version" => 1,
          "revision" => 1,
          "root" => %{
            "id" => "root",
            "type" => "stack",
            "props" => %{},
            "children" => [
              vote_node("p1", "pricing", "Adopt pricing v2?"),
              vote_node("p2", "naming", "Rename the product?")
            ]
          },
          "theme" => %{},
          "bindings" => %{},
          "meta" => %{}
        }
      })

    alice = create_user!()
    bob = create_user!()
    add_user!(space.id, alice.id)
    add_user!(space.id, bob.id)

    %{space: space, canvas: canvas, alice: alice, bob: bob}
  end

  setup :setup_canvas

  # ── Surfaces ──────────────────────────────────────────────────────────────

  defp open_chat(conn, user, space, canvas) do
    {:ok, view, _html} =
      live(login(conn, user.id), ~p"/chat/#{Chat.space_path_segment(space)}", on_error: :warn)

    render_click(view, "canvas_open", %{"canvas-id" => canvas.id})
    # The desktop panel copy; the mobile overlay renders a second one.
    {view, "#vote-p1-#{canvas.id}-chat-live-canvas-panel-expanded"}
  end

  defp open_standalone(conn, user, canvas) do
    {:ok, view, _html} = live(login(conn, user.id), ~p"/canvases/#{canvas.id}")
    {view, "#vote-p1-#{canvas.id}-canvas-standalone-expanded"}
  end

  defp choice(scope, value),
    do: ~s|#{scope} [data-role="canvas-vote-choice"][data-choice="#{value}"]|

  defp tally(scope, value, n),
    do: ~s|#{scope} [data-role="canvas-vote-tally"][data-choice="#{value}"][data-count="#{n}"]|

  defp selected(scope, value), do: ~s|#{choice(scope, value)}[data-selected="true"]|

  defp vote(view, scope, value), do: view |> element(choice(scope, value)) |> render_click()

  defp leave_feedback(view, scope, body) do
    view
    |> form(~s|#{scope} [data-role="canvas-vote-feedback-form"]|, feedback: %{body: body})
    |> render_submit()
  end

  defp feedback_bodies(view, scope) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s|#{scope} [data-role="canvas-vote-feedback-body"]|)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp feedback_author_ids(view, scope) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s|#{scope} [data-role="canvas-vote-feedback-item"]|)
    |> LazyHTML.attribute("data-author-id")
  end

  # The flow every acceptance test walks, surface-agnostic.
  defp vote_change_and_comment(view, scope) do
    vote(view, scope, "yes")
    assert has_element?(view, selected(scope, "yes"))
    assert has_element?(view, tally(scope, "yes", 1))

    vote(view, scope, "no")
    assert has_element?(view, selected(scope, "no"))
    refute has_element?(view, selected(scope, "yes"))
    assert has_element?(view, tally(scope, "no", 1))
    assert has_element?(view, tally(scope, "yes", 0))

    leave_feedback(view, scope, "Numbers first, please")
    assert feedback_bodies(view, scope) == ["Numbers first, please"]
  end

  defp assert_persisted_for_author(view, scope, author) do
    assert has_element?(view, selected(scope, "no"))
    assert has_element?(view, tally(scope, "no", 1))
    assert feedback_bodies(view, scope) == ["Numbers first, please"]
    assert feedback_author_ids(view, scope) == [author.id]
    assert has_element?(view, "#{scope} [data-role=\"canvas-vote-feedback-author\"]", author.name)
  end

  defp assert_seen_by_other(view, scope, author) do
    assert has_element?(view, tally(scope, "no", 1))
    refute has_element?(view, "#{scope} [data-selected=\"true\"]")
    assert feedback_bodies(view, scope) == ["Numbers first, please"]
    assert has_element?(view, "#{scope} [data-role=\"canvas-vote-feedback-author\"]", author.name)
  end

  # ── Chat space ────────────────────────────────────────────────────────────

  describe "in a chat space" do
    test "vote, change the vote, leave feedback, then remount and see it persisted", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice,
      bob: bob
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      vote_change_and_comment(view, scope)

      # One current vote row, one feedback row, both Alice's.
      assert [%{kind: "vote", choice: "no"}, %{kind: "feedback"}] =
               CanvasResponses.list_for_canvas(canvas.id)

      # The second proposal on the same canvas is untouched.
      p2 = "#vote-p2-#{canvas.id}-chat-live-canvas-panel-expanded"
      assert has_element?(view, tally(p2, "no", 0))

      {view, scope} = open_chat(build_conn(), alice, space, canvas)
      assert_persisted_for_author(view, scope, alice)

      {view, scope} = open_chat(build_conn(), bob, space, canvas)
      assert_seen_by_other(view, scope, alice)
    end

    test "another open viewer's tallies update live", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice,
      bob: bob
    } do
      {bob_view, scope} = open_chat(conn, bob, space, canvas)
      {alice_view, alice_scope} = open_chat(build_conn(), alice, space, canvas)

      vote(alice_view, alice_scope, "yes")

      # The broadcast reaches Bob's LiveView, whose handle_info queues a
      # send_update; the first render drains the broadcast, the second the
      # update it queued.
      _ = render(bob_view)
      _ = render(bob_view)
      assert has_element?(bob_view, tally(scope, "yes", 1))
      refute has_element?(bob_view, selected(scope, "yes"))
    end
  end

  # ── Standalone page ───────────────────────────────────────────────────────

  describe "on the standalone /canvases/:id page" do
    test "vote, change the vote, leave feedback, then remount and see it persisted", %{
      conn: conn,
      canvas: canvas,
      alice: alice,
      bob: bob
    } do
      {view, scope} = open_standalone(conn, alice, canvas)
      vote_change_and_comment(view, scope)

      {view, scope} = open_standalone(build_conn(), alice, canvas)
      assert_persisted_for_author(view, scope, alice)

      {view, scope} = open_standalone(build_conn(), bob, canvas)
      assert_seen_by_other(view, scope, alice)

      # The page stays read-only for the document itself.
      assert has_element?(view, ~s|[data-role="canvas-read-only-pill"]|)
    end

    test "a vote cast in chat shows on the standalone page and vice versa", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice,
      bob: bob
    } do
      {chat_view, chat_scope} = open_chat(conn, alice, space, canvas)
      vote(chat_view, chat_scope, "yes")

      {page_view, page_scope} = open_standalone(build_conn(), bob, canvas)
      assert has_element?(page_view, tally(page_scope, "yes", 1))
      vote(page_view, page_scope, "yes")
      assert has_element?(page_view, tally(page_scope, "yes", 2))

      {chat_view, chat_scope} = open_chat(build_conn(), alice, space, canvas)
      assert has_element?(chat_view, tally(chat_scope, "yes", 2))
      assert has_element?(chat_view, selected(chat_scope, "yes"))
    end
  end

  # ── Refusals ──────────────────────────────────────────────────────────────

  describe "who may respond" do
    test "an external member sees tallies with the controls disabled", %{
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {:ok, _} = CanvasResponses.cast_vote({:user, alice.id}, canvas.id, "p1", "yes")
      guest = external_user!(Tenancy.get_org_by_slug!("globex"))
      add_user!(space.id, guest.id)
      node = vote_node("p1", "pricing", "Adopt pricing v2?")

      html =
        render_component(VoteNode,
          id: "vote-guest",
          node: node,
          canvas_id: canvas.id,
          actor: {:user, guest.id}
        )

      doc = LazyHTML.from_fragment(html)
      buttons = LazyHTML.query(doc, ~s|[data-role="canvas-vote-choice"]|)
      assert Enum.count(buttons) == 2
      assert Enum.all?(LazyHTML.attribute(buttons, "disabled"), &(&1 != nil))
      assert [_] = doc |> LazyHTML.query(~s|textarea[disabled]|) |> Enum.to_list()

      assert [_] =
               doc
               |> LazyHTML.query(
                 ~s|[data-role="canvas-vote-tally"][data-choice="yes"][data-count="1"]|
               )
               |> Enum.to_list()
    end

    test "a forged choice the node does not offer writes nothing", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)

      # A choice the node does not offer, sent straight at the component.
      view
      |> element(choice(scope, "yes"))
      |> render_click(%{"choice" => "maybe"})

      assert Repo.aggregate(CanvasResponse, :count) == 0
    end
  end
end
