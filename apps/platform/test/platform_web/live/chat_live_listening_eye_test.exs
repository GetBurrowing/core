defmodule PlatformWeb.ChatLiveListeningEyeTest do
  @moduledoc """
  Render coverage for the header listening eye (task 01a270ac stage 2): the
  button next to the channel name, on the phone (`lg:hidden` block) and on
  desktop (`data-role="main-head"`), plus its caption in both subtitles.

  Which agent the eye names is `AgentsSheetHooks.listening_eye/3`, unit-tested
  in `agents_sheet_hooks_test.exs`. This file proves the hook assigns it, the
  header renders it with the design canvas's copy and tokens, and both
  broadcasts (`{:agent_attention_changed, _}` and `{:active_agent_changed, _, _}`)
  refresh it without a remount. Clicks are stage 3.
  """

  use PlatformWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.ActiveAgentStore
  alias Platform.Chat.AttentionRouter
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Repo

  # The agent side of a routed @mention, stubbed the way
  # `attention_router_test.exs` stubs it: no model call leaves the test.
  defmodule StubAgentChat do
    def chat(message, _opts), do: {:ok, %{content: "stub: #{message}", model: "stub", usage: %{}}}
  end

  @eye "[data-role=listening-eye]"
  @phone "[class~='lg:hidden'] #listening-eye-phone"
  @desktop "[data-role=main-head] #listening-eye-desktop"
  @conversation Path.expand(
                  "../../../lib/platform_web/live/chat/partials/conversation.ex",
                  __DIR__
                )

  defp insert_user(tag) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "listening_eye_#{tag}_#{n}@example.com",
      name: "Listening Eye #{tag}",
      oidc_sub: "oidc-listening-eye-#{tag}-#{n}"
    })
  end

  defp insert_agent(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Agent{
      slug: "listening-eye-#{n}",
      name: name,
      color: "teal",
      status: "active",
      model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
    })
  end

  defp create_space(kind) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{
        name: "Listening Eye #{n}",
        slug: "listening-eye-#{kind}-#{n}",
        kind: kind
      })

    space
  end

  defp add_user(space, user) do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp add_agent(space, name) do
    agent = insert_agent(name)

    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: agent.id,
        display_name: agent.name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  # The per-space TaskRouter participant shape (`ExecutionSpace`), inserted
  # directly so the test does not depend on the orchestration context.
  defp add_system(space) do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "system",
        participant_id: Ecto.UUID.generate(),
        display_name: "System",
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp live_at(conn, user, space) do
    conn = init_test_session(conn, current_user_id: user.id)

    {:ok, view, _html} =
      case live(conn, ~p"/chat/#{space.slug}") do
        {:error, {:live_redirect, %{to: redirect}}} -> live(conn, redirect)
        ok -> ok
      end

    view
  end

  # A space of `kind` with one member and the named agents.
  defp seeded(conn, kind, agent_names) do
    user = insert_user("member")
    space = create_space(kind)
    add_user(space, user)
    agents = Enum.map(agent_names, &add_agent(space, &1))
    %{user: user, space: space, agents: agents, conn: conn}
  end

  defp remembered(space, participant) do
    ActiveAgentStore.set_active(space.id, participant.id)
    ActiveAgentStore.clear_active(space.id)
  end

  defp q(view, selector),
    do: view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp count(view, selector), do: view |> q(selector) |> Enum.count()
  defp attr(view, selector, name), do: view |> q(selector) |> LazyHTML.attribute(name)

  defp text(view, selector),
    do: view |> q(selector) |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

  defp set(words), do: words |> String.split() |> MapSet.new()

  defp span_classes(node),
    do: node |> LazyHTML.attribute("class") |> List.first("") |> String.split() |> MapSet.new()

  defp classes(view, selector) do
    [cls] = attr(view, selector, "class")
    cls |> String.split() |> MapSet.new()
  end

  # The caption's words are sibling spans spaced by margin (whitespace between
  # flex items does not render), so read them span by span.
  defp words(view, selector) do
    view
    |> q(selector <> " > span")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    |> Enum.join(" ")
  end

  defp phone_caption(view),
    do: words(view, "[data-role=space-title-subtitle] [data-role=listening-eye-caption]")

  defp desktop_caption(view),
    do: words(view, "[data-role=chat-subtitle] [data-role=listening-eye-caption]")

  describe "when the eye shows" do
    test "no agent -> no eye", %{conn: conn} do
      %{user: user, space: space} = seeded(conn, "channel", [])
      view = live_at(conn, user, space)

      # Positive control: the header itself rendered.
      assert has_element?(view, "#chat-title")
      refute has_element?(view, @eye)
      refute has_element?(view, "[data-role=listening-eye-caption]")
    end

    test "one-to-one agent DM -> no eye", %{conn: conn} do
      %{user: user, space: space} = seeded(conn, "dm", ["Ada"])
      view = live_at(conn, user, space)

      assert has_element?(view, "[data-role=space-title]")
      refute has_element?(view, @eye)
      refute has_element?(view, "[data-role=listening-eye-caption]")
    end

    # The per-space TaskRouter participant is a "system" row; production showed
    # a one-to-one DM carrying one, and the eye rendered there.
    test "one-to-one agent DM with a system participant -> no eye", %{conn: conn} do
      %{user: user, space: space} = seeded(conn, "dm", ["Ada"])
      add_system(space)

      types = space.id |> Chat.list_participants() |> Enum.map(& &1.participant_type)
      assert Enum.sort(types) == ["agent", "system", "user"]

      view = live_at(conn, user, space)

      assert has_element?(view, "[data-role=space-title]")
      assert has_element?(view, "[data-role=main-head]")
      assert count(view, @eye) == 0
      assert count(view, @phone) == 0
      assert count(view, @desktop) == 0
      refute has_element?(view, "[data-role=listening-eye-caption]")
    end

    test "DM with two distinct humans and one agent -> eye", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "dm", ["Ada"])
      add_user(space, insert_user("second"))
      view = live_at(conn, user, space)

      assert count(view, @eye) == 2
      assert count(view, @phone) == 1
      assert count(view, @desktop) == 1
      assert attr(view, @eye, "phx-value-participant_id") == [ada.id, ada.id]
    end

    test "channel with one human and one agent -> eye", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)

      assert count(view, @eye) == 2
      assert attr(view, @eye, "phx-value-participant_id") == [ada.id, ada.id]
    end

    test "group DM with two people and an agent -> eye", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "group", ["Ada"])
      add_user(space, insert_user("second"))
      view = live_at(conn, user, space)

      assert count(view, @eye) == 2
      assert attr(view, @eye, "phx-value-participant_id") == [ada.id, ada.id]
    end

    test "master switch off -> no eye", %{conn: conn} do
      %{user: user, space: space} = seeded(conn, "channel", ["Ada"])
      {:ok, _} = Chat.set_agents_awake({:user, user.id}, space.id, false)
      view = live_at(conn, user, space)

      assert has_element?(view, "#chat-title")
      refute has_element?(view, @eye)
      refute has_element?(view, "[data-role=listening-eye-caption]")
    end

    test "two agents, none active -> no eye", %{conn: conn} do
      %{user: user, space: space} = seeded(conn, "channel", ["Ada", "Bo"])
      view = live_at(conn, user, space)

      assert has_element?(view, "#chat-title")
      refute has_element?(view, @eye)
    end
  end

  describe "what the eye says" do
    test "one listening agent -> open eye in phone and desktop markup", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)

      assert count(view, @eye) == 2
      assert count(view, @phone) == 1
      assert count(view, @desktop) == 1

      # Phone: a sibling of the title button, never inside it.
      assert count(view, "[data-role=space-title] #{@eye}") == 0

      for sel <- [@phone, @desktop] do
        assert attr(view, sel, "data-eye-state") == ["open"]
        assert attr(view, sel, "type") == ["button"]
        assert attr(view, sel, "phx-click") == ["listening_eye_toggle"]
        assert attr(view, sel, "phx-value-participant_id") == [ada.id]
        assert attr(view, sel, "aria-pressed") == ["false"]
        assert attr(view, sel, "aria-label") == ["Ada is listening. Click to talk to people only"]
        assert attr(view, sel, "title") == ["Ada is listening. Click to talk to people only"]
        assert count(view, "#{sel} .hero-eye") == 1
        assert count(view, "#{sel} .hero-eye-slash") == 0
        [classes] = attr(view, sel, "class")
        assert "text-primary" in String.split(classes)
        assert "shrink-0" in String.split(classes)
      end

      assert phone_caption(view) == "· Ada listening"
      assert desktop_caption(view) == "· Ada listening"
      assert attr(view, "[data-role=listening-eye-caption]", "aria-hidden") == ["true", "true"]
      # The existing subtitle text is still there, ahead of the caption.
      for sub <- ["[data-role=space-title-subtitle]", "[data-role=chat-subtitle]"] do
        assert text(view, "#{sub} > span:first-child") =~ ~r/^\d+ (person|people)$/
        assert count(view, "#{sub} > [data-role=listening-eye-caption]:last-child") == 1
      end
    end

    test "silenced target with another agent awake -> slashed eye and E2b caption", %{
      conn: conn
    } do
      %{user: user, space: space, agents: [ada, bo]} = seeded(conn, "channel", ["Ada", "Bo"])
      remembered(space, bo)
      {:ok, _} = Chat.set_agent_silenced({:user, user.id}, space.id, bo.id, true)
      view = live_at(conn, user, space)

      assert count(view, @eye) == 2

      for sel <- [@phone, @desktop] do
        assert attr(view, sel, "data-eye-state") == ["slashed"]
        assert attr(view, sel, "phx-value-participant_id") == [bo.id]
        assert attr(view, sel, "aria-pressed") == ["true"]
        assert attr(view, sel, "aria-label") == ["Bo is silenced. Click to let it listen"]

        assert attr(view, sel, "title") == [
                 "Bo is silenced. Click to let it listen\nStill answers @Bo.\nAda is still listening."
               ]

        assert count(view, "#{sel} .hero-eye-slash") == 1
        [classes] = attr(view, sel, "class")
        assert "text-secondary" in String.split(classes)
        refute "text-primary" in String.split(classes)
      end

      refute ada.id in attr(view, @eye, "phx-value-participant_id")
      assert phone_caption(view) == "Bo silenced · Ada listening"
      assert desktop_caption(view) == "· Bo silenced · Ada listening"
    end

    # Stage 4: at 320px the E2b caption clipped its last state word. Layout
    # cannot be measured here, so this pins the class contract the CDP check
    # at 320px measured: in E2b the phone prefix steps aside and the caption
    # keeps its width; state words never shrink; only names truncate.
    test "phone E2b: the prefix steps aside so both state words stay whole", %{conn: conn} do
      %{user: user, space: space, agents: [_alpha, zed]} =
        seeded(conn, "channel", ["Alpha", "Zed"])

      remembered(space, zed)
      {:ok, _} = Chat.set_agent_silenced({:user, user.id}, space.id, zed.id, true)
      view = live_at(conn, user, space)

      phone = "[data-role=space-title-subtitle]"
      cap = "#{phone} > [data-role=listening-eye-caption]"

      assert "hidden" in classes(view, "#{phone} > span:first-child")

      assert MapSet.subset?(set("shrink-0 max-w-full overflow-hidden"), classes(view, cap))

      spans =
        view
        |> q("#{cap} > span")
        |> Enum.map(&{LazyHTML.text(&1) |> String.trim(), span_classes(&1)})

      assert Enum.map(spans, &elem(&1, 0)) == ["Zed", "silenced", "·", "Alpha", "listening"]

      for {text, cls} <- spans do
        if text in ["Zed", "Alpha"] do
          assert "truncate" in cls and "shrink-0" not in cls
        else
          assert "shrink-0" in cls and "truncate" not in cls
        end
      end

      # Desktop is unchanged: its prefix truncates and its caption may shrink.
      assert "min-w-0" in classes(
               view,
               "[data-role=chat-subtitle] > [data-role=listening-eye-caption]"
             )
    end

    test "phone E1: the prefix stays whole and the caption gives way", %{conn: conn} do
      %{user: user, space: space} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)

      phone = "[data-role=space-title-subtitle]"
      assert "shrink-0" in classes(view, "#{phone} > span:first-child")
      assert "min-w-0" in classes(view, "#{phone} > [data-role=listening-eye-caption]")
      refute "max-w-full" in classes(view, "#{phone} > [data-role=listening-eye-caption]")
    end

    test "more than one other agent listening reads as a count", %{conn: conn} do
      %{user: user, space: space, agents: [_ada, bo, _cy]} =
        seeded(conn, "channel", ["Ada", "Bo", "Cy"])

      remembered(space, bo)
      {:ok, _} = Chat.set_agent_silenced({:user, user.id}, space.id, bo.id, true)
      view = live_at(conn, user, space)

      assert phone_caption(view) == "Bo silenced · 2 others listening"
    end
  end

  describe "live updates" do
    test "second session updates live on agent_attention_changed", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      other = insert_user("other")
      add_user(space, other)
      view = live_at(conn, other, space)

      assert attr(view, @desktop, "data-eye-state") == ["open"]

      {:ok, _} = Chat.set_agent_silenced({:user, user.id}, space.id, ada.id, true)

      assert attr(view, @desktop, "data-eye-state") == ["slashed"]
      assert attr(view, @phone, "data-eye-state") == ["slashed"]
      assert phone_caption(view) == "· Ada silenced"
    end

    test "eye follows active_agent_changed", %{conn: conn} do
      %{user: user, space: space, agents: [ada, bo]} = seeded(conn, "channel", ["Ada", "Bo"])
      remembered(space, ada)
      view = live_at(conn, user, space)

      assert attr(view, @desktop, "phx-value-participant_id") == [ada.id]

      ActiveAgentStore.set_active(space.id, bo.id)

      assert attr(view, @eye, "phx-value-participant_id") == [bo.id, bo.id]
      assert desktop_caption(view) == "· Bo listening"
      ActiveAgentStore.clear_active(space.id)
    end
  end

  describe "live updates in a one-to-one DM with a system participant" do
    test "stays eyeless after agent_attention_changed and active_agent_changed", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "dm", ["Ada"])
      add_system(space)
      view = live_at(conn, user, space)

      assert has_element?(view, "[data-role=space-title]")
      assert count(view, @eye) == 0

      # {:agent_attention_changed, _}
      {:ok, _} = Chat.set_agent_silenced({:user, user.id}, space.id, ada.id, true)
      assert silenced_in_attention?(view, ada)
      assert count(view, @eye) == 0

      {:ok, _} = Chat.set_agent_silenced({:user, user.id}, space.id, ada.id, false)
      refute silenced_in_attention?(view, ada)
      assert count(view, @eye) == 0

      # {:active_agent_changed, _, _}
      ActiveAgentStore.set_active(space.id, ada.id)
      assert count(view, @eye) == 0
      assert count(view, @phone) == 0
      assert count(view, @desktop) == 0
      ActiveAgentStore.clear_active(space.id)
      assert count(view, @eye) == 0
    end
  end

  # Positive control for the broadcast path: the LiveView's own attention
  # assign moved, so the handler ran and recomputed the eye.
  defp silenced_in_attention?(view, participant) do
    _ = render(view)

    :sys.get_state(view.pid).socket.assigns.agent_attention.agents
    |> Enum.find(&(&1.participant_id == participant.id))
    |> Map.fetch!(:silenced)
  end

  # ── Stage 3: the click ───────────────────────────────────────────────

  defp silenced?(participant), do: Repo.get!(Participant, participant.id).silenced
  defp flash(view), do: :sys.get_state(view.pid).socket.assigns.flash

  defp click_eye(view), do: view |> element("#listening-eye-desktop") |> render_click()

  # Mirrors `attention_router_test.exs`'s setup: a sync stub dispatch and a
  # router allowed into this test's sandbox.
  defp start_router! do
    for {key, value} <- [chat_agent_module: StubAgentChat, chat_agent_dispatch_mode: :sync] do
      previous = Application.get_env(:platform, key)
      Application.put_env(:platform, key, value)
      on_exit(fn -> Application.put_env(:platform, key, previous) end)
    end

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), router)
  end

  describe "the click" do
    test "click silences the eye's agent: DB silenced, slashed eye, flash", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)

      click_eye(view)

      assert silenced?(ada)

      for sel <- [@phone, @desktop] do
        assert attr(view, sel, "data-eye-state") == ["slashed"]
        assert attr(view, sel, "aria-pressed") == ["true"]
        assert attr(view, sel, "aria-label") == ["Ada is silenced. Click to let it listen"]
      end

      assert flash(view)["info"] == "Ada silenced"
    end

    test "click again un-silences: DB false, open eye, flash listening again", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)

      click_eye(view)
      assert silenced?(ada)
      click_eye(view)

      refute silenced?(ada)
      assert attr(view, @eye, "data-eye-state") == ["open", "open"]
      assert attr(view, @desktop, "aria-pressed") == ["false"]
      assert flash(view)["info"] == "Ada listening again"
    end

    test "two agents: click silences the last active agent, not the first by name", %{
      conn: conn
    } do
      %{user: user, space: space, agents: [first, last]} =
        seeded(conn, "channel", ["Archivist", "Zephyr"])

      remembered(space, last)
      view = live_at(conn, user, space)

      click_eye(view)

      assert silenced?(last)
      refute silenced?(first)
      assert attr(view, @desktop, "phx-value-participant_id") == [last.id]
      assert flash(view)["info"] == "Zephyr silenced"
    end

    test "click acts on the agent drawn, not a newly arrived target", %{conn: conn} do
      %{user: user, space: space, agents: [a, b]} = seeded(conn, "channel", ["Ada", "Bo"])
      remembered(space, a)
      view = live_at(conn, user, space)
      assert attr(view, @desktop, "phx-value-participant_id") == [a.id]

      # B arrives as the target; the click that was already aimed at A lands.
      ActiveAgentStore.set_active(space.id, b.id)
      render_hook(view, "listening_eye_toggle", %{"participant_id" => a.id})

      assert silenced?(a)
      refute silenced?(b)
      assert flash(view)["info"] == "Ada silenced"
      ActiveAgentStore.clear_active(space.id)
    end

    test "silence survives a remount", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)
      click_eye(view)

      again = live_at(build_conn(), user, space)

      assert silenced?(ada)
      assert attr(again, @eye, "data-eye-state") == ["slashed", "slashed"]
    end

    test "silenced agent still receives an @mention", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      Chat.add_space_agent(space.id, ada.participant_id, role: "member")
      start_router!()
      view = live_at(conn, user, space)
      click_eye(view)
      assert silenced?(ada)

      author = Repo.get_by!(Participant, space_id: space.id, participant_id: user.id)
      ada_id = ada.id

      {:ok, mention} =
        %Message{}
        |> Message.changeset(%{
          space_id: space.id,
          participant_id: author.id,
          content_type: "text",
          content: "hey @[Ada] one question"
        })
        |> Repo.insert()

      assert {:ok, [%{participant_id: ^ada_id, reason: :mention}]} =
               AttentionRouter.route(mention)

      :ok = GenServer.call(AttentionRouter, :__drain__)

      # The mention is the mention working, not the silence ending.
      assert silenced?(ada)
      assert attr(view, @desktop, "data-eye-state") == ["slashed"]
    end

    test "unauthorized viewer cannot toggle", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)
      assert has_element?(view, @desktop)

      # Archived after the eye rendered: the writer refuses with :space_archived.
      {:ok, _} = Chat.archive_space(Repo.get!(Space, space.id))
      render_hook(view, "listening_eye_toggle", %{"participant_id" => ada.id})

      refute silenced?(ada)
      assert flash(view)["error"] == "You can't change who listens in this space."
      refute flash(view)["info"]
    end

    test "forged participant id from another space changes nothing", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      other = create_space("channel")
      add_user(other, user)
      foreign = add_agent(other, "Foreign")
      view = live_at(conn, user, space)

      render_hook(view, "listening_eye_toggle", %{
        "participant_id" => foreign.id,
        "space_id" => other.id
      })

      refute silenced?(foreign)
      refute silenced?(ada)
      assert flash(view)["error"] == "Could not change that"
    end

    test "a click with no participant id is refused", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)

      render_hook(view, "listening_eye_toggle", %{})

      refute silenced?(ada)
      assert flash(view)["error"] == "Could not change that"
    end

    test "control: the Agents sheet switch still works and moves the eye", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      view = live_at(conn, user, space)
      render_click(view, "details_open", %{"page" => "space"})
      view |> element("#details-panel [data-role='details-agents']") |> render_click()

      view
      |> element(
        "#agents-sheet [data-role='agent-silence-switch'][phx-value-participant_id='#{ada.id}']"
      )
      |> render_click()

      assert silenced?(ada)
      assert attr(view, @eye, "data-eye-state") == ["slashed", "slashed"]
    end

    test "second session sees the click", %{conn: conn} do
      %{user: user, space: space, agents: [ada]} = seeded(conn, "channel", ["Ada"])
      other = insert_user("other")
      add_user(space, other)
      view = live_at(conn, user, space)
      other_view = live_at(build_conn(), other, space)
      assert attr(other_view, @desktop, "data-eye-state") == ["open"]

      click_eye(view)

      assert attr(other_view, @eye, "data-eye-state") == ["slashed", "slashed"]
      assert flash(view)["info"] == "Ada silenced"
      assert flash(other_view) == %{}
    end
  end

  describe "palette" do
    test "palette scan of the eye markup" do
      source = File.read!(@conversation)

      # Positive control: the file is the one that renders the eye.
      assert source =~ "listening-eye"

      [_before, rest] = String.split(source, "defp listening_eye(assigns)", parts: 2)
      [region | _] = String.split(rest, "# ── end listening eye ──", parts: 2)

      assert region =~ "hero-eye"
      assert region =~ "listening-eye-caption"

      refute region =~ "text-success"
      refute region =~ "green"
      refute region =~ ~r/#[0-9a-fA-F]{3,8}\b/
      refute region =~ "text-base-content/"
      refute region =~ ~r/(?<!lg:)hover:/
    end
  end
end
