defmodule PlatformWeb.ChatLive.AiDisclosureUITest do
  @moduledoc """
  The first-use AI disclosure in chat (task 01a1934d stage 5, App Store
  guideline 5.1.2(i)): a person's first message that can reach an agent is
  held behind the sheet; Continue records consent for the install and sends
  it; Not now sends nothing; people-only messages are never held.
  """
  use PlatformWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.AiDisclosure
  alias Platform.Chat.Message
  alias Platform.Repo

  defp user!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "ai-ui-#{label}-#{n}",
        email: "ai-ui-#{label}-#{n}@example.com",
        name: "#{String.capitalize(label)} #{n}"
      })

    user
  end

  defp join!(space, type, id, name) do
    {:ok, p} =
      Chat.add_participant(space.id, %{
        participant_type: type,
        participant_id: id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp space!(label) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{name: "#{label} #{n}", slug: "ai-ui-#{label}-#{n}", kind: "channel"})

    space
  end

  defp texts(space) do
    Repo.all(
      from(m in Message,
        where: m.space_id == ^space.id and is_nil(m.thread_id),
        order_by: m.inserted_at,
        select: m.content
      )
    )
  end

  setup %{conn: conn} do
    n = System.unique_integer([:positive])
    viewer = user!("viewer")
    agent = Repo.insert!(%Agent{slug: "ai-ui-agent-#{n}", name: "Helper #{n}", status: "active"})

    agent_space = space!("agents")
    pv = join!(agent_space, "user", viewer.id, viewer.name)
    join!(agent_space, "agent", agent.id, agent.name)

    people_space = space!("people")
    join!(people_space, "user", viewer.id, viewer.name)

    %{
      conn: init_test_session(conn, current_user_id: viewer.id),
      viewer: viewer,
      agent: agent,
      agent_space: agent_space,
      people_space: people_space,
      pv: pv
    }
  end

  # A bearer for the app API, as the share sheet and Siri hold one.
  defp app_token!(user) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    {:ok, code} = Platform.Mobile.issue_exchange_code(user, challenge)

    {:ok, %{token: token}} =
      Platform.Mobile.exchange_code(code, verifier, %{app_install_id: "install-1"})

    token
  end

  defp send_text(view, text),
    do: view |> form("#compose-form", compose: %{text: text}) |> render_submit()

  test "a first message to a space with an agent is held behind the disclosure",
       %{conn: conn, agent_space: space, viewer: viewer} do
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")
    refute has_element?(view, "#ai-disclosure-sheet")

    send_text(view, "hello agent")

    assert has_element?(view, "#ai-disclosure-sheet")

    copy = view |> element(~s([data-role="ai-disclosure-copy"])) |> render()

    assert copy =~
             "Agents on this server may send what you write to them to AI providers chosen by the server&#39;s operator."

    assert copy =~
             "If the maker of this app hosts this server, or if its agents use Burrow credits, what you write passes through the maker&#39;s systems."

    refute copy =~ "receives none of it"
    assert copy =~ "You can use the app without agents."

    assert texts(space) == []
    refute AiDisclosure.acknowledged?(viewer.id)
  end

  test "Continue records consent, closes the sheet and asks the composer to send again",
       %{conn: conn, agent_space: space, viewer: viewer} do
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")
    send_text(view, "hello agent")

    view |> element(~s([data-role="ai-disclosure-continue"])) |> render_click()

    assert_push_event(view, "ai_disclosure_resubmit", %{form: "compose-form"})
    refute has_element?(view, "#ai-disclosure-sheet")
    assert AiDisclosure.acknowledged?(viewer.id)

    # The browser resubmits the form it still holds; now it goes through.
    send_text(view, "hello agent")
    assert texts(space) == ["hello agent"]
    refute has_element?(view, "#ai-disclosure-sheet")
  end

  test "Not now sends nothing and records nothing", %{
    conn: conn,
    agent_space: space,
    viewer: viewer
  } do
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")
    send_text(view, "hello agent")

    view |> element(~s([data-role="ai-disclosure-cancel"])) |> render_click()

    refute has_element?(view, "#ai-disclosure-sheet")
    assert texts(space) == []
    refute AiDisclosure.acknowledged?(viewer.id)

    # Asked again on the next try.
    send_text(view, "hello again")
    assert has_element?(view, "#ai-disclosure-sheet")
  end

  test "a person who already consented on this install is never asked",
       %{conn: conn, agent_space: space, viewer: viewer} do
    {:ok, _} = AiDisclosure.acknowledge(viewer.id)
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")

    send_text(view, "straight through")

    refute has_element?(view, "#ai-disclosure-sheet")
    assert texts(space) == ["straight through"]
  end

  # Task 01a2a93b: Continue was pressed under a sentence that was not true
  # on every server, so everyone is asked once more.
  test "a person with only the old consent sees the notice once, and not again",
       %{conn: conn, agent_space: space} do
    viewer = Platform.ExternalUserFixtures.old_consent_user!()
    join!(space, "user", viewer.id, viewer.name)
    conn = init_test_session(conn, current_user_id: viewer.id)

    {:ok, view, _} = live(conn, "/chat/#{space.slug}")
    send_text(view, "hello agent")
    assert has_element?(view, "#ai-disclosure-sheet")
    assert texts(space) == []

    view |> element(~s([data-role="ai-disclosure-continue"])) |> render_click()
    send_text(view, "hello agent")
    assert texts(space) == ["hello agent"]

    {:ok, again, _} = live(conn, "/chat/#{space.slug}")
    send_text(again, "hello again")
    refute has_element?(again, "#ai-disclosure-sheet")
    assert texts(space) == ["hello agent", "hello again"]
  end

  test "the share sheet's route is refused with only the old consent and goes through after Continue in the chat",
       %{conn: conn, agent_space: space} do
    viewer = Platform.ExternalUserFixtures.old_consent_user!()
    join!(space, "user", viewer.id, viewer.name)
    token = app_token!(viewer)

    share = fn path, params ->
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/api/app/spaces/#{space.id}/#{path}", params)
    end

    item = %{"text" => "a shared link"}

    large = %{
      "filename" => "a.bin",
      "content_type" => "application/octet-stream",
      "byte_size" => 10
    }

    # The code the iPhone app turns into "Open Burrow to continue. ...".
    refused = %{"error" => "ai_disclosure_required"}
    assert json_response(share.("messages", item), 403) == refused
    assert json_response(share.("uploads", large), 403) == refused
    assert texts(space) == []

    {:ok, view, _} =
      conn |> init_test_session(current_user_id: viewer.id) |> live("/chat/#{space.slug}")

    send_text(view, "hello agent")
    view |> element(~s([data-role="ai-disclosure-continue"])) |> render_click()

    assert %{"message" => %{"id" => _}} = json_response(share.("messages", item), 201)
    assert json_response(share.("uploads", large), 201)
    assert "a shared link" in texts(space)
  end

  test "consent given on another device after mount is honoured",
       %{conn: conn, agent_space: space, viewer: viewer} do
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")
    {:ok, _} = AiDisclosure.acknowledge(viewer.id)

    send_text(view, "from the second device")

    refute has_element?(view, "#ai-disclosure-sheet")
    assert texts(space) == ["from the second device"]
  end

  test "a people-only space is never held", %{conn: conn, people_space: space} do
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")

    send_text(view, "just people")

    refute has_element?(view, "#ai-disclosure-sheet")
    assert texts(space) == ["just people"]
  end

  test "mentioning an agent in a people-only space is held",
       %{conn: conn, people_space: space, agent: agent} do
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")

    send_text(view, "@[#{agent.name}] please join")

    assert has_element?(view, "#ai-disclosure-sheet")
    assert texts(space) == []
  end

  test "a held thread reply is posted on Continue",
       %{conn: conn, agent_space: space, pv: pv, viewer: viewer} do
    {:ok, root} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: pv.id,
        content_type: "text",
        content: "root"
      })

    # Posting the root directly does not consent; the reply is the first send.
    refute AiDisclosure.acknowledged?(viewer.id)
    {:ok, view, _} = live(conn, "/chat/#{space.slug}")

    params = %{"inline_thread_compose" => %{"text" => "thread reply", "message_id" => root.id}}
    render_submit(view, "send_inline_thread_message", params)

    assert has_element?(view, "#ai-disclosure-sheet")

    replies = fn ->
      Repo.all(from(m in Message, where: not is_nil(m.thread_id), select: m.content))
    end

    assert replies.() == []

    view |> element(~s([data-role="ai-disclosure-continue"])) |> render_click()

    assert replies.() == ["thread reply"]
    assert AiDisclosure.acknowledged?(viewer.id)
  end
end
