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
          %{"label" => "Not yet", "value" => "no"},
          %{"label" => "Needs a pilot", "value" => "pilot"}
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

  defp vote_form(scope), do: ~s|#{scope} [data-role="canvas-vote-form"]|

  # The radio group's name carries the component id (unique per copy).
  defp radio(scope), do: "choice-" <> String.trim_leading(scope, "#")

  # Move the local selection: phx-change only, nothing is written.
  defp select(view, scope, value),
    do: view |> form(vote_form(scope), %{radio(scope) => value}) |> render_change()

  # Select, then Save vote.
  defp vote(view, scope, value) do
    select(view, scope, value)
    view |> form(vote_form(scope), %{radio(scope) => value}) |> render_submit()
  end

  # A submit carrying a value the form does not offer, past the form builder.
  defp forge_vote(view, scope, value),
    do: view |> element(vote_form(scope)) |> render_submit(%{radio(scope) => value})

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

      assert doc |> LazyHTML.query(~s|fieldset[disabled] input[type="radio"]|) |> Enum.count() ==
               3

      assert doc |> LazyHTML.query(~s|[data-role="canvas-vote-save"]|) |> Enum.to_list() == []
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

      # A choice the node does not offer, submitted straight at the component.
      forge_vote(view, scope, "maybe")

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
    test "selection alone writes nothing; Save vote writes; the saved line waits for it", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      refute has_element?(view, saved(scope))

      assert has_element?(
               view,
               "#{scope} [data-role=\"canvas-vote-change-hint\"]",
               "Choose an option, then Save vote"
             )

      select(view, scope, "yes")

      assert Repo.aggregate(CanvasResponse, :count) == 0
      assert has_element?(view, selected(scope, "yes"))
      assert has_element?(view, tally(scope, "yes", 0))
      refute has_element?(view, saved(scope))

      assert has_element?(
               view,
               "#{scope} [data-role=\"canvas-vote-pending\"]",
               "Not saved yet: Ship it"
             )

      view |> form(vote_form(scope), %{radio(scope) => "yes"}) |> render_submit()

      assert [%{kind: "vote", choice: "yes"}] = CanvasResponses.list_for_canvas(canvas.id)
      assert has_element?(view, saved(scope), "Your vote:")
      assert has_element?(view, saved(scope), "Ship it")
      assert has_element?(view, saved(scope), "Saved")
      refute has_element?(view, "#{scope} [data-role=\"canvas-vote-pending\"]")

      # A different selection leaves the saved line on the SAVED vote.
      select(view, scope, "no")
      assert has_element?(view, saved(scope), "Ship it")
      refute has_element?(view, saved(scope), "Not yet")

      assert has_element?(
               view,
               "#{scope} [data-role=\"canvas-vote-pending\"]",
               "Not saved yet: Not yet"
             )

      assert [%{choice: "yes"}] = CanvasResponses.list_for_canvas(canvas.id)

      assert has_element?(
               view,
               "#{scope} [role=\"status\"][aria-live=\"polite\"] [data-role=\"canvas-vote-saved\"]"
             )
    end

    test "Save vote is disabled with nothing selected and when the selection is the saved vote",
         %{
           conn: conn,
           space: space,
           canvas: canvas,
           alice: alice
         } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      save = "#{scope} [data-role=\"canvas-vote-save\"]"

      assert has_element?(view, "#{save}[disabled]")
      select(view, scope, "yes")
      refute has_element?(view, "#{save}[disabled]")
      view |> form(vote_form(scope), %{radio(scope) => "yes"}) |> render_submit()
      assert has_element?(view, "#{save}[disabled]")
      select(view, scope, "no")
      refute has_element?(view, "#{save}[disabled]")
      select(view, scope, "yes")
      assert has_element?(view, "#{save}[disabled]")
    end

    test "a refused save keeps the new selection and names the vote still saved", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_standalone(conn, alice, canvas)
      vote(view, scope, "no")
      revoke!(space, alice)

      vote(view, scope, "pilot")

      assert has_element?(
               view,
               vote_error(scope),
               "Couldn't save your vote. Your previous vote (Not yet) is still saved. Try again."
             )

      assert has_element?(view, selected(scope, "pilot"))
      assert has_element?(view, saved(scope), "Not yet")
      refute has_element?(view, saved(scope), "Needs a pilot")
      refute has_element?(view, "#{scope} [data-role=\"canvas-vote-save\"][disabled]")
      assert [%{choice: "no"}] = CanvasResponses.list_for_canvas(canvas.id)

      assert has_element?(
               view,
               "#{scope} [aria-live=\"polite\"] [data-role=\"canvas-vote-error\"]"
             )
    end

    test "a forged choice is refused with the error line and no write", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      vote(view, scope, "yes")
      forge_vote(view, scope, "maybe")

      assert has_element?(view, vote_error(scope), "Your previous vote (Ship it) is still saved")
      assert has_element?(view, saved(scope), "Ship it")
      assert [%{choice: "yes"}] = CanvasResponses.list_for_canvas(canvas.id)
    end
  end

  describe "unsaved input survives a live refresh" do
    test "A's pending selection and draft survive B's vote, and A's Save saves A's choice", %{
      conn: conn,
      canvas: canvas,
      alice: alice,
      bob: bob
    } do
      {a, scope} = open_standalone(conn, alice, canvas)
      {b, b_scope} = open_standalone(build_conn(), bob, canvas)

      vote(a, scope, "no")
      select(a, scope, "pilot")

      a
      |> form("#{scope} [data-role=\"canvas-vote-feedback-form\"]",
        feedback: %{body: "half-written"}
      )
      |> render_change()

      vote(b, b_scope, "yes")

      # The broadcast reaches A's LiveView, whose handle_info queues a
      # send_update; the first render drains the broadcast, the second the update.
      _ = render(a)
      _ = render(a)
      assert has_element?(a, tally(scope, "yes", 1))
      assert has_element?(a, selected(scope, "pilot"))
      assert has_element?(a, "#{scope} input[type=\"radio\"][value=\"pilot\"][checked]")
      assert has_element?(a, saved(scope), "Not yet")
      assert a |> element("#{scope} textarea") |> render() =~ "half-written"

      a |> element(vote_form(scope)) |> render_submit(%{})

      assert has_element?(a, saved(scope), "Needs a pilot")

      assert Enum.sort(Enum.map(CanvasResponses.list_for_canvas(canvas.id), & &1.choice)) ==
               ["pilot", "yes"]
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

  describe "accessibility and structure" do
    test "the choices are native radios in a fieldset whose legend is the title", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      name = radio(scope)

      assert has_element?(view, "#{scope} fieldset legend", "Adopt pricing v2?")

      assert has_element?(
               view,
               ~s|#{scope} fieldset input[type="radio"][name="#{name}"][value="yes"]|
             )

      refute has_element?(view, ~s|#{scope} input[type="radio"][checked]|)

      vote(view, scope, "yes")

      assert has_element?(view, ~s|#{scope} input[type="radio"][value="yes"][checked]|)
      refute has_element?(view, ~s|#{scope} input[type="radio"][value="no"][checked]|)

      # Each radio has a visible label tied to it.
      doc = view |> render() |> LazyHTML.from_fragment()

      for id <-
            doc |> LazyHTML.query(~s|#{scope} input[type="radio"]|) |> LazyHTML.attribute("id") do
        assert [_] = doc |> LazyHTML.query(~s|label[for="#{id}"]|) |> Enum.to_list()
      end

      # Visible focus rings on every control.
      assert view |> element(choice(scope, "yes")) |> render() =~ "has-[:focus-visible]:outline-2"
      assert view |> element("#{scope} textarea") |> render() =~ "focus-visible:outline-2"
    end

    test "the vote and feedback forms are siblings, and two rendered copies share no id", %{
      conn: conn,
      space: space,
      canvas: canvas,
      alice: alice
    } do
      {view, scope} = open_chat(conn, alice, space, canvas)
      doc = view |> render() |> LazyHTML.from_fragment()

      # Chat renders the open canvas twice (desktop panel, mobile overlay).
      copies = doc |> LazyHTML.query(~s|[data-role="canvas-vote"][data-proposal-key="pricing"]|)
      assert Enum.count(copies) >= 2

      ids = doc |> LazyHTML.query("[id]") |> LazyHTML.attribute("id")
      assert ids -- Enum.uniq(ids) == []

      names =
        copies
        |> LazyHTML.query(~s|input[type="radio"]|)
        |> LazyHTML.attribute("name")
        |> Enum.uniq()

      assert length(names) == Enum.count(copies)

      assert doc |> LazyHTML.query("form form") |> Enum.to_list() == []

      assert [_] =
               doc
               |> LazyHTML.query(~s|#{scope} > form[data-role="canvas-vote-form"]|)
               |> Enum.to_list()
    end
  end
end
