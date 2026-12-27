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
  alias Platform.Chat.Participant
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
        "feedback_help" => "Why?"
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

      # The pill says what this viewer can do here.
      assert has_element?(
               view,
               ~s|[data-role="canvas-read-only-pill"][data-responses-open="true"]|,
               "Voting and feedback enabled"
             )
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

  # ── UX review: labels, saved state, errors, accessibility ─────────────────

  # Revoke a member's grant without a broadcast, so the open page keeps the
  # canvas on screen and the next write is refused by the server.
  defp revoke!(space, user) do
    import Ecto.Query

    Repo.delete_all(
      from(p in Participant,
        where: p.space_id == ^space.id and p.participant_id == ^user.id
      )
    )
  end

  defp saved(scope), do: ~s|#{scope} [data-role="canvas-vote-saved"]|
  defp vote_error(scope), do: ~s|#{scope} [data-role="canvas-vote-error"]|

  describe "the standalone page label" do
    test "says voting is open on a canvas with a vote node the viewer may answer", %{
      conn: conn,
      canvas: canvas,
      alice: alice
    } do
      {view, _scope} = open_standalone(conn, alice, canvas)

      assert has_element?(
               view,
               ~s|[data-role="canvas-read-only-pill"][data-responses-open="true"]|,
               "Voting and feedback enabled"
             )

      refute has_element?(view, ~s|[data-role="canvas-read-only-pill"]|, "Read only")
    end

    test "stays Read only on a canvas with no vote node", %{
      conn: conn,
      space: space,
      alice: alice
    } do
      author = add_user!(space.id, create_user!().id)

      {:ok, plain} =
        Chat.create_canvas(%{
          "space_id" => space.id,
          "created_by" => author.id,
          "title" => "Plain",
          "document" => %{
            "version" => 1,
            "revision" => 1,
            "root" => %{"id" => "h", "type" => "heading", "props" => %{"value" => "Hi"}},
            "theme" => %{},
            "bindings" => %{},
            "meta" => %{}
          }
        })

      {:ok, view, _html} = live(login(conn, alice.id), ~p"/canvases/#{plain.id}")

      assert has_element?(
               view,
               ~s|[data-role="canvas-read-only-pill"][data-responses-open="false"]|,
               "Read only"
             )
    end
  end

  describe "the saved state" do
    test "the Saved line appears only once the server has confirmed the vote", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      refute has_element?(view, saved(scope))
      refute has_element?(view, "#{scope} [data-role=\"canvas-vote-change-hint\"]")

      # The click carries the node as its loading target, and the Saved line
      # hides under that loading class, so it is never shown mid-request.
      button = view |> element(choice(scope, "yes")) |> render()
      assert button =~ "loading"
      assert view |> element(choice(scope, "yes")) |> render() =~ String.trim_leading(scope, "#")

      vote(view, scope, "yes")

      assert has_element?(view, saved(scope), "Your vote:")
      assert has_element?(view, saved(scope), "Ship it")
      assert has_element?(view, saved(scope), "Saved")
      assert view |> element(saved(scope)) |> render() =~ "phx-click-loading:hidden"

      assert has_element?(
               view,
               "#{scope} [data-role=\"canvas-vote-change-hint\"]",
               "Select another option to change your vote"
             )

      # It sits in a polite live region that is always present.
      assert has_element?(
               view,
               "#{scope} [role=\"status\"][aria-live=\"polite\"] [data-role=\"canvas-vote-saved\"]"
             )
    end

    test "a refused vote shows the error line, never Saved, and keeps the previous choice", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      vote(view, scope, "yes")
      assert has_element?(view, saved(scope))

      # A choice the node does not offer is refused by the server.
      view |> element(choice(scope, "no")) |> render_click(%{"choice" => "maybe"})

      assert has_element?(view, vote_error(scope), "Couldn't save your vote. Try again.")
      refute has_element?(view, saved(scope))
      assert has_element?(view, selected(scope, "yes"))
      assert has_element?(view, tally(scope, "yes", 1))

      assert has_element?(
               view,
               "#{scope} [aria-live=\"polite\"] [data-role=\"canvas-vote-error\"]"
             )

      # The next confirmed vote clears the error.
      vote(view, scope, "no")
      refute has_element?(view, vote_error(scope))
      assert has_element?(view, saved(scope), "Not yet")
    end

    test "a vote refused for lost access shows the error and keeps the previous choice", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_standalone(conn, alice, canvas)
      vote(view, scope, "yes")
      revoke!(space, alice)

      vote(view, scope, "no")

      assert has_element?(view, vote_error(scope), "Couldn't save your vote. Try again.")
      refute has_element?(view, saved(scope))
      assert has_element?(view, selected(scope, "yes"))
      assert [%{choice: "yes"}] = CanvasResponses.list_for_canvas(canvas.id)
    end
  end

  describe "the feedback box" do
    test "has a real label tied to the textarea, helper text and the visibility line", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      doc = view |> render() |> LazyHTML.from_fragment()

      [textarea_id] =
        doc |> LazyHTML.query("#{scope} textarea") |> LazyHTML.attribute("id")

      assert [_] =
               doc |> LazyHTML.query(~s|#{scope} label[for="#{textarea_id}"]|) |> Enum.to_list()

      assert doc
             |> LazyHTML.query(~s|#{scope} label[for="#{textarea_id}"]|)
             |> LazyHTML.text() =~ "Feedback"

      [described_by] =
        doc |> LazyHTML.query("#{scope} textarea") |> LazyHTML.attribute("aria-describedby")

      for id <- String.split(described_by) do
        assert [_] = doc |> LazyHTML.query("##{id}") |> Enum.to_list()
      end

      assert has_element?(view, "#{scope} [data-role=\"canvas-vote-feedback-help\"]", "Why?")

      assert has_element?(
               view,
               "#{scope} [data-role=\"canvas-vote-feedback-visibility\"]",
               "Everyone who can open this canvas sees your name and feedback, and agents can read it."
             )

      assert has_element?(
               view,
               "#{scope} [data-role=\"canvas-vote-feedback-submit\"]",
               "Send feedback"
             )

      refute view |> element("#{scope} textarea") |> render() =~ "placeholder="
    end

    test "a failed send keeps the typed text and says what to do", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_standalone(conn, alice, canvas)
      revoke!(space, alice)

      leave_feedback(view, scope, "Please keep this text")

      assert has_element?(
               view,
               "#{scope} [data-role=\"canvas-vote-feedback-error\"]",
               "Couldn't send your feedback. Your text is kept; try again."
             )

      assert view |> element("#{scope} textarea") |> render() =~ "Please keep this text"
      assert feedback_bodies(view, scope) == []

      assert has_element?(
               view,
               "#{scope} [aria-live=\"polite\"] [data-role=\"canvas-vote-feedback-error\"]"
             )
    end
  end

  describe "accessibility" do
    test "the choices are a labelled radio group with aria-checked on the chosen one", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)

      group =
        ~s|#{scope} [role="radiogroup"][aria-labelledby="#{String.trim_leading(scope, "#")}-title"]|

      assert has_element?(view, group)
      assert has_element?(view, "#{scope}-title", "Adopt pricing v2?")

      assert has_element?(
               view,
               ~s|#{group} [role="radio"][aria-checked="false"][data-choice="yes"]|
             )

      vote(view, scope, "yes")

      assert has_element?(
               view,
               ~s|#{group} [role="radio"][aria-checked="true"][data-choice="yes"]|
             )

      assert has_element?(
               view,
               ~s|#{group} [role="radio"][aria-checked="false"][data-choice="no"]|
             )

      # Every interactive control shows a visible focus ring.
      for value <- ~w(yes no) do
        assert view |> element(choice(scope, value)) |> render() =~ "focus-visible:outline-2"
      end

      assert view |> element("#{scope} textarea") |> render() =~ "focus-visible:outline-2"
    end
  end
end
